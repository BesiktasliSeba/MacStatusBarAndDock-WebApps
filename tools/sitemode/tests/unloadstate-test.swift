// Mac test of SiteModeUnloadState (tools/sitemode/test-unloadstate.sh): the 64-bit state a site app
// publishes for MacStatusBar&Dock's background unloading. The fixed values below are the ones the
// tweak's own Mac test decodes, so both sides read the same bits.

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL"): \(what)")
    if !ok { failures += 1 }
}

// Shown, nothing busy.
let shown = SiteModeUnloadState.current(pid: 4321, hiddenAt: nil, keepRunning: false, mediaPlaying: false, downloading: false)
check(shown.rawValue == 0x0000_0000_0010_E101, "shown: valid flag, pid 4321, no time (got \(String(shown.rawValue, radix: 16)))")

// Hidden at 1,800,000,000 s.
let hidden = SiteModeUnloadState.current(pid: 4321, hiddenAt: Date(timeIntervalSince1970: 1_800_000_000), keepRunning: false, mediaPlaying: false, downloading: false)
check(hidden.rawValue == 0x6B49_D200_0010_E103, "hidden: valid + hidden, pid, time (got \(String(hidden.rawValue, radix: 16)))")
check(SiteModeUnloadState(rawValue: hidden.rawValue) == hidden, "hidden: decodes to itself")

// Every busy reason.
let busy = SiteModeUnloadState.current(pid: 99999, hiddenAt: Date(timeIntervalSince1970: 1_800_000_000), keepRunning: true, mediaPlaying: true, downloading: true)
check(busy.rawValue == 0x6B49_D200_0186_9F1F, "busy: keep running + media + download (got \(String(busy.rawValue, radix: 16)))")
check(!busy.flags.intersection(.busy).isEmpty && hidden.flags.intersection(.busy).isEmpty, "busy flags tell 'not now'")

// A pid that does not fit in 24 bits is published as 0 (never matches a running app).
let wide = SiteModeUnloadState(flags: [.valid, .hidden], pid: 0x100_0000, hiddenSince: 5)
check(SiteModeUnloadState(rawValue: wide.rawValue).pid == 0, "a pid over 24 bits is published as 0")

// A time before 1970 or 0 still reads as hidden (1), a time past 2106 is capped.
let early = SiteModeUnloadState.current(pid: 7, hiddenAt: Date(timeIntervalSince1970: 0), keepRunning: false, mediaPlaying: false, downloading: false)
check(early.hiddenSince == 1, "hidden at 0 s is published as 1 (hidden, not shown)")
let late = SiteModeUnloadState.current(pid: 7, hiddenAt: Date(timeIntervalSince1970: 9e12), keepRunning: false, mediaPlaying: false, downloading: false)
check(late.hiddenSince == UInt32.max, "a time past 2106 is capped")

check(SiteModeUnloadState.notificationName(for: "local.webapp.0123456789abcdef") == "com.besiktasliseba.msbd.webapp.state.local.webapp.0123456789abcdef", "the notification name")
check(SiteModeUnloadState.changedName == "com.besiktasliseba.msbd.webapp.statechanged", "the changed name")

if failures > 0 {
    print("unloadstate-test: \(failures) failed")
    exit(1)
}
print("unloadstate-test: all checks pass")
