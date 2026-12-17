//
//  Utils.m
//  Reynard
//
//  Created by Minh Ton on 12/4/26.
//

// https://github.com/AngelAuraMC/Amethyst-iOS/blob/ed267f52dafa24219f1166c542294b0e682ebc64/Natives/utils.m
// https://github.com/AngelAuraMC/Amethyst-iOS/blob/00678b07a192ef5c79f8c4a2e4cecf1d7406c8c5/Natives/SurfaceViewController.m
// https://github.com/opa334/TrollStore/blob/88424f683b2a08f34a3f88985f790f97d84ce1df/Shared/TSUtil.m

#import "Utils.h"

#include <string.h>
#include <errno.h>
#include <sys/types.h>
#import <spawn.h>
#import <sys/wait.h>
#import <os/log.h>
#import <dlfcn.h>
#include <notify.h>
#import <objc/message.h>
#import <objc/runtime.h>

#define MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT 6
#define MEMORYSTATUS_CMD_GET_MEMLIMIT_PROPERTIES 8
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#define SITE_MODE_PIDPATH_MAXSIZE 4096

/// The kernel's memorystatus_memlimit_properties_t (limits in MB; attribute bit 0 = fatal).
typedef struct {
    int32_t memlimit_active;
    uint32_t memlimit_active_attr;
    int32_t memlimit_inactive;
    uint32_t memlimit_inactive_attr;
} SiteModeMemlimitProperties;

CFTypeRef SecTaskCopyValueForEntitlement(void *task, NSString *entitlement, CFErrorRef _Nullable *error);
void *SecTaskCreateFromSelf(CFAllocatorRef allocator);
int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

static os_log_t SiteModeMemoryLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("SiteMode", "memory");
    });
    return log;
}

extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict attr, uid_t persona, uint32_t flags);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict attr, uid_t uid);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict attr, uid_t gid);

BOOL getEntitlementValue(NSString *key) {
    void *secTask = SecTaskCreateFromSelf(NULL);
    if (!secTask) return NO;
    
    CFTypeRef value = SecTaskCopyValueForEntitlement(secTask, key, nil);
    CFRelease(secTask);
    if (!value) return NO;
    
    BOOL hasValue = ![(__bridge id)value isKindOfClass:NSNumber.class] || [(__bridge NSNumber *)value boolValue];
    CFRelease(value);
    return hasValue;
}

void setJetsamTaskLimit(pid_t pid, int limitMB) {
    if (pid <= 0 || limitMB <= 0 || !getEntitlementValue(@"com.apple.private.memorystatus")) return;
    
    if (memorystatus_control(MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT, pid, limitMB, NULL, 0) == -1) {
        int error = errno;
        os_log_with_type(SiteModeMemoryLog(), OS_LOG_TYPE_DEFAULT,
                         "Failed to set Jetsam task limit to %{public}d MB for pid %{public}d: error: %{public}s",
                         limitMB, pid, strerror(error));
    } else {
        os_log_with_type(SiteModeMemoryLog(), OS_LOG_TYPE_DEFAULT,
                         "Successfully set Jetsam task limit to %{public}d MB for pid %{public}d", limitMB, pid);
    }
}

BOOL getJetsamTaskLimits(pid_t pid, int *activeMB, int *inactiveMB) {
    if (pid <= 0 || !activeMB || !inactiveMB || !getEntitlementValue(@"com.apple.private.memorystatus")) return NO;

    SiteModeMemlimitProperties properties;
    memset(&properties, 0, sizeof(properties));
    if (memorystatus_control(MEMORYSTATUS_CMD_GET_MEMLIMIT_PROPERTIES, pid, 0, &properties, sizeof(properties)) != 0) {
        return NO;
    }
    *activeMB = properties.memlimit_active;
    *inactiveMB = properties.memlimit_inactive;
    return YES;
}

// RunningBoardServices' process monitor (private; the same calls on iPadOS 15 to 18). Looked up at run
// time, so a missing class or call only means "not offered".
// State parts followed: task state (1), tags (2), termination resistance (4), legacy assertions (8),
// assertions (16) and endowments (0x8000): every part RunningBoard can change for an extension.
#define SITE_MODE_RBS_STATE_VALUES 0x801FULL

static Class siteModeRBSClass(const char *name) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_LAZY);
    });
    return objc_getClass(name);
}

id _Nullable startProcessStateWatch(pid_t pid, dispatch_queue_t queue, void (^handler)(BOOL exited)) {
    if (pid <= 0 || !queue || !handler) return nil;
    Class monitorClass = siteModeRBSClass("RBSProcessMonitor");
    Class predicateClass = siteModeRBSClass("RBSProcessPredicate");
    Class identifierClass = siteModeRBSClass("RBSProcessIdentifier");
    Class descriptorClass = siteModeRBSClass("RBSProcessStateDescriptor");
    SEL monitorWith = sel_registerName("monitorWithConfiguration:");
    SEL matching = sel_registerName("predicateMatchingIdentifier:");
    SEL withPid = sel_registerName("identifierWithPid:");
    SEL descriptor = sel_registerName("descriptor");
    SEL setValues = sel_registerName("setValues:");
    if (!monitorClass || !predicateClass || !identifierClass || !descriptorClass ||
        ![monitorClass respondsToSelector:monitorWith] || ![predicateClass respondsToSelector:matching] ||
        ![identifierClass respondsToSelector:withPid] || ![descriptorClass respondsToSelector:descriptor]) {
        return nil;
    }
    id identifier = ((id (*)(id, SEL, int))objc_msgSend)(identifierClass, withPid, pid);
    id predicate = identifier ? ((id (*)(id, SEL, id))objc_msgSend)(predicateClass, matching, identifier) : nil;
    id stateDescriptor = ((id (*)(id, SEL))objc_msgSend)(descriptorClass, descriptor);
    if (!predicate || !stateDescriptor || ![stateDescriptor respondsToSelector:setValues]) return nil;
    ((void (*)(id, SEL, uint64_t))objc_msgSend)(stateDescriptor, setValues, SITE_MODE_RBS_STATE_VALUES);

    SEL setPredicates = sel_registerName("setPredicates:");
    SEL setStateDescriptor = sel_registerName("setStateDescriptor:");
    SEL setUpdateHandler = sel_registerName("setUpdateHandler:");
    SEL exitEvent = sel_registerName("exitEvent");
    void (^configure)(id) = ^(id configuration) {
        if (![configuration respondsToSelector:setPredicates] || ![configuration respondsToSelector:setStateDescriptor] ||
            ![configuration respondsToSelector:setUpdateHandler]) {
            return;
        }
        ((void (*)(id, SEL, id))objc_msgSend)(configuration, setPredicates, @[ predicate ]);
        ((void (*)(id, SEL, id))objc_msgSend)(configuration, setStateDescriptor, stateDescriptor);
        ((void (*)(id, SEL, id))objc_msgSend)(configuration, setUpdateHandler, ^(__unused id monitor, __unused id process, id update) {
            BOOL exited = [update respondsToSelector:exitEvent] && ((id (*)(id, SEL))objc_msgSend)(update, exitEvent) != nil;
            dispatch_async(queue, ^{
                handler(exited);
            });
        });
    };
    return ((id (*)(id, SEL, id))objc_msgSend)(monitorClass, monitorWith, configure);
}

void stopProcessStateWatch(id _Nullable watch) {
    SEL invalidate = sel_registerName("invalidate");
    if ([watch respondsToSelector:invalidate]) {
        ((void (*)(id, SEL))objc_msgSend)(watch, invalidate);
    }
}

void publishNotifyState(NSString *name, uint64_t state, NSString *_Nullable changedName) {
    static NSMutableDictionary<NSString *, NSNumber *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = [NSMutableDictionary dictionary];
    });
    if (name.length == 0) return;
    @synchronized (tokens) {
        NSNumber *known = tokens[name];
        int token = 0;
        if (known) {
            token = known.intValue;
        } else {
            if (notify_register_check(name.UTF8String, &token) != NOTIFY_STATUS_OK) return;
            tokens[name] = @(token);
        }
        if (notify_set_state(token, state) != NOTIFY_STATUS_OK) return;
    }
    if (changedName.length) notify_post(changedName.UTF8String);
}

NSString *_Nullable executablePathForPID(pid_t pid) {
    if (pid <= 0) return nil;

    char buffer[SITE_MODE_PIDPATH_MAXSIZE];
    memset(buffer, 0, sizeof(buffer));
    int length = proc_pidpath(pid, buffer, sizeof(buffer) - 1);
    if (length <= 0) return nil;
    return [NSString stringWithUTF8String:buffer];
}

void updateJetsamControl(pid_t pid) {
    // FIXME: Find an actual resonable limit instead of setting 75% of physical mem
    setJetsamTaskLimit(pid, (int)((NSProcessInfo.processInfo.physicalMemory >> 20) * 0.75));
}

int spawnRoot(NSString *path, NSArray<NSString *> *args) {
    NSMutableArray<NSString *> *arguments = args.mutableCopy ?: [NSMutableArray new];
    [arguments insertObject:path atIndex:0];
    
    NSUInteger argCount = arguments.count;
    char **argv = calloc(argCount + 1, sizeof(char *));
    for (NSUInteger index = 0; index < argCount; index++) {
        argv[index] = strdup(arguments[index].UTF8String);
    }
    
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_set_persona_np(&attributes, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attributes, 0);
    posix_spawnattr_set_persona_gid_np(&attributes, 0);
    
    pid_t taskPID = 0;
    int spawnError = posix_spawn(&taskPID, path.fileSystemRepresentation, NULL, &attributes, argv, NULL);
    
    posix_spawnattr_destroy(&attributes);
    for (NSUInteger index = 0; index < argCount; index++) free(argv[index]);
    free(argv);
    
    if (spawnError != 0) return spawnError;
    
    int status = 0;
    do {
        if (waitpid(taskPID, &status, 0) == -1) {
            if (errno == EINTR) continue;
            return errno;
        }
    } while (!WIFEXITED(status) && !WIFSIGNALED(status));
    
    // A helper ended by a signal (jetsam under memory pressure, for example) did not do its work:
    // WEXITSTATUS of that status is 0, which read as success. Report it as the shell does.
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return WEXITSTATUS(status);
}
