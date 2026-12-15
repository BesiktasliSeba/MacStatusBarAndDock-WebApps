// Mac test of browser/Reynard/Client/SiteMode/SiteModeMemory.swift (site mode's memory cuts),
// compiled together with it by tools/sitemode/test-memory.sh. Argument: the committed engine
// defaults file (tools/sitemode/0-webapps.js), which must be SiteModeMemory's own text.

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS  " : "FAIL  ") + what)
    if !ok {
        failures += 1
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    print("usage: memory-test <0-webapps.js> | --print-defaults")
    exit(2)
}
if arguments[1] == "--print-defaults" {
    print(SiteModeMemory.defaultPrefsFile, terminator: "")
    exit(0)
}

// The engine defaults file is the code's own text, and loads after the engine's files.
let committed = (try? String(contentsOfFile: arguments[1], encoding: .utf8)) ?? ""
check(committed == SiteModeMemory.defaultPrefsFile, "tools/sitemode/0-webapps.js is SiteModeMemory.defaultPrefsFile (one source)")
check(SiteModeMemory.defaultPrefsFileName == (arguments[1] as NSString).lastPathComponent, "the file's name is defaultPrefsFileName")
let name = Array(SiteModeMemory.defaultPrefsFileName.utf8)
check(name.lexicographicallyPrecedes(Array("PdfJsDefaultPrefs.js".utf8)) && name.lexicographicallyPrecedes(Array("mobile.js".utf8)),
      "its name sorts before the engine's defaults files byte by byte, so Gecko (reverse order, last wins) reads it last")

// The cuts' values.
let expected: [String: String] = [
    "dom.ipc.processPrelaunch.enabled": "false",
    "network.process.enabled": "false",
    "fission.webContentIsolationStrategy": "2",
    "dom.ipc.processCount": "1",
    "apz.y_stationary_size_multiplier": "\"1.5\"",
    "apz.y_skate_size_multiplier": "\"1.5\"",
    "gfx.webrender.compositor.surface-pool-size": "4",
    "image.mem.surfacecache.max_size_kb": "65536",
    "image.mem.surfacecache.min_expiration_ms": "30000",
    "browser.sessionhistory.max_total_viewers": "2",
    "browser.cache.memory.capacity": "8192",
    "gfx.canvas.accelerated.cache-size": "64",
    "gfx.canvas.accelerated.reserve-empty-cache": "16",
    "toolkit.telemetry.enabled": "false",
    "datareporting.healthreport.uploadEnabled": "false",
    "extensions.systemAddon.update.enabled": "false",
    "extensions.getAddons.cache.enabled": "false",
    "extensions.update.enabled": "false",
    "media.rdd-process.enabled": "false",
    "media.utility-process.enabled": "false",
    "javascript.options.mem.gc_balanced_heap_limits": "true",
    "javascript.options.mem.gc_low_frequency_heap_growth": "120",
    "javascript.options.mem.gc_high_frequency_large_heap_growth": "120",
    "gfx.font_rendering.wordcache.maxentries": "2000",
    "gfx.webrender.picture-tile-width": "512",
    "gfx.webrender.max-shared-surface-size": "1024",
]
let names = SiteModeMemory.prefs.map(\.name)
check(Set(names).count == names.count, "each pref is listed once")
check(Set(names) == Set(expected.keys), "the prefs are P1-P9, P11-P14, telemetry off and add-on update traffic off, nothing else")

// Engine traffic that is not the site: a 10-minute network log capture saw aus5.mozilla.org (system add-on update,
// ProductAddonChecker) and services.addons.mozilla.org (add-on metadata, AddonRepository) at +31 s: both off in the file.
let addonTrafficOff = ["extensions.systemAddon.update.enabled", "extensions.getAddons.cache.enabled", "extensions.update.enabled"]
for name in addonTrafficOff {
    check(SiteModeMemory.defaultPrefsFile.contains("pref(\"\(name)\", false);"), "\(name) is off in the engine defaults file")
}
// Kept on purpose (security, privacy or Reynard's own settings): no cut may touch them.
let keptTrafficPrefixes = ["network.trr.", "doh-rollout.", "browser.region.", "network.connectivity-service.", "services.settings.",
                           "security.", "extensions.blocklist.", "browser.safebrowsing.", "privacy.trackingprotection."]
check(!names.contains { name in keptTrafficPrefixes.contains { name.hasPrefix($0) } },
      "DoH, region, connectivity checks, Remote Settings, security and tracking protection prefs are left to the engine")
for pref in SiteModeMemory.prefs {
    check(expected[pref.name] == pref.value.literal, "\(pref.name) = \(pref.value.literal)")
}
check(SiteModeMemory.defaultPrefsFile.components(separatedBy: "\n").filter { $0.hasPrefix("pref(\"") }.count == names.count
      && SiteModeMemory.userPrefsFile.components(separatedBy: "\n").filter { $0.hasPrefix("user_pref(\"") }.count == names.count,
      "both files carry every pref, as pref() and user_pref() lines")
check(SiteModeMemory.runtimeDefaults["apz.y_skate_size_multiplier"] as? String == "1.5"
      && SiteModeMemory.runtimeDefaults["dom.ipc.processCount"] as? Int == 1
      && SiteModeMemory.runtimeDefaults["network.process.enabled"] as? Bool == false
      && SiteModeMemory.runtimeDefaults.count == names.count,
      "the runtime defaults: floats as strings, ints, booleans")

// P10.
let limits: [(String, Int, Int)] = [
    ("tab", 2048, 512), ("tab", 4096, 1024), ("tab", 8192, 1536), ("tab", 16384, 1536),
    ("gpu", 2048, 384), ("gpu", 3072, 384), ("gpu", 4096, 512), ("gpu", 6144, 768), ("gpu", 8192, 768), ("gpu", 16384, 768),
    ("socket", 8192, 256), ("rdd", 4096, 256), ("utility", 2048, 256), ("", 4096, 256),
]
for (type, memory, limit) in limits {
    check(SiteModeMemory.jetsamLimitMB(processType: type, physicalMemoryMB: memory) == limit,
          "P10: a \(type.isEmpty ? "child of unknown type" : type) process on \(memory) MB gets \(limit) MB")
}

// P10 after RunningBoard: read back, set again, only the app's own children.
// Paths as the kernel reports them on a rootless jailbreak (/var/jb is a link into /private/preboot).
let plugIns = "/private/preboot/ABC123/jb-x/procursus/Applications/Site.app/PlugIns"
let helper = plugIns + "/Reynard Helper.appex/Site Helper"
typealias Limits = SiteModeMemory.JetsamLimits
let p10Cases: [(String, Int, Limits?, String?, String, SiteModeMemory.ChildLimitAction)] = [
    ("own limit kept", 256, Limits(active: 256, inactive: 256), helper, plugIns, .keep),
    ("RunningBoard's entitled limit (4.5 GB) on a 6 GB iPad", 256, Limits(active: 4608, inactive: 4608), helper, plugIns, .set),
    ("RunningBoard's entitled limit (3 GB) on a 4 GB iPad", 993, Limits(active: 3072, inactive: 3072), helper, plugIns, .set),
    ("Reynard's own 75 % before site mode's", 708, Limits(active: 4250, inactive: 4250), helper, plugIns, .set),
    ("only the inactive limit differs", 496, Limits(active: 496, inactive: 3072), helper, plugIns, .set),
    ("no limit (-1)", 256, Limits(active: -1, inactive: -1), helper, plugIns, .set),
    ("the kernel did not say", 256, nil, helper, plugIns, .set),
    ("the child ended (no path)", 256, Limits(active: 4608, inactive: 4608), nil, plugIns, .forget),
    ("the number now belongs to another app", 256, Limits(active: 4608, inactive: 4608),
     "/private/preboot/ABC123/jb-x/procursus/Applications/Other.app/PlugIns/Reynard Helper.appex/Other Helper", plugIns, .forget),
    ("a folder that only starts like ours", 256, Limits(active: 4608, inactive: 4608),
     "/private/preboot/ABC123/jb-x/procursus/Applications/Site.app/PlugIns2/x", plugIns, .forget),
    ("a system process", 256, Limits(active: 4608, inactive: 4608), "/usr/libexec/runningboardd", plugIns, .forget),
    ("a path that climbs out with ..", 256, Limits(active: 4608, inactive: 4608), plugIns + "/../../Other.app/x", plugIns, .forget),
    ("the folder itself", 256, Limits(active: 4608, inactive: 4608), plugIns, plugIns, .forget),
    ("no PlugIns folder known", 256, Limits(active: 4608, inactive: 4608), helper, "", .forget),
    ("/var and /private/var name the same folder", 1416,
     Limits(active: 4608, inactive: 4608), "/private/var/containers/Bundle/Application/X/Site.app/PlugIns/H.appex/H",
     "/var/containers/Bundle/Application/X/Site.app/PlugIns/", .set),
]
for (what, want, current, path, folder, expected) in p10Cases {
    check(SiteModeMemory.childLimitAction(wantMB: want, current: current, executablePath: path, plugInsPath: folder) == expected,
          "P10 after RunningBoard: \(what) -> \(expected)")
}
let childDelays = SiteModeMemory.childCheckDelays
let stateDelays = SiteModeMemory.stateChangeCheckDelays
check(childDelays == childDelays.sorted() && Set(childDelays).count == childDelays.count && childDelays.first! > 0
      && childDelays.first! <= 0.25 && childDelays.last! >= 4 && childDelays.last! <= 10 && childDelays.count <= 8,
      "P10: a new child is read back from 0.25 s to between 4 and 10 s, at most 8 times, then nothing")
check(stateDelays == stateDelays.sorted() && stateDelays.first == 0 && stateDelays.last! >= 1 && stateDelays.last! <= 5
      && stateDelays.count <= 4,
      "P10: a state change is read back at once and up to a few seconds after, at most 4 times")

// P10 between the fixed read-backs: RunningBoard puts its own limit back later, with
// no app state change (media starting in an existing child, a state update of the app while it stays
// in front), and publishes a state update for that child just before or just after it writes. A timed
// model of one child: every write of RunningBoard's 3072 MB must be undone within 1.5 s.
let rbDelays = SiteModeMemory.runningBoardUpdateCheckDelays
check(rbDelays == rbDelays.sorted() && rbDelays.first == 0 && rbDelays.last! >= 0.5 && rbDelays.last! <= 2 && rbDelays.count <= 3,
      "P10: a RunningBoard update of a child is read back at once and up to 2 s after, at most 3 times")
check(SiteModeMemory.limitCheckDelays(after: .childStarted) == childDelays
      && SiteModeMemory.limitCheckDelays(after: .appStateChanged) == stateDelays
      && SiteModeMemory.limitCheckDelays(after: .runningBoardUpdate) == rbDelays,
      "P10: each event has its own read-backs")

/// One child, want 993 MB. `writes`: (time RunningBoard writes 3072 MB, update published this many s after the write
/// (negative: before)). Returns the longest time the limit stayed wrong after a write (s), within `horizon`.
func longestWrong(policy: (SiteModeMemory.LimitCheckEvent) -> [TimeInterval], writes: [(TimeInterval, TimeInterval)],
                  appStateChanges: [TimeInterval], horizon: TimeInterval) -> TimeInterval {
    enum Event { case write, update, appState, check }
    var events: [(TimeInterval, Event)] = [(0, .update)]  // the first update comes when the watch starts
    for delay in policy(.childStarted) { events.append((delay, .check)) }
    for (time, updateOffset) in writes {
        events.append((time, .write))
        events.append((time + updateOffset, .update))
    }
    for time in appStateChanges { events.append((time, .appState)) }
    var limit = 993
    var wrongSince: TimeInterval? = nil
    var longest: TimeInterval = 0
    var index = 0
    while true {
        events.sort { $0.0 < $1.0 }
        guard index < events.count, events[index].0 <= horizon else { break }
        let (time, event) = events[index]
        index += 1
        switch event {
        case .write:
            limit = 3072
            if wrongSince == nil { wrongSince = time }
        case .update:
            for delay in policy(.runningBoardUpdate) { events.append((time + delay, .check)) }
        case .appState:
            for delay in policy(.appStateChanged) { events.append((time + delay, .check)) }
        case .check:
            if limit != 993 {
                limit = 993
                longest = max(longest, time - (wrongSince ?? time))
                wrongSince = nil
            }
        }
    }
    if let since = wrongSince { longest = max(longest, horizon - since) }
    return longest
}
let laterWrites: [(TimeInterval, TimeInterval)] = [(30, 0.004), (300, -0.05), (301.5, 0.2), (900, 0.9)]
let fixed = longestWrong(policy: SiteModeMemory.limitCheckDelays(after:), writes: laterWrites, appStateChanges: [], horizon: 1200)
check(fixed <= 1.5, String(format: "P10: RunningBoard's later writes (+30 s, +5 min, +15 min) are undone within 1.5 s (longest %.2f s)", fixed))
let before = longestWrong(policy: { event in event == .runningBoardUpdate ? [] : SiteModeMemory.limitCheckDelays(after: event) },
                          writes: laterWrites, appStateChanges: [], horizon: 1200)
check(before > 60, String(format: "P10: the same model with the fixed read-backs only leaves the limit wrong (%.0f s)", before))
let withState = longestWrong(policy: SiteModeMemory.limitCheckDelays(after:), writes: [(10, 0.3), (10.2, -0.1)], appStateChanges: [10], horizon: 60)
check(withState <= 1.5, String(format: "P10: a write together with an app state change is undone within 1.5 s (%.2f s)", withState))

// A2.
check((1...5).allSatisfy(SiteModeMemory.keepsHistoryPicture) && !SiteModeMemory.keepsHistoryPicture(distance: 6)
      && SiteModeMemory.keepsHistoryPicture(distance: -5) && !SiteModeMemory.keepsHistoryPicture(distance: -6),
      "A2: the 5 nearest back and forward pages keep their picture")
check(SiteModeMemory.historyPictureScale == 0.5 && SiteModeMemory.minimizeAfterInactive == 300, "A2 half scale; A4 after 5 minutes")

// A3: profiles.ini.
let ini = """
[Install4F96D1932A9F858E]
Default=other.default
Locked=1

[Profile1]
Name=absolute
IsRelative=0
Path=/var/mobile/elsewhere

[Profile0]
Name=default
IsRelative=1
Path=dtvb4hwf.default
Default=1

[Profile2]
Name=escape
IsRelative=1
Path=../outside

[Profile3]
Name=again
IsRelative=1
Path=dtvb4hwf.default

[Profile4]
IsRelative=1
Path=Profiles/abc.second

[General]
StartWithLastProfile=1
Version=2
"""
check(SiteModeMemory.profilePaths(profilesIni: ini) == ["dtvb4hwf.default", "Profiles/abc.second"],
      "profiles.ini: relative profiles only, never an absolute path, \"..\", an install section, or the same one twice")
check(!SiteModeMemory.isSafeRelativePath("a//b") && !SiteModeMemory.isSafeRelativePath("./a") && !SiteModeMemory.isSafeRelativePath("")
      && !SiteModeMemory.isSafeRelativePath("a\\..\\b") && SiteModeMemory.isSafeRelativePath("a.default"), "unsafe relative paths refused")

// A3: user.js written into each profile, a dropped pref taken out of prefs.js.
let fm = FileManager.default
let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sitemode-memory-\(getpid())", isDirectory: true)
let firefox = root.appendingPathComponent("firefox", isDirectory: true)
let profile = firefox.appendingPathComponent("dtvb4hwf.default", isDirectory: true)
let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
try? fm.createDirectory(at: profile, withIntermediateDirectories: true)
try? fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
try? fm.createDirectory(at: firefox.appendingPathComponent("Profiles"), withIntermediateDirectories: true)
try? fm.createSymbolicLink(at: firefox.appendingPathComponent("Profiles/abc.second"), withDestinationURL: elsewhere)
check(SiteModeMemory.writeUserPrefs(profilesDirectory: firefox) == 0, "no profiles.ini yet (first launch): nothing written")
try? ini.write(to: firefox.appendingPathComponent("profiles.ini"), atomically: true, encoding: .utf8)
try? "foo.dropped\ndom.ipc.processCount\n".write(to: profile.appendingPathComponent(SiteModeMemory.managedNamesFileName), atomically: true, encoding: .utf8)
try? "// prefs.js\nuser_pref(\"foo.dropped\", 1);\nuser_pref(\"keep.me\", 2);\nuser_pref(\"foo.dropped.other\", 3);\n"
    .write(to: profile.appendingPathComponent("prefs.js"), atomically: true, encoding: .utf8)
check(SiteModeMemory.writeUserPrefs(profilesDirectory: firefox) == 1, "one profile written; the profile behind a link is left alone")
check((try? String(contentsOf: profile.appendingPathComponent("user.js"), encoding: .utf8)) == SiteModeMemory.userPrefsFile, "user.js is the cuts")
check(!fm.fileExists(atPath: elsewhere.appendingPathComponent("user.js").path), "nothing written through the link")
let prefsJS = (try? String(contentsOf: profile.appendingPathComponent("prefs.js"), encoding: .utf8)) ?? ""
check(!prefsJS.contains("user_pref(\"foo.dropped\",") && prefsJS.contains("user_pref(\"keep.me\", 2);") && prefsJS.contains("user_pref(\"foo.dropped.other\", 3);"),
      "a pref dropped from the list leaves prefs.js; other prefs (even with the same start) stay")
check((try? String(contentsOf: profile.appendingPathComponent(SiteModeMemory.managedNamesFileName), encoding: .utf8)) == names.joined(separator: "\n") + "\n",
      "the names written are kept for next time")
check(SiteModeMemory.writeUserPrefs(profilesDirectory: firefox) == 1
      && (try? String(contentsOf: profile.appendingPathComponent("user.js"), encoding: .utf8)) == SiteModeMemory.userPrefsFile,
      "a second start: the same user.js")
check(SiteModeMemory.profilesDirectory(environment: ["MOZ_APP_DATA": "/tmp/x/.mozilla/firefox"])?.path == "/tmp/x/.mozilla/firefox"
      && SiteModeMemory.profilesDirectory(environment: [:])?.path.hasSuffix("/Application Support/.mozilla/firefox") == true,
      "the profiles folder: MOZ_APP_DATA where set, else Application Support/.mozilla/firefox")
try? fm.removeItem(at: root)

print("memory-test: \(failures) failed")
exit(failures == 0 ? 0 : 1)
