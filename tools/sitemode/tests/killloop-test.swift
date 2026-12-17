// Mac test of site mode's crash-loop breaker (SiteMode.reloadsAfterKill in
// browser/Reynard/Client/SiteMode/SiteMode.swift). tools/sitemode/test-killloop.sh builds it
// with that file's "Content Process Kills" part, taken out of the file as it is (the rest of
// the file needs UIKit and the engine).

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS  " : "FAIL  ") + what)
    if !ok {
        failures += 1
    }
}

/// Kills at the given seconds; returns how many reloads the breaker allowed before it stopped
/// (or all of them when it never stopped).
func reloads(killsAt seconds: [TimeInterval]) -> (allowed: Int, stoppedAt: Int?) {
    var recent: [Date] = []
    let start = Date(timeIntervalSince1970: 1_000_000)
    var allowed = 0
    for (index, second) in seconds.enumerated() {
        if SiteMode.reloadsAfterKill(at: start.addingTimeInterval(second), recentKills: &recent) {
            allowed += 1
        } else {
            return (allowed, index)
        }
    }
    return (allowed, nil)
}

// A page killed at every load (about once a second): stopped at the third kill.
let fast = reloads(killsAt: [0, 1, 2, 3, 4])
check(fast.stoppedAt == 2 && fast.allowed == 2, "a page killed every second: 2 reloads, the error page at the 3rd kill")

// A heavy page killed every 20 s: the old 30 s window never saw 3 kills.
let slow = reloads(killsAt: (0..<20).map { TimeInterval($0) * 20 })
check(slow.stoppedAt == 2, "a page killed every 20 s: the error page at the 3rd kill (was: reloads for ever)")

// Killed every 60 s: still a loop.
let minute = reloads(killsAt: (0..<10).map { TimeInterval($0) * 60 })
check(minute.stoppedAt == 2, "a page killed every 60 s: the error page at the 3rd kill")

// A page that stays alive long enough between kills is not a loop.
let rare = reloads(killsAt: (0..<10).map { TimeInterval($0) * 600 })
check(rare.stoppedAt == nil && rare.allowed == 10, "a page killed every 10 minutes: always reloaded")

// Two quick kills, a long quiet time, then two more: the count started again.
let apart = reloads(killsAt: [0, 5, 400, 405])
check(apart.stoppedAt == nil && apart.allowed == 4, "2 kills, 400 s alive, 2 kills: all 4 reloaded")

// After the quiet time the third kill in a new run still stops it.
let again = reloads(killsAt: [0, 5, 400, 405, 410])
check(again.stoppedAt == 4, "2 kills, 400 s alive, then 3 quick kills: the error page at the 3rd of them")

if failures > 0 {
    print("killloop-test: \(failures) failed")
    exit(1)
}
print("killloop-test: all checks pass")
