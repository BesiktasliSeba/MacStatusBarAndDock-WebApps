//
//  SiteModeUnloadState.swift
//  Reynard
//
//  The state a site app publishes for MacStatusBar&Dock's background unloading. Added in the
//  MacStatusBarAndDock-WebApps fork. Foundation only, so tools/sitemode/test-unloadstate.sh runs
//  this very code on a Mac.
//

import Foundation

/// MacStatusBar&Dock ends a web app that stayed hidden for a while, or when iPadOS runs short of
/// memory, and the app opens again where it was (SiteModeUnload). The app tells the tweak whether
/// that may happen through the 64-bit state of a Darwin notification name of its own
/// (`notificationName(for:)`), and posts `changedName` after each change. The state:
///
/// - bits 0-7: `Flags`;
/// - bits 8-31: the app's process ID, so a state left from an earlier process is never taken for
///   this one;
/// - bits 32-63: when the app was hidden, in seconds since 1970 (0 while it is shown).
///
/// A web app that publishes no state, or one without `Flags.valid`, is never unloaded.
nonisolated struct SiteModeUnloadState: Equatable {
    nonisolated struct Flags: OptionSet, Equatable {
        let rawValue: UInt8

        /// The app publishes this state and opens again where it was after an unload.
        static let valid = Flags(rawValue: 1 << 0)
        /// The app is in the background (no window of it is shown).
        static let hidden = Flags(rawValue: 1 << 1)
        /// The app's `KeepRunning` key is on.
        static let keepRunning = Flags(rawValue: 1 << 2)
        /// A page of the app is playing media.
        static let mediaPlaying = Flags(rawValue: 1 << 3)
        /// A download of the app is running.
        static let downloading = Flags(rawValue: 1 << 4)

        /// Any of these means "not now".
        static let busy: Flags = [.keepRunning, .mediaPlaying, .downloading]
    }

    static let namePrefix = "com.besiktasliseba.msbd.webapp.state."
    static let changedName = "com.besiktasliseba.msbd.webapp.statechanged"

    static func notificationName(for bundleIdentifier: String) -> String {
        return namePrefix + bundleIdentifier
    }

    var flags: Flags
    var pid: Int32
    /// Seconds since 1970 when the app was hidden; 0 while it is shown.
    var hiddenSince: UInt32

    init(flags: Flags, pid: Int32, hiddenSince: UInt32) {
        self.flags = flags
        self.pid = pid
        self.hiddenSince = hiddenSince
    }

    init(rawValue: UInt64) {
        flags = Flags(rawValue: UInt8(truncatingIfNeeded: rawValue))
        pid = Int32(truncatingIfNeeded: (rawValue >> 8) & 0xFF_FFFF)
        hiddenSince = UInt32(truncatingIfNeeded: rawValue >> 32)
    }

    /// The 64-bit value published. A process ID that does not fit in 24 bits is published as 0,
    /// which never matches a running app, so such an app is never unloaded.
    var rawValue: UInt64 {
        let pidBits: UInt64 = pid > 0 && pid <= 0xFF_FFFF ? UInt64(pid) : 0
        return UInt64(flags.rawValue) | (pidBits << 8) | (UInt64(hiddenSince) << 32)
    }

    /// The state of a site app: shown, or hidden since `hiddenAt`.
    static func current(pid: Int32, hiddenAt: Date?, keepRunning: Bool, mediaPlaying: Bool, downloading: Bool) -> SiteModeUnloadState {
        var flags: Flags = [.valid]
        var since: UInt32 = 0
        if let hiddenAt {
            flags.insert(.hidden)
            let seconds = hiddenAt.timeIntervalSince1970
            since = seconds <= 1 ? 1 : (seconds >= Double(UInt32.max) ? UInt32.max : UInt32(seconds))
        }
        if keepRunning {
            flags.insert(.keepRunning)
        }
        if mediaPlaying {
            flags.insert(.mediaPlaying)
        }
        if downloading {
            flags.insert(.downloading)
        }
        return SiteModeUnloadState(flags: flags, pid: pid, hiddenSince: since)
    }
}
