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
/// Follows one process's state as iPadOS's RunningBoard keeps it: `handler` runs on `queue` after each
/// state update RunningBoard publishes for `pid` (the first one right away), and with `exited` YES when the
/// process ends. RunningBoard sets an app extension's memory limit together with these updates, so a
/// limit set again after each one stays. Returns the watch to keep (nil when RunningBoard does not
/// offer it); `stopProcessStateWatch` ends it. Added in the MacStatusBarAndDock-WebApps fork for site mode.
id _Nullable startProcessStateWatch(pid_t pid, dispatch_queue_t queue, void (^handler)(BOOL exited));
void stopProcessStateWatch(id _Nullable watch);
/// Publishes `state` as the 64-bit state of the Darwin notification `name` (kept registered for the
/// process's life, so the state stays readable by others), then posts `changedName` when given.
/// Added in the MacStatusBarAndDock-WebApps fork for site mode (SiteModeUnload).
void publishNotifyState(NSString *name, uint64_t state, NSString *_Nullable changedName);
int spawnRoot(NSString *path, NSArray<NSString *> *args);

NS_ASSUME_NONNULL_END
