//
//  SiteModeUnload.swift
//  Reynard
//
//  Site mode's part of MacStatusBar&Dock's background unloading. Added in the
//  MacStatusBarAndDock-WebApps fork.
//

import Foundation
import UIKit

/// MacStatusBar&Dock ends a web app that stayed hidden for a while (10, 20 or 30 minutes by the
/// iPad's memory), or hidden apps least recently used first when iPadOS warns that memory runs
/// short. The app's side:
///
/// - It publishes its state (SiteModeUnloadState) when it starts, goes to the background, comes
///   back, and when media or a download starts or ends. Keep Running (the `KeepRunning` key),
///   media playing and a running download each mean "not now".
/// - Going to the background, it notes the time in its own defaults; coming back, it removes the
///   note. Reynard saves the page's session (address, history, scroll position, form fields) when
///   the app leaves the front, so a note left at launch means the previous process ended while the
///   app was hidden (unloaded, or ended by iPadOS for memory): the page is restored from that
///   session instead of opening the start page (TabManagerImplementation.createInitialTab).
/// - Nothing runs on a timer; the tweak reads the state when it decides.
final class SiteModeUnload {
    static let shared = SiteModeUnload()

    private static let hiddenAtKey = "SiteMode.hiddenAt"

    /// The previous process ended while the app was hidden. Read once, at the first use (main.swift,
    /// before the engine and before this process notes anything).
    let previousProcessEndedHidden: Bool

    private var started = false
    private var hiddenAt: Date?
    private var mediaPlaying = false
    private var downloading = false

    private init() {
        previousProcessEndedHidden = SiteMode.isEnabled
            && UserDefaults.standard.object(forKey: Self.hiddenAtKey) != nil
    }

    func start() {
        guard SiteMode.isEnabled, !started else {
            return
        }
        started = true
        // This process starts shown (or is about to be); a note of the previous one is used up.
        UserDefaults.standard.removeObject(forKey: Self.hiddenAtKey)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(applicationDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(downloadsChanged),
                           name: .downloadStoreDidChange, object: nil)
        publish()
    }

    /// From SystemMediaSession: whether any page of the app plays media now.
    func setMediaPlaying(_ playing: Bool) {
        guard started, playing != mediaPlaying else {
            return
        }
        mediaPlaying = playing
        publish()
    }

    @objc private func applicationDidEnterBackground() {
        let now = Date()
        hiddenAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.hiddenAtKey)
        UserDefaults.standard.synchronize()
        publish()
    }

    @objc private func applicationWillEnterForeground() {
        hiddenAt = nil
        UserDefaults.standard.removeObject(forKey: Self.hiddenAtKey)
        publish()
    }

    @objc private func downloadsChanged() {
        let now = DownloadStore.shared.hasActiveDownloads
        guard now != downloading else {
            return
        }
        downloading = now
        publish()
    }

    private func publish() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            return
        }
        let state = SiteModeUnloadState.current(
            pid: ProcessInfo.processInfo.processIdentifier,
            hiddenAt: hiddenAt,
            keepRunning: SiteMode.current?.keepRunning ?? false,
            mediaPlaying: mediaPlaying,
            downloading: downloading
        )
        publishNotifyState(SiteModeUnloadState.notificationName(for: bundleIdentifier), state.rawValue,
                           SiteModeUnloadState.changedName)
    }
}
