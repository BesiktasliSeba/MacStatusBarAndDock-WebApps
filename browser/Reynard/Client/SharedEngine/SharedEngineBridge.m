//
//  SharedEngineBridge.m
//  Reynard
//
//  Objective-C bridge for the headless shared engine host.
//  Added in the MacStatusBarAndDock-WebApps fork.
//

#import "SharedEngineBridge.h"

#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <poll.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/ucred.h>
#import <sys/un.h>
#import <unistd.h>

#ifndef SOL_LOCAL
#define SOL_LOCAL 0
#endif

#ifndef LOCAL_PEERCRED
#define LOCAL_PEERCRED 0x001
#endif

#ifndef LOCAL_PEERPID
#define LOCAL_PEERPID 0x002
#endif

// MARK: - Dynamic Private Protocols (ARC-safe, no private framework linkage required)

@protocol SECAContextDynamic <NSObject>
+ (nullable id)remoteContextWithOptions:(nullable NSDictionary *)options;
+ (nullable id)localContextWithOptions:(nullable NSDictionary *)options;
@property(nonatomic, readonly) uint32_t contextId;
@property(nonatomic, strong, nullable) CALayer *layer;
- (void)invalidate;
- (void)setRestrictedHostProcessId:(int32_t)pid;
@end

@protocol SEWebEventDynamic <NSObject>
- (instancetype)initWithKeyEventType:(NSInteger)type
                           timeStamp:(CFTimeInterval)timestamp
                          characters:(nullable NSString *)characters
         charactersIgnoringModifiers:(nullable NSString *)charactersIgnoringModifiers
                           modifiers:(NSUInteger)modifiers
                         isRepeating:(BOOL)isRepeating
                           withFlags:(NSUInteger)flags
                withInputManagerHint:(nullable NSString *)hint
                             keyCode:(uint16_t)keyCode
                            isTabKey:(BOOL)isTabKey;
@end

@protocol SEGeckoChildViewDynamic <NSObject>
- (BOOL)isEditable;
- (nullable UITextRange *)textRangeForRange:(NSRange)range;
- (void)handleKeyWebEvent:(id)webEvent;
- (void)modifierFlagsDidChangeFrom:(UIKeyModifierFlags)oldFlags
                                to:(UIKeyModifierFlags)newFlags;
@end

@protocol SEGeckoPointerSupportDynamic <NSObject>
- (void)handleHover:(id)sender;
- (void)handleScroll:(id)sender;
- (void)handlePinch:(id)sender;
- (void)handleSecondaryClick:(id)sender;
@end

// MARK: - Peer Credentials

@implementation SEUnixPeerInfo

- (instancetype)initWithFileDescriptor:(int)fd
                             processId:(int32_t)pid
                                userId:(uint32_t)uid
                        executablePath:(NSString *)executablePath {
    self = [super init];
    if (self) {
        _fileDescriptor = fd;
        _processId = pid;
        _userId = uid;
        _executablePath = [executablePath copy];
    }
    return self;
}

@end

static NSString *SEResolveProcessExecutablePath(int32_t pid) {
    if (pid <= 0) {
        return @"";
    }
    typedef int (*ProcPidPathFn)(int, void *, uint32_t);
    static ProcPidPathFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (ProcPidPathFn)dlsym(RTLD_DEFAULT, "proc_pidpath");
    });
    if (!fn) {
        return @"";
    }
    char buffer[4096];
    memset(buffer, 0, sizeof(buffer));
    int ret = fn(pid, buffer, (uint32_t)sizeof(buffer));
    if (ret <= 0) {
        return @"";
    }
    return [[NSString alloc] initWithBytes:buffer length:(NSUInteger)ret encoding:NSUTF8StringEncoding] ?: @"";
}

static void SEConfigureSocketDescriptor(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) {
        fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
    int fl = fcntl(fd, F_GETFL);
    if (fl >= 0) {
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
}

// MARK: - Unix Socket Listener

@implementation SEUnixSocketListener {
    int _listenFd;
    dispatch_queue_t _queue;
    dispatch_source_t _acceptSource;
    void (^_acceptHandler)(SEUnixPeerInfo *);
}

- (nullable instancetype)initWithSocketPath:(NSString *)socketPath
                                      queue:(dispatch_queue_t)queue
                              acceptHandler:(void (^)(SEUnixPeerInfo *peer))acceptHandler {
    self = [super init];
    if (!self) {
        return nil;
    }

    const char *cPath = socketPath.fileSystemRepresentation;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (!cPath || strlen(cPath) == 0 || strlen(cPath) >= sizeof(addr.sun_path)) {
        return nil;
    }

    NSString *parentDir = [socketPath stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:parentDir]) {
        NSError *dirErr = nil;
        if (![fm createDirectoryAtPath:parentDir
           withIntermediateDirectories:YES
                            attributes:@{NSFilePosixPermissions: @(0700)}
                                 error:&dirErr]) {
            return nil;
        }
    }

    struct stat parentStat;
    if (lstat(parentDir.fileSystemRepresentation, &parentStat) != 0 || !S_ISDIR(parentStat.st_mode)) {
        return nil;
    }
    chmod(parentDir.fileSystemRepresentation, 0700);
    unlink(cPath);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return nil;
    }
    SEConfigureSocketDescriptor(fd);

    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, cPath, sizeof(addr.sun_path));

    mode_t oldMask = umask(0077);
    int bindRc = bind(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr));
    umask(oldMask);
    if (bindRc != 0) {
        close(fd);
        return nil;
    }
    chmod(cPath, 0600);

    if (listen(fd, 16) != 0) {
        close(fd);
        unlink(cPath);
        return nil;
    }

    _socketPath = [socketPath copy];
    _listenFd = fd;
    _queue = queue;
    _acceptHandler = [acceptHandler copy];

    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, queue);
    if (!source) {
        close(fd);
        unlink(cPath);
        return nil;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf drainPendingAccepts];
        }
    });
    int fdToClose = fd;
    dispatch_source_set_cancel_handler(source, ^{
        close(fdToClose);
    });
    _acceptSource = source;
    dispatch_resume(source);
    return self;
}

- (void)drainPendingAccepts {
    if (_listenFd < 0) {
        return;
    }
    while (true) {
        struct sockaddr_un peerAddr;
        socklen_t peerLen = sizeof(peerAddr);
        int clientFd = accept(_listenFd, (struct sockaddr *)&peerAddr, &peerLen);
        if (clientFd < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        SEConfigureSocketDescriptor(clientFd);

        struct xucred cred;
        socklen_t credLen = sizeof(cred);
        if (getsockopt(clientFd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) != 0 ||
            cred.cr_version != XUCRED_VERSION ||
            cred.cr_uid != getuid()) {
            close(clientFd);
            continue;
        }

        pid_t peerPid = 0;
        socklen_t pidLen = sizeof(peerPid);
        if (getsockopt(clientFd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &pidLen) != 0 || peerPid <= 0) {
            close(clientFd);
            continue;
        }

        NSString *execPath = SEResolveProcessExecutablePath((int32_t)peerPid);
        SEUnixPeerInfo *info = [[SEUnixPeerInfo alloc] initWithFileDescriptor:clientFd
                                                                    processId:(int32_t)peerPid
                                                                       userId:(uint32_t)cred.cr_uid
                                                               executablePath:execPath];
        if (_acceptHandler) {
            _acceptHandler(info);
        } else {
            close(clientFd);
        }
    }
}

- (void)stop {
    if (_acceptSource) {
        dispatch_source_cancel(_acceptSource);
        _acceptSource = nil;
    }
    _listenFd = -1;
    if (_socketPath.length > 0) {
        unlink(_socketPath.fileSystemRepresentation);
    }
}

- (void)dealloc {
    [self stop];
}

@end

// MARK: - Unix Socket Connection

@implementation SEUnixSocketConnection {
    int _fd;
    BOOL _closed;
    dispatch_queue_t _queue;
    dispatch_source_t _readSource;
    void (^_dataHandler)(NSData *);
    void (^_closeHandler)(void);
}

- (instancetype)initWithFileDescriptor:(int)fd
                                 queue:(dispatch_queue_t)queue
                           dataHandler:(void (^)(NSData *chunk))dataHandler
                          closeHandler:(void (^)(void))closeHandler {
    self = [super init];
    if (self) {
        SEConfigureSocketDescriptor(fd);
        _fd = fd;
        _queue = queue;
        _dataHandler = [dataHandler copy];
        _closeHandler = [closeHandler copy];

        dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, queue);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(source, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf drainReads];
            }
        });
        int fdToClose = fd;
        dispatch_source_set_cancel_handler(source, ^{
            close(fdToClose);
        });
        _readSource = source;
        dispatch_resume(source);
    }
    return self;
}

- (int)fileDescriptor {
    return _fd;
}

- (void)drainReads {
    if (_closed || _fd < 0) {
        return;
    }
    uint8_t buffer[16384];
    while (true) {
        ssize_t n = read(_fd, buffer, sizeof(buffer));
        if (n > 0) {
            NSData *chunk = [NSData dataWithBytes:buffer length:(NSUInteger)n];
            if (_dataHandler) {
                _dataHandler(chunk);
            }
            continue;
        }
        if (n == 0) {
            [self handleRemoteClose];
            return;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return;
        }
        [self handleRemoteClose];
        return;
    }
}

- (void)handleRemoteClose {
    if (_closed) {
        return;
    }
    _closed = YES;
    if (_readSource) {
        dispatch_source_cancel(_readSource);
        _readSource = nil;
    }
    _fd = -1;
    void (^handler)(void) = _closeHandler;
    _closeHandler = nil;
    _dataHandler = nil;
    if (handler) {
        handler();
    }
}

- (BOOL)sendData:(NSData *)data {
    if (data.length == 0 || _closed || _fd < 0) {
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t total = data.length;
    size_t offset = 0;
    while (offset < total) {
        ssize_t written = write(_fd, bytes + offset, total - offset);
        if (written > 0) {
            offset += (size_t)written;
            continue;
        }
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            pfd.fd = _fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int prc = poll(&pfd, 1, 2000);
            if (prc > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) == 0) {
                continue;
            }
        }
        return NO;
    }
    return YES;
}

- (void)closeConnection {
    if (_closed) {
        return;
    }
    _closed = YES;
    _closeHandler = nil;
    _dataHandler = nil;
    if (_readSource) {
        dispatch_source_cancel(_readSource);
        _readSource = nil;
    }
    _fd = -1;
}

- (void)dealloc {
    [self closeConnection];
}

@end

// MARK: - Editable State Snapshot & UITextInputDelegate Observer

@implementation SEEditableStateSnapshot

- (instancetype)init {
    self = [super init];
    if (self) {
        _text = @"";
        _markedLocation = NSNotFound;
        _markedLength = 0;
    }
    return self;
}

@end

@interface SEInputDelegateObserver : NSObject <UITextInputDelegate>
@property(nonatomic, copy, nullable) void (^changeHandler)(void);
@end

@implementation SEInputDelegateObserver

- (void)selectionWillChange:(nullable id<UITextInput>)textInput {}
- (void)textWillChange:(nullable id<UITextInput>)textInput {}

- (void)selectionDidChange:(nullable id<UITextInput>)textInput {
    if (_changeHandler) {
        _changeHandler();
    }
}

- (void)textDidChange:(nullable id<UITextInput>)textInput {
    if (_changeHandler) {
        _changeHandler();
    }
}

@end

// MARK: - Synthetic Touch, Event & Gesture Stand-ins

@interface SESyntheticTouch : NSObject
@property(nonatomic, weak, nullable) UIView *targetView;
@property(nonatomic, assign) CGPoint currentPoint;
@property(nonatomic, assign) CGPoint previousPoint;
@property(nonatomic, assign) CGFloat touchRadius;
@property(nonatomic, assign) NSUInteger touchTapCount;
@property(nonatomic, assign) UITouchPhase touchPhase;
@property(nonatomic, assign) UITouchType touchType;
@property(nonatomic, assign) NSTimeInterval touchTimestamp;
@end

@implementation SESyntheticTouch

- (nullable UIView *)view {
    return _targetView;
}

- (nullable UIWindow *)window {
    return _targetView.window;
}

- (CGPoint)locationInView:(nullable UIView *)view {
    if (!view || view == _targetView) {
        return _currentPoint;
    }
    return [_targetView convertPoint:_currentPoint toView:view];
}

- (CGPoint)previousLocationInView:(nullable UIView *)view {
    if (!view || view == _targetView) {
        return _previousPoint;
    }
    return [_targetView convertPoint:_previousPoint toView:view];
}

- (CGPoint)preciseLocationInView:(nullable UIView *)view {
    return [self locationInView:view];
}

- (CGPoint)precisePreviousLocationInView:(nullable UIView *)view {
    return [self previousLocationInView:view];
}

- (CGFloat)majorRadius {
    return _touchRadius > 0 ? _touchRadius : 12.0;
}

- (CGFloat)majorRadiusTolerance {
    return 2.0;
}

- (CGFloat)force {
    return 0.0;
}

- (CGFloat)maximumPossibleForce {
    return 0.0;
}

- (CGFloat)altitudeAngle {
    return (CGFloat)(M_PI / 2.0);
}

- (CGFloat)azimuthAngleInView:(nullable UIView *)view {
    return 0.0;
}

- (CGVector)azimuthUnitVectorInView:(nullable UIView *)view {
    return CGVectorMake(1.0, 0.0);
}

- (NSUInteger)tapCount {
    return _touchTapCount > 0 ? _touchTapCount : 1;
}

- (UITouchPhase)phase {
    return _touchPhase;
}

- (UITouchType)type {
    return _touchType;
}

- (NSTimeInterval)timestamp {
    return _touchTimestamp;
}

- (NSArray<UIGestureRecognizer *> *)gestureRecognizers {
    return @[];
}

@end

@interface SESyntheticTouchEvent : NSObject
@property(nonatomic, copy) NSSet *activeTouches;
@property(nonatomic, assign) NSTimeInterval eventTimestamp;
@property(nonatomic, assign) UIKeyModifierFlags eventModifierFlags;
@property(nonatomic, assign) UIEventButtonMask eventButtonMask API_AVAILABLE(ios(13.4));
@end

@implementation SESyntheticTouchEvent

- (NSSet *)allTouches {
    return _activeTouches ?: [NSSet set];
}

- (nullable NSSet *)touchesForView:(UIView *)view {
    return _activeTouches;
}

- (nullable NSSet *)touchesForWindow:(UIWindow *)window {
    return _activeTouches;
}

- (nullable NSArray *)coalescedTouchesForTouch:(id)touch {
    return touch ? @[touch] : @[];
}

- (nullable NSArray *)predictedTouchesForTouch:(id)touch {
    return @[];
}

- (NSTimeInterval)timestamp {
    return _eventTimestamp;
}

- (UIEventType)type {
    return UIEventTypeTouches;
}

- (UIEventSubtype)subtype {
    return UIEventSubtypeNone;
}

- (UIKeyModifierFlags)modifierFlags {
    return _eventModifierFlags;
}

- (UIEventButtonMask)buttonMask API_AVAILABLE(ios(13.4)) {
    return _eventButtonMask;
}

@end

@interface SESyntheticGestureStandIn : NSObject
@property(nonatomic, weak, nullable) UIView *targetView;
@property(nonatomic, assign) UIGestureRecognizerState gestureState;
@property(nonatomic, assign) CGPoint location;
@property(nonatomic, assign) CGPoint translation;
@property(nonatomic, assign) CGFloat pinchScale;
@property(nonatomic, assign) UIKeyModifierFlags modifierFlags;
@property(nonatomic, assign) NSTimeInterval scrollTimestamp;
@property(nonatomic, assign) BOOL continuousScroll;
@end

@implementation SESyntheticGestureStandIn

- (nullable UIView *)view {
    return _targetView;
}

- (UIGestureRecognizerState)state {
    return _gestureState;
}

- (CGPoint)locationInView:(nullable UIView *)view {
    if (!view || view == _targetView) {
        return _location;
    }
    return [_targetView convertPoint:_location toView:view];
}

- (CGPoint)translationInView:(nullable UIView *)view {
    return _translation;
}

- (void)setTranslation:(CGPoint)translation inView:(nullable UIView *)view {
    _translation = translation;
}

- (CGPoint)velocityInView:(nullable UIView *)view {
    return CGPointZero;
}

- (CGFloat)scale {
    return _pinchScale;
}

- (void)setScale:(CGFloat)scale {
    _pinchScale = scale;
}

- (CGFloat)velocity {
    return 0.0;
}

- (NSUInteger)numberOfTouches {
    return 0;
}

- (BOOL)isContinuousScroll {
    return _continuousScroll;
}

@end

// MARK: - Offscreen Session Window

@interface SEHostedSessionWindow : UIWindow
@property(nonatomic, assign) BOOL seFocusedSession;
@end

@implementation SEHostedSessionWindow

- (BOOL)isKeyWindow {
    return _seFocusedSession;
}

- (BOOL)canBecomeKeyWindow {
    return YES;
}

- (UIScreen *)screen {
    UIScreen *superScreen = [super screen];
    return superScreen ?: [UIScreen mainScreen];
}

- (BOOL)_isHostedInAnotherProcess {
    return YES;
}

@end

// MARK: - Hosted Session Surface

static UIGestureRecognizerState SEGestureStateFromString(NSString *state) {
    if ([state isEqualToString:@"began"]) {
        return UIGestureRecognizerStateBegan;
    }
    if ([state isEqualToString:@"changed"]) {
        return UIGestureRecognizerStateChanged;
    }
    if ([state isEqualToString:@"ended"]) {
        return UIGestureRecognizerStateEnded;
    }
    return UIGestureRecognizerStateCancelled;
}

@implementation SEHostedSessionSurface {
    SEHostedSessionWindow *_sessionWindow;
    __weak UIView *_engineView;
    id<SECAContextDynamic> _remoteContext;
    uint32_t _contextId;
    NSMutableDictionary<NSNumber *, SESyntheticTouch *> *_activeTouches;
    SEInputDelegateObserver *_inputObserver;
}

- (instancetype)initWithEngineView:(UIView *)engineView
                       initialSize:(CGSize)size
                             scale:(CGFloat)scale
                          darkMode:(BOOL)darkMode
                           peerPid:(int32_t)peerPid {
    self = [super init];
    if (self) {
        CGSize effectiveSize = CGSizeMake(MAX(size.width, 320.0), MAX(size.height, 240.0));
        CGFloat effectiveScale = scale > 0.5 ? scale : [UIScreen mainScreen].scale;
        CGRect rect = CGRectMake(0, 0, effectiveSize.width, effectiveSize.height);

        _activeTouches = [NSMutableDictionary dictionary];
        _engineView = engineView;

        SEHostedSessionWindow *win = [[SEHostedSessionWindow alloc] initWithFrame:rect];
        win.seFocusedSession = YES;
        win.overrideUserInterfaceStyle = darkMode ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        win.backgroundColor = [UIColor clearColor];
        win.contentScaleFactor = effectiveScale;
        win.hidden = NO;

        UIViewController *rootVC = [[UIViewController alloc] init];
        rootVC.view.frame = rect;
        rootVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        win.rootViewController = rootVC;

        engineView.frame = rect;
        engineView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        engineView.contentScaleFactor = effectiveScale;
        [rootVC.view addSubview:engineView];
        [win layoutIfNeeded];

        _sessionWindow = win;
        [self attachRemoteContextForPeerPid:peerPid];
        [self attachInputDelegateToEngineView:engineView];
        [engineView becomeFirstResponder];
    }
    return self;
}

- (UIWindow *)window {
    return _sessionWindow;
}

- (nullable UIView *)engineView {
    return _engineView;
}

- (uint32_t)contextId {
    return _contextId;
}

- (void)attachRemoteContextForPeerPid:(int32_t)peerPid {
    SEL winCtxIdSel = NSSelectorFromString(@"_contextId");
    if ([_sessionWindow respondsToSelector:winCtxIdSel]) {
        typedef uint32_t (*ContextIdFn)(id, SEL);
        ContextIdFn fn = (ContextIdFn)(void *)objc_msgSend;
        uint32_t existingId = fn(_sessionWindow, winCtxIdSel);
        if (existingId != 0) {
            _contextId = existingId;
            @try {
                id layerCtx = [_sessionWindow valueForKey:@"_layerContext"];
                if ([layerCtx respondsToSelector:@selector(setRestrictedHostProcessId:)] && peerPid > 0) {
                    [(id<SECAContextDynamic>)layerCtx setRestrictedHostProcessId:peerPid];
                }
                _remoteContext = (id<SECAContextDynamic>)layerCtx;
            } @catch (NSException *exception) {
                (void)exception;
            }
            return;
        }
    }

    Class caContextClass = NSClassFromString(@"CAContext");
    if (!caContextClass) {
        return;
    }

    id<SECAContextDynamic> ctx = nil;
    if ([caContextClass respondsToSelector:@selector(remoteContextWithOptions:)]) {
        ctx = [(id)caContextClass remoteContextWithOptions:@{}];
    } else if ([caContextClass respondsToSelector:@selector(localContextWithOptions:)]) {
        ctx = [(id)caContextClass localContextWithOptions:@{}];
    }
    if (!ctx) {
        return;
    }

    ctx.layer = _sessionWindow.layer;
    if (peerPid > 0 && [ctx respondsToSelector:@selector(setRestrictedHostProcessId:)]) {
        [ctx setRestrictedHostProcessId:peerPid];
    }
    _remoteContext = ctx;
    _contextId = ctx.contextId;
}

- (void)updatePeerProcessId:(int32_t)peerPid {
    if (peerPid > 0 && _remoteContext && [_remoteContext respondsToSelector:@selector(setRestrictedHostProcessId:)]) {
        [_remoteContext setRestrictedHostProcessId:peerPid];
    }
}

- (void)attachInputDelegateToEngineView:(UIView *)engineView {
    if (![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return;
    }
    id<UITextInput> textInput = (id<UITextInput>)engineView;
    SEInputDelegateObserver *observer = [[SEInputDelegateObserver alloc] init];
    __weak typeof(self) weakSelf = self;
    observer.changeHandler = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf notifyEditableStateIfNeeded];
        }
    };
    _inputObserver = observer;
    textInput.inputDelegate = observer;
}

- (void)notifyEditableStateIfNeeded {
    if (_editableStateChangedHandler) {
        _editableStateChangedHandler([self captureEditableState]);
    }
}

- (void)updateSize:(CGSize)size scale:(CGFloat)scale darkMode:(BOOL)darkMode {
    CGSize effectiveSize = CGSizeMake(MAX(size.width, 64.0), MAX(size.height, 64.0));
    CGFloat effectiveScale = scale > 0.5 ? scale : _sessionWindow.contentScaleFactor;
    CGRect rect = CGRectMake(0, 0, effectiveSize.width, effectiveSize.height);

    _sessionWindow.overrideUserInterfaceStyle = darkMode ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    _sessionWindow.contentScaleFactor = effectiveScale;
    _sessionWindow.frame = rect;

    UIView *engineView = _engineView;
    if (engineView) {
        engineView.contentScaleFactor = effectiveScale;
        engineView.frame = rect;
        [engineView setNeedsLayout];
    }
    [_sessionWindow layoutIfNeeded];
    [CATransaction flush];
}

- (void)setFocusedSession:(BOOL)focused {
    _sessionWindow.seFocusedSession = focused;
    UIView *engineView = _engineView;
    if (focused && engineView) {
        [engineView becomeFirstResponder];
    }
}

- (void)invalidateSurface {
    [_activeTouches removeAllObjects];
    UIView *engineView = _engineView;
    if (engineView && [engineView conformsToProtocol:@protocol(UITextInput)]) {
        id<UITextInput> ti = (id<UITextInput>)engineView;
        if (ti.inputDelegate == _inputObserver) {
            ti.inputDelegate = nil;
        }
    }
    _inputObserver = nil;
    [engineView removeFromSuperview];
    if (_remoteContext && _remoteContext != [_sessionWindow valueForKey:@"_layerContext"]) {
        _remoteContext.layer = nil;
        if ([_remoteContext respondsToSelector:@selector(invalidate)]) {
            [_remoteContext invalidate];
        }
    }
    _remoteContext = nil;
    _contextId = 0;
    _sessionWindow.hidden = YES;
    _sessionWindow.rootViewController = nil;
}

// MARK: - Touch Synthesis

- (void)dispatchTouches:(NSArray<NSDictionary<NSString *, id> *> *)touches
                  phase:(NSString *)phase
              timestamp:(NSTimeInterval)timestamp
          modifierFlags:(NSInteger)modifierFlags
             buttonMask:(NSInteger)buttonMask {
    UIView *engineView = _engineView;
    if (!engineView || touches.count == 0) {
        return;
    }

    UITouchPhase uiPhase = UITouchPhaseCancelled;
    if ([phase isEqualToString:@"began"]) {
        uiPhase = UITouchPhaseBegan;
    } else if ([phase isEqualToString:@"moved"]) {
        uiPhase = UITouchPhaseMoved;
    } else if ([phase isEqualToString:@"ended"]) {
        uiPhase = UITouchPhaseEnded;
    }

    NSTimeInterval ts = timestamp > 0 ? timestamp : [NSProcessInfo processInfo].systemUptime;
    NSMutableSet *phaseSet = [NSMutableSet setWithCapacity:touches.count];
    NSMutableArray<NSNumber *> *finishedIds = [NSMutableArray array];

    for (NSDictionary<NSString *, id> *item in touches) {
        NSNumber *touchId = @([item[@"id"] integerValue]);
        CGFloat x = (CGFloat)[item[@"x"] doubleValue];
        CGFloat y = (CGFloat)[item[@"y"] doubleValue];
        CGFloat radius = (CGFloat)[item[@"radius"] doubleValue];
        NSUInteger tapCount = (NSUInteger)MAX(1, [item[@"tapCount"] integerValue]);
        BOOL isPointer = [item[@"pointer"] boolValue];

        SESyntheticTouch *touch = _activeTouches[touchId];
        if (!touch) {
            touch = [[SESyntheticTouch alloc] init];
            touch.targetView = engineView;
            touch.previousPoint = CGPointMake(x, y);
            _activeTouches[touchId] = touch;
        } else {
            touch.previousPoint = touch.currentPoint;
        }

        touch.targetView = engineView;
        touch.currentPoint = CGPointMake(x, y);
        touch.touchRadius = radius > 0 ? radius : 12.0;
        touch.touchTapCount = tapCount;
        touch.touchPhase = uiPhase;
        if (isPointer) {
            if (@available(iOS 13.4, *)) {
                touch.touchType = UITouchTypeIndirectPointer;
            } else {
                touch.touchType = UITouchTypeDirect;
            }
        } else {
            touch.touchType = UITouchTypeDirect;
        }
        touch.touchTimestamp = ts;

        [phaseSet addObject:touch];
        if (uiPhase == UITouchPhaseEnded || uiPhase == UITouchPhaseCancelled) {
            [finishedIds addObject:touchId];
        }
    }

    SESyntheticTouchEvent *event = [[SESyntheticTouchEvent alloc] init];
    event.activeTouches = [NSSet setWithArray:_activeTouches.allValues];
    event.eventTimestamp = ts;
    event.eventModifierFlags = (UIKeyModifierFlags)modifierFlags;
    if (@available(iOS 13.4, *)) {
        event.eventButtonMask = (UIEventButtonMask)buttonMask;
    }

    NSSet<UITouch *> *castTouches = (NSSet<UITouch *> *)phaseSet;
    UIEvent *castEvent = (UIEvent *)event;

    switch (uiPhase) {
        case UITouchPhaseBegan:
            [engineView touchesBegan:castTouches withEvent:castEvent];
            break;
        case UITouchPhaseMoved:
            [engineView touchesMoved:castTouches withEvent:castEvent];
            break;
        case UITouchPhaseEnded:
            [engineView touchesEnded:castTouches withEvent:castEvent];
            break;
        default:
            [engineView touchesCancelled:castTouches withEvent:castEvent];
            break;
    }

    for (NSNumber *touchId in finishedIds) {
        [_activeTouches removeObjectForKey:touchId];
    }

    if (uiPhase == UITouchPhaseEnded) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self notifyEditableStateIfNeeded];
        });
    }
}

// MARK: - Pointer, Trackpad Scroll & Pinch Synthesis

- (nullable id<SEGeckoPointerSupportDynamic>)pointerSupportForEngineView:(UIView *)engineView {
    Ivar ivar = class_getInstanceVariable([engineView class], "mPointerSupport");
    if (!ivar) {
        return nil;
    }
    return (id<SEGeckoPointerSupportDynamic>)object_getIvar(engineView, ivar);
}

- (void)dispatchPointerHoverAtPoint:(CGPoint)point
                              state:(NSString *)state
                      modifierFlags:(NSInteger)modifierFlags {
    UIView *engineView = _engineView;
    if (!engineView) {
        return;
    }
    id<SEGeckoPointerSupportDynamic> ps = [self pointerSupportForEngineView:engineView];
    if (!ps || ![ps respondsToSelector:@selector(handleHover:)]) {
        return;
    }
    SESyntheticGestureStandIn *hover = [[SESyntheticGestureStandIn alloc] init];
    hover.targetView = engineView;
    hover.location = point;
    hover.gestureState = SEGestureStateFromString(state);
    hover.modifierFlags = (UIKeyModifierFlags)modifierFlags;
    [ps handleHover:hover];
}

- (void)dispatchScrollAtPoint:(CGPoint)point
                        delta:(CGPoint)delta
                        state:(NSString *)state
                    timestamp:(NSTimeInterval)timestamp
                modifierFlags:(NSInteger)modifierFlags
                   continuous:(BOOL)continuous {
    UIView *engineView = _engineView;
    if (!engineView) {
        return;
    }
    id<SEGeckoPointerSupportDynamic> ps = [self pointerSupportForEngineView:engineView];
    if (ps && [ps respondsToSelector:@selector(handleScroll:)]) {
        SESyntheticGestureStandIn *scroll = [[SESyntheticGestureStandIn alloc] init];
        scroll.targetView = engineView;
        scroll.location = point;
        scroll.translation = delta;
        scroll.gestureState = SEGestureStateFromString(state);
        scroll.modifierFlags = (UIKeyModifierFlags)modifierFlags;
        scroll.scrollTimestamp = timestamp > 0 ? timestamp : [NSProcessInfo processInfo].systemUptime;
        scroll.continuousScroll = continuous;
        [ps handleScroll:scroll];
        return;
    }

    // Fallback if pointer support ivar is unavailable: synthesize a direct touch drag.
    NSString *touchPhase = @"moved";
    if ([state isEqualToString:@"began"]) {
        touchPhase = @"began";
    } else if ([state isEqualToString:@"ended"]) {
        touchPhase = @"ended";
    } else if ([state isEqualToString:@"cancelled"]) {
        touchPhase = @"cancelled";
    }
    [self dispatchTouches:@[@{
        @"id": @(-99),
        @"x": @(point.x + delta.x),
        @"y": @(point.y + delta.y),
        @"radius": @(10.0),
        @"tapCount": @(1),
        @"pointer": @NO,
    }]
                    phase:touchPhase
                timestamp:timestamp
            modifierFlags:modifierFlags
               buttonMask:0];
}

- (void)dispatchPinchAtPoint:(CGPoint)point
                       scale:(CGFloat)scale
                       state:(NSString *)state
               modifierFlags:(NSInteger)modifierFlags {
    UIView *engineView = _engineView;
    if (!engineView) {
        return;
    }
    id<SEGeckoPointerSupportDynamic> ps = [self pointerSupportForEngineView:engineView];
    if (!ps || ![ps respondsToSelector:@selector(handlePinch:)]) {
        return;
    }
    SESyntheticGestureStandIn *pinch = [[SESyntheticGestureStandIn alloc] init];
    pinch.targetView = engineView;
    pinch.location = point;
    pinch.pinchScale = scale > 0.01 ? scale : 1.0;
    pinch.gestureState = SEGestureStateFromString(state);
    pinch.modifierFlags = (UIKeyModifierFlags)modifierFlags;
    [ps handlePinch:pinch];
}

- (void)dispatchSecondaryClickAtPoint:(CGPoint)point
                        modifierFlags:(NSInteger)modifierFlags {
    UIView *engineView = _engineView;
    if (!engineView) {
        return;
    }
    id<SEGeckoPointerSupportDynamic> ps = [self pointerSupportForEngineView:engineView];
    if (!ps || ![ps respondsToSelector:@selector(handleSecondaryClick:)]) {
        return;
    }
    SESyntheticGestureStandIn *tap = [[SESyntheticGestureStandIn alloc] init];
    tap.targetView = engineView;
    tap.location = point;
    tap.gestureState = UIGestureRecognizerStateEnded;
    tap.modifierFlags = (UIKeyModifierFlags)modifierFlags;
    [ps handleSecondaryClick:tap];
}

// MARK: - Hardware Keyboard Synthesis (WebCore WebEvent -> ChildView handleKeyWebEvent:)

static Class SEWebEventClass(void) {
    static Class cls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cls = NSClassFromString(@"WebEvent");
        if (!cls) {
            dlopen("/System/Library/PrivateFrameworks/WebCore.framework/WebCore", RTLD_LAZY);
            cls = NSClassFromString(@"WebEvent");
        }
    });
    return cls;
}

- (void)dispatchHardwareKeyWithPhase:(NSString *)phase
                  windowsVirtualKey:(uint16_t)virtualKeyCode
                         characters:(NSString *)characters
        charactersIgnoringModifiers:(NSString *)charactersIgnoringModifiers
                       webModifiers:(uint32_t)webModifiers
                          repeating:(BOOL)repeating
                          timestamp:(NSTimeInterval)timestamp {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView respondsToSelector:@selector(handleKeyWebEvent:)]) {
        return;
    }
    Class webEventClass = SEWebEventClass();
    if (!webEventClass) {
        return;
    }

    // WebEventKeyDown = 4, WebEventKeyUp = 5 in GeckoKeyboardSupport.h / WebCore.
    NSInteger eventType = [phase isEqualToString:@"up"] ? 5 : 4;
    NSUInteger inputFlags = repeating ? (1U << 0) : 0U;
    CFTimeInterval ts = timestamp > 0 ? timestamp : CFAbsoluteTimeGetCurrent();
    BOOL isTab = (virtualKeyCode == 0x09);

    id rawAlloc = [webEventClass alloc];
    if (![rawAlloc respondsToSelector:@selector(initWithKeyEventType:timeStamp:characters:charactersIgnoringModifiers:modifiers:isRepeating:withFlags:withInputManagerHint:keyCode:isTabKey:)]) {
        return;
    }

    id webEvent = [(id<SEWebEventDynamic>)rawAlloc initWithKeyEventType:eventType
                                                              timeStamp:ts
                                                             characters:characters
                                            charactersIgnoringModifiers:charactersIgnoringModifiers
                                                              modifiers:(NSUInteger)webModifiers
                                                            isRepeating:repeating
                                                              withFlags:inputFlags
                                                   withInputManagerHint:nil
                                                                keyCode:virtualKeyCode
                                                               isTabKey:isTab];
    if (webEvent) {
        [(id<SEGeckoChildViewDynamic>)engineView handleKeyWebEvent:webEvent];
        [self notifyEditableStateIfNeeded];
    }
}

- (void)dispatchModifierFlagsChangeFrom:(NSInteger)oldFlags
                                     to:(NSInteger)newFlags {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView respondsToSelector:@selector(modifierFlagsDidChangeFrom:to:)]) {
        return;
    }
    [(id<SEGeckoChildViewDynamic>)engineView modifierFlagsDidChangeFrom:(UIKeyModifierFlags)oldFlags
                                                                     to:(UIKeyModifierFlags)newFlags];
}

// MARK: - UITextInput & IME (CJK Marked Text & Dictation)

- (void)insertText:(NSString *)text {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UIKeyInput)] || text.length == 0) {
        return;
    }
    [(id<UIKeyInput>)engineView insertText:text];
    [self notifyEditableStateIfNeeded];
}

- (void)deleteBackward {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UIKeyInput)]) {
        return;
    }
    [(id<UIKeyInput>)engineView deleteBackward];
    [self notifyEditableStateIfNeeded];
}

- (void)replaceStartOffset:(NSInteger)startOffset
                 endOffset:(NSInteger)endOffset
                  withText:(NSString *)text {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return;
    }
    id<UITextInput> ti = (id<UITextInput>)engineView;
    NSInteger clampedStart = MAX(0, startOffset);
    NSInteger clampedEnd = MAX(clampedStart, endOffset);
    UITextRange *range = nil;
    if ([engineView respondsToSelector:@selector(textRangeForRange:)]) {
        range = [(id<SEGeckoChildViewDynamic>)engineView textRangeForRange:NSMakeRange((NSUInteger)clampedStart, (NSUInteger)(clampedEnd - clampedStart))];
    } else {
        UITextPosition *startPos = [ti positionFromPosition:ti.beginningOfDocument offset:clampedStart];
        UITextPosition *endPos = [ti positionFromPosition:ti.beginningOfDocument offset:clampedEnd];
        if (startPos && endPos) {
            range = [ti textRangeFromPosition:startPos toPosition:endPos];
        }
    }
    if (range) {
        [ti replaceRange:range withText:text ?: @""];
        [self notifyEditableStateIfNeeded];
    }
}

- (void)setMarkedText:(NSString *)markedText
     selectedLocation:(NSInteger)selectedLocation
       selectedLength:(NSInteger)selectedLength {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return;
    }
    NSUInteger loc = (NSUInteger)MAX(0, selectedLocation);
    NSUInteger len = (NSUInteger)MAX(0, selectedLength);
    [(id<UITextInput>)engineView setMarkedText:markedText selectedRange:NSMakeRange(loc, len)];
    [self notifyEditableStateIfNeeded];
}

- (void)unmarkText {
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return;
    }
    [(id<UITextInput>)engineView unmarkText];
    [self notifyEditableStateIfNeeded];
}

- (void)insertDictationText:(NSString *)text {
    if (text.length == 0) {
        return;
    }
    UIView *engineView = _engineView;
    if (!engineView || ![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return;
    }
    id<UITextInput> ti = (id<UITextInput>)engineView;
    if ([ti respondsToSelector:@selector(insertDictationResult:)]) {
        Class phraseClass = NSClassFromString(@"UIDictationPhrase");
        SEL phraseSel = NSSelectorFromString(@"phraseWithText:alternativeInterpretations:");
        if (phraseClass && [phraseClass respondsToSelector:phraseSel]) {
            typedef id (*PhraseFn)(id, SEL, NSString *, NSArray *);
            PhraseFn fn = (PhraseFn)(void *)objc_msgSend;
            id phrase = fn(phraseClass, phraseSel, text, nil);
            if (phrase) {
                [ti insertDictationResult:@[phrase]];
                [self notifyEditableStateIfNeeded];
                return;
            }
        }
    }
    [ti insertText:text];
    [self notifyEditableStateIfNeeded];
}

- (SEEditableStateSnapshot *)captureEditableState {
    SEEditableStateSnapshot *snap = [[SEEditableStateSnapshot alloc] init];
    UIView *engineView = _engineView;
    if (!engineView) {
        return snap;
    }

    if ([engineView respondsToSelector:@selector(isEditable)]) {
        snap.isEditable = [(id<SEGeckoChildViewDynamic>)engineView isEditable];
    }
    if (![engineView conformsToProtocol:@protocol(UITextInput)]) {
        return snap;
    }

    id<UITextInput> ti = (id<UITextInput>)engineView;
    if ([ti respondsToSelector:@selector(keyboardType)]) {
        snap.keyboardType = ti.keyboardType;
    }
    if ([ti respondsToSelector:@selector(returnKeyType)]) {
        snap.returnKeyType = ti.returnKeyType;
    }
    if ([ti respondsToSelector:@selector(autocapitalizationType)]) {
        snap.autocapitalizationType = ti.autocapitalizationType;
    }
    if ([ti respondsToSelector:@selector(autocorrectionType)]) {
        snap.autocorrectionType = ti.autocorrectionType;
    }
    if ([ti respondsToSelector:@selector(isSecureTextEntry)]) {
        snap.isSecureTextEntry = ti.isSecureTextEntry;
    }

    if (!snap.isEditable) {
        return snap;
    }

    UITextPosition *docStart = ti.beginningOfDocument;
    UITextPosition *docEnd = ti.endOfDocument;
    if (docStart && docEnd) {
        UITextRange *fullRange = [ti textRangeFromPosition:docStart toPosition:docEnd];
        if (fullRange) {
            NSString *fullText = [ti textInRange:fullRange];
            if (fullText.length <= 65536) {
                snap.text = fullText ?: @"";
            }
        }
    }

    UITextRange *selRange = ti.selectedTextRange;
    if (docStart && selRange) {
        NSInteger startOff = [ti offsetFromPosition:docStart toPosition:selRange.start];
        NSInteger endOff = [ti offsetFromPosition:docStart toPosition:selRange.end];
        snap.selectedLocation = MAX(0, startOff);
        snap.selectedLength = MAX(0, endOff - startOff);
        snap.caretRect = [ti caretRectForPosition:selRange.end];
    }

    UITextRange *markedRange = ti.markedTextRange;
    if (docStart && markedRange) {
        NSInteger mStart = [ti offsetFromPosition:docStart toPosition:markedRange.start];
        NSInteger mEnd = [ti offsetFromPosition:docStart toPosition:markedRange.end];
        snap.markedLocation = MAX(0, mStart);
        snap.markedLength = MAX(0, mEnd - mStart);
    }

    return snap;
}

@end

// MARK: - Gecko AppShell Foreground & Active Transition Helper

void SESetGeckoAppShellForeground(BOOL isForeground, BOOL isActive) {
    id delegate = [UIApplication sharedApplication].delegate;
    if (!delegate) {
        return;
    }
    SEL fgSel = NSSelectorFromString(@"handleForegroundTransition:");
    SEL activeSel = NSSelectorFromString(@"handleActiveTransition:");
    typedef void (*TransitionFn)(id, SEL, BOOL);
    TransitionFn fn = (TransitionFn)(void *)objc_msgSend;

    if (isForeground) {
        if ([delegate respondsToSelector:fgSel]) {
            fn(delegate, fgSel, YES);
        }
        if ([delegate respondsToSelector:activeSel]) {
            fn(delegate, activeSel, isActive);
        }
    } else {
        if ([delegate respondsToSelector:activeSel]) {
            fn(delegate, activeSel, NO);
        }
        if ([delegate respondsToSelector:fgSel]) {
            fn(delegate, fgSel, NO);
        }
    }
}
