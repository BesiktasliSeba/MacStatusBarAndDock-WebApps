//
//  SiteModeMemoryController.swift
//  Reynard
//
//  Site mode's memory work in the app process for MacStatusBar&Dock web apps. Added in the
//  MacStatusBarAndDock-WebApps fork.
//

import Foundation
import UIKit
import os

/// Started from main.swift before the engine, only in site mode:
/// - A3: user.js with the memory cuts in every profile of the app (SiteModeMemory).
/// - P10: each Gecko child's jetsam limit, from Reynard's 75 % of the iPad's memory down to
///   its share (a content process min(1.5 GB, 25 %), the GPU process 12.5 % within 384-768 MB,
///   every other child 256 MB), kept after RunningBoard by SiteModeChildLimits.
/// - A4: when the app stays visible but not in front (another window is) for 5 minutes, the
///   engine is asked once to free memory. A hidden app does not need it: the engine frees
///   memory itself when the app goes to the background.
final class SiteModeMemoryController: NSObject {
    static let shared = SiteModeMemoryController()

    private var minimizeTimer: Timer?
    private var minimizedSinceActive = false

    func start() {
        let isHost = SharedEngineConfig.isEnabled()
        guard SiteMode.isEnabled || isHost else {
            return
        }
        if let directory = SiteModeMemory.profilesDirectory() {
            if isHost {
                SharedEngineConfig.writeHostUserPrefs(profilesDirectory: directory)
            } else {
                SiteModeMemory.writeUserPrefs(profilesDirectory: directory)
            }
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleChildProcessNotification(_:)),
                           name: .geckoRuntimeChildProcessDidStart, object: nil)
        if isHost {
            // In shared engine host mode, children follow the host's own state
            // too, so P10 re-checks after each of the host's state changes and memory warnings
            // (A4 is the site apps' business, not the headless host's). The host also asks for
            // re-checks on every attach, detach and engine foreground change
            // (SharedEngineHostController.synchronizeHostLifecycle).
            for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                         UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
                         UIApplication.didReceiveMemoryWarningNotification] {
                center.addObserver(self, selector: #selector(hostApplicationStateChanged(_:)), name: name, object: nil)
            }
            return
        }
        center.addObserver(self, selector: #selector(applicationWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidReceiveMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    // MARK: - P10

    /// Posted by GeckoRuntime right after it set Reynard's own limit for the child, on the
    /// thread that started the child.
    @objc nonisolated private func handleChildProcessNotification(_ notification: Notification) {
        guard let pid = (notification.userInfo?["pid"] as? NSNumber)?.int32Value,
              let processType = notification.userInfo?["processType"] as? String else {
            return
        }
        let memoryMB = Int(ProcessInfo.processInfo.physicalMemory >> 20)
        let limit = SiteModeMemory.jetsamLimitMB(processType: processType, physicalMemoryMB: memoryMB)
        setJetsamTaskLimit(pid, Int32(limit))
        SiteModeChildLimits.shared.childStarted(pid: pid, processType: processType, limitMB: limit)
    }

    // MARK: - P10 after each state change of the shared engine host

    @objc private func hostApplicationStateChanged(_ notification: Notification) {
        SiteModeChildLimits.shared.stateChanged("host: \(notification.name.rawValue)")
    }

    // MARK: - A4 (and P10 after each state change)

    @objc private func applicationWillResignActive() {
        SiteModeChildLimits.shared.stateChanged("inactive")
        minimizeTimer?.invalidate()
        minimizeTimer = Timer.scheduledTimer(timeInterval: SiteModeMemory.minimizeAfterInactive, target: self,
                                             selector: #selector(minimizeTimerFired), userInfo: nil, repeats: false)
    }

    @objc private func applicationDidBecomeActive() {
        SiteModeChildLimits.shared.stateChanged("active")
        minimizeTimer?.invalidate()
        minimizeTimer = nil
        minimizedSinceActive = false
    }

    @objc private func applicationDidEnterBackground() {
        SiteModeChildLimits.shared.stateChanged("background")
        minimizeTimer?.invalidate()
        minimizeTimer = nil
    }

    @objc private func applicationWillEnterForeground() {
        SiteModeChildLimits.shared.stateChanged("foreground")
    }

    @objc private func applicationDidReceiveMemoryWarning() {
        SiteModeChildLimits.shared.stateChanged("memory warning")
    }

    @objc private func minimizeTimerFired() {
        minimizeTimer = nil
        guard UIApplication.shared.applicationState == .inactive, !minimizedSinceActive else {
            return
        }
        minimizedSinceActive = true
        Self.askEngineToFreeMemory()
    }

    /// Named workaround (A4): the engine has no public "free memory now"
    /// call. Its app shell (Gecko's AppShellDelegate, the app's UIApplication delegate) frees
    /// memory on its way to the background ("application-background", then "memory-pressure"
    /// "heap-minimize" to every process); going that way and straight back to the foreground
    /// frees the same memory while the window stays visible. Only while the engine has that
    /// method; otherwise nothing happens.
    private static func askEngineToFreeMemory() {
        let selector = NSSelectorFromString("handleForegroundTransition:")
        guard let delegate = UIApplication.shared.delegate as? NSObject,
              delegate.responds(to: selector),
              let method = delegate.method(for: selector) else {
            return
        }
        typealias ForegroundTransition = @convention(c) (AnyObject, Selector, Bool) -> Void
        let transition = unsafeBitCast(method, to: ForegroundTransition.self)
        transition(delegate, selector, false)
        transition(delegate, selector, true)
    }
}

/// P10 after RunningBoard (see SiteModeMemory's P10 notes): follows the engine's children and
/// reads a child's limit back after every state update RunningBoard publishes for it
/// (SiteModeMemory.runningBoardUpdateCheckDelays), and every child's limit at
/// SiteModeMemory.childCheckDelays after the engine reports a new child and at
/// SiteModeMemory.stateChangeCheckDelays after each app state change or memory warning, setting it
/// again where RunningBoard put its own value back. Only processes inside the app's own PlugIns
/// folder are touched. All work runs on one serial queue, only at those times; nothing repeats
/// on its own, and a child's RunningBoard watch ends with the child.
nonisolated final class SiteModeChildLimits: @unchecked Sendable {
    static let shared = SiteModeChildLimits()

    private nonisolated struct Child {
        let processType: String
        let limitMB: Int
        var setAgainCount: Int
        /// RunningBoard's process monitor for this child (nil where RunningBoard does not offer it).
        var watch: Any?
    }

    private let queue = DispatchQueue(label: "SiteMode.childLimits", qos: .utility)
    private let log = OSLog(subsystem: "SiteMode", category: "memory")
    private var children: [Int32: Child] = [:]
    private var plugInsPath: String?

    func childStarted(pid: Int32, processType: String, limitMB: Int) {
        queue.async {
            if let previous = self.children[pid] {
                stopProcessStateWatch(previous.watch)
            }
            let watch = startProcessStateWatch(pid, self.queue) { [weak self] exited in
                self?.runningBoardUpdated(pid: pid, exited: exited)
            }
            self.children[pid] = Child(processType: processType, limitMB: limitMB, setAgainCount: 0, watch: watch)
            os_log("P10: pid %{public}d (%{public}@) followed %{public}@",
                   log: self.log, type: .default, pid, processType as NSString,
                   (watch != nil ? "through RunningBoard's updates" : "at fixed times only (no RunningBoard monitor)") as NSString)
            // A new child often comes with a change in the others (a page starting media).
            self.scheduleChecks(after: .childStarted, reason: "a new \(processType) child")
        }
    }

    func stateChanged(_ reason: String) {
        queue.async {
            self.scheduleChecks(after: .appStateChanged, reason: reason)
        }
    }

    /// RunningBoard published a new state for `pid` (or its end). On `queue` only.
    private func runningBoardUpdated(pid: Int32, exited: Bool) {
        guard let child = children[pid] else {
            return
        }
        if exited {
            forget(pid, child: child, why: "ended")
            return
        }
        for delay in SiteModeMemory.limitCheckDelays(after: .runningBoardUpdate) {
            queue.asyncAfter(deadline: .now() + delay) {
                self.check(pid, reason: "a RunningBoard update")
            }
        }
    }

    /// On `queue` only.
    private func scheduleChecks(after event: SiteModeMemory.LimitCheckEvent, reason: String) {
        guard !children.isEmpty else {
            return
        }
        for delay in SiteModeMemory.limitCheckDelays(after: event) {
            queue.asyncAfter(deadline: .now() + delay) {
                for pid in Array(self.children.keys).sorted() {
                    self.check(pid, reason: reason)
                }
            }
        }
    }

    /// On `queue` only.
    private func forget(_ pid: Int32, child: Child, why: String) {
        stopProcessStateWatch(child.watch)
        children[pid] = nil
        os_log("P10: pid %{public}d (%{public}@) %{public}@, no longer checked",
               log: log, type: .default, pid, child.processType as NSString, why as NSString)
    }

    /// On `queue` only.
    private func check(_ pid: Int32, reason: String) {
        guard var child = children[pid] else {
            return
        }
        var active: Int32 = 0
        var inactive: Int32 = 0
        let current: SiteModeMemory.JetsamLimits? = getJetsamTaskLimits(pid, &active, &inactive)
            ? SiteModeMemory.JetsamLimits(active: Int(active), inactive: Int(inactive)) : nil
        switch SiteModeMemory.childLimitAction(wantMB: child.limitMB, current: current,
                                               executablePath: executablePathForPID(pid),
                                               plugInsPath: ownPlugInsPath()) {
        case .keep:
            break
        case .forget:
            forget(pid, child: child, why: "ended or is not in the app's PlugIns folder")
        case .set:
            setJetsamTaskLimit(pid, Int32(clamping: child.limitMB))
            child.setAgainCount += 1
            children[pid] = child
            os_log("P10: pid %{public}d (%{public}@) had %{public}d / %{public}d MB after %{public}@, set again to %{public}d MB (%{public}d times)",
                   log: log, type: .default, pid, child.processType as NSString,
                   Int32(clamping: current?.active ?? -2), Int32(clamping: current?.inactive ?? -2),
                   reason as NSString, Int32(clamping: child.limitMB), Int32(clamping: child.setAgainCount))
        }
    }

    /// The app's own PlugIns folder as the kernel names it (links resolved). On `queue` only.
    private func ownPlugInsPath() -> String {
        if let plugInsPath {
            return plugInsPath
        }
        var path = Bundle.main.builtInPlugInsPath ?? ""
        if let resolved = realpath(path, nil) {
            path = String(cString: resolved)
            free(resolved)
        }
        plugInsPath = path
        return path
    }
}
