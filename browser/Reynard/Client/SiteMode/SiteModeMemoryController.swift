//
//  SiteModeMemoryController.swift
//  Reynard
//
//  Site mode's memory work in the app process for MacStatusBar&Dock web apps. Added in the
//  MacStatusBarAndDock-WebApps fork.
//

import Foundation
import UIKit

/// Started from main.swift before the engine, only in site mode:
/// - A3: user.js with the memory cuts in every profile of the app (SiteModeMemory).
/// - P10: each Gecko child's jetsam limit, from Reynard's 75 % of the iPad's memory down to
///   its share (a content process min(1.5 GB, 25 %), the GPU process min(768 MB, 12.5 %),
///   every other child 256 MB).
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
        guard !isHost else {
            return
        }
        center.addObserver(self, selector: #selector(applicationWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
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
    }

    // MARK: - A4

    @objc private func applicationWillResignActive() {
        minimizeTimer?.invalidate()
        minimizeTimer = Timer.scheduledTimer(timeInterval: SiteModeMemory.minimizeAfterInactive, target: self,
                                             selector: #selector(minimizeTimerFired), userInfo: nil, repeats: false)
    }

    @objc private func applicationDidBecomeActive() {
        minimizeTimer?.invalidate()
        minimizeTimer = nil
        minimizedSinceActive = false
    }

    @objc private func applicationDidEnterBackground() {
        minimizeTimer?.invalidate()
        minimizeTimer = nil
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
