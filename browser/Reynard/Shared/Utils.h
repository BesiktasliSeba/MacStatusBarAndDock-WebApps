//
//  Utils.h
//  Reynard
//
//  Created by Minh Ton on 12/4/26.
//

@import Foundation;

NS_ASSUME_NONNULL_BEGIN

BOOL getEntitlementValue(NSString *key);
void updateJetsamControl(pid_t pid);
/// Sets a child process's jetsam limit (MB). Added in the MacStatusBarAndDock-WebApps fork for site mode.
void setJetsamTaskLimit(pid_t pid, int limitMB);
/// Reads a process's jetsam limits (MB) back from the kernel; NO when the kernel does not say
/// (no such process, or not allowed). Added in the MacStatusBarAndDock-WebApps fork for site mode.
BOOL getJetsamTaskLimits(pid_t pid, int *activeMB, int *inactiveMB);
/// The kernel's path of the executable a process runs, or nil when there is no such process.
/// Added in the MacStatusBarAndDock-WebApps fork for site mode.
NSString *_Nullable executablePathForPID(pid_t pid);
int spawnRoot(NSString *path, NSArray<NSString *> *args);

NS_ASSUME_NONNULL_END
