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
int spawnRoot(NSString *path, NSArray<NSString *> *args);

NS_ASSUME_NONNULL_END
