//
//  SiteModeMemory.swift
//  Reynard
//
//  Site mode's memory cuts for MacStatusBar&Dock web apps. Added in the
//  MacStatusBarAndDock-WebApps fork. Foundation only: tools/sitemode/test-memory.sh
//  runs this file on a Mac.
//

import Foundation

/// What site mode changes in Gecko to use less memory. Each web app is one site, so the
/// engine does not need a spare content process, a socket process, per-site processes,
/// a large painted area around the screen or big caches.
///
/// The prefs reach the engine three ways, so that every way the engine can be delivered
/// gets them:
/// - `defaultPrefsFile`: the engine's own defaults file, `defaults/pref/0-webapps.js`,
///   placed in the engine's `GeckoView.framework/Frameworks/` folder where MacStatusBar&Dock
///   unpacks the engine itself. Gecko reads that folder's files in reverse alphabetical
///   order and the last one wins, so the name sorts before `mobile.js` (which turns
///   `dom.ipc.processPrelaunch.enabled` on).
/// - `userPrefsFile`: `user.js` in each of the app's profiles, written before the engine
///   starts (`SiteModeMemoryController`). user.js wins over every defaults file.
/// - `runtimeDefaults`: the same values through `GeckoRuntime.setDefaultPrefs` at start,
///   for the first launch, before the app has a profile.
///
/// Spell checking is already off in this engine (`layout.spellcheckDefault` 0 in its
/// mobile.js); whether that stays is measured on the iPads first, so it is not listed here.
nonisolated enum SiteModeMemory {
    nonisolated enum Value: Equatable {
        case bool(Bool)
        case int(Int)
        /// Gecko keeps float prefs as strings ("1.5").
        case float(String)

        var literal: String {
            switch self {
            case .bool(let value): return value ? "true" : "false"
            case .int(let value): return String(value)
            case .float(let value): return "\"\(value)\""
            }
        }

        var runtimeValue: Any {
            switch self {
            case .bool(let value): return value
            case .int(let value): return value
            case .float(let value): return value
            }
        }
    }

    nonisolated struct Pref: Equatable {
        let name: String
        let value: Value
        /// Which cut it belongs to.
        let cut: String
    }

    /// The cuts P1 and P3-P9, P11-P14, telemetry off, and no add-on update traffic. (P2, networking in the
    /// parent, is no pref any more: Gecko 162 has no socket process, so networking always runs in the parent.)
    static let prefs: [Pref] = [
        Pref(name: "dom.ipc.processPrelaunch.enabled", value: .bool(false), cut: "P1 no spare content process"),
        Pref(name: "fission.webContentIsolationStrategy", value: .int(2), cut: "P3 one content process for the app's site"),
        Pref(name: "dom.ipc.processCount", value: .int(1), cut: "P3 one content process for the app's site"),
        Pref(name: "apz.y_stationary_size_multiplier", value: .float("1.5"), cut: "P4 smaller painted area around the screen"),
        Pref(name: "apz.y_skate_size_multiplier", value: .float("1.5"), cut: "P4 smaller painted area around the screen"),
        Pref(name: "gfx.webrender.compositor.surface-pool-size", value: .int(4), cut: "P5 fewer spare compositor surfaces"),
        Pref(name: "image.mem.surfacecache.max_size_kb", value: .int(65536), cut: "P6 decoded images: 64 MB at most"),
        Pref(name: "image.mem.surfacecache.min_expiration_ms", value: .int(30000), cut: "P6 decoded images expire after 30 s"),
        Pref(name: "browser.sessionhistory.max_total_viewers", value: .int(2), cut: "P7 two pages kept for Back"),
        Pref(name: "browser.cache.memory.capacity", value: .int(8192), cut: "P8 8 MB memory cache"),
        Pref(name: "gfx.canvas.accelerated.cache-size", value: .int(64), cut: "P9 smaller canvas cache"),
        Pref(name: "gfx.canvas.accelerated.reserve-empty-cache", value: .int(16), cut: "P9 smaller canvas cache"),
        Pref(name: "toolkit.telemetry.enabled", value: .bool(false), cut: "Telemetry off"),
        Pref(name: "datareporting.healthreport.uploadEnabled", value: .bool(false), cut: "Telemetry off"),
        // The media decoder process (RDD, ~15 MB in every app) and the utility processes (two on a video site,
        // ~29 MB) are left out: the site's own content process decodes its media.
        Pref(name: "media.rdd-process.enabled", value: .bool(false), cut: "P11 media decoding in the content process"),
        Pref(name: "media.utility-process.enabled", value: .bool(false), cut: "P11 media decoding in the content process"),
        Pref(name: "javascript.options.mem.gc_balanced_heap_limits", value: .bool(true), cut: "P12 smaller JavaScript heap growth"),
        Pref(name: "javascript.options.mem.gc_low_frequency_heap_growth", value: .int(120), cut: "P12 smaller JavaScript heap growth"),
        Pref(name: "javascript.options.mem.gc_high_frequency_large_heap_growth", value: .int(120), cut: "P12 smaller JavaScript heap growth"),
        Pref(name: "gfx.font_rendering.wordcache.maxentries", value: .int(2000), cut: "P13 smaller font word cache"),
        Pref(name: "gfx.webrender.picture-tile-width", value: .int(512), cut: "P14 smaller compositor tiles and texture pages"),
        Pref(name: "gfx.webrender.max-shared-surface-size", value: .int(1024), cut: "P14 smaller compositor tiles and texture pages"),
        // Besides the site, the engine's defaults asked Mozilla's update server (aus5) for system add-ons of a
        // desktop "Darwin_aarch64" build and fetched add-on metadata (services.addons). A web app has no add-ons
        // and the engine is updated only by its own delivery, so these are off. Kept on purpose: DNS over HTTPS
        // (Reynard's own setting, with its canary lookups and the region lookup DoHConfig waits for), the
        // connectivity checks it uses, and Remote Settings (certificate revocation, intermediates, tracking protection lists).
        Pref(name: "extensions.systemAddon.update.enabled", value: .bool(false), cut: "No system add-on or add-on update traffic"),
        Pref(name: "extensions.getAddons.cache.enabled", value: .bool(false), cut: "No system add-on or add-on update traffic"),
        Pref(name: "extensions.update.enabled", value: .bool(false), cut: "No system add-on or add-on update traffic"),
    ]

    static let defaultPrefsFileName = "0-webapps.js"

    private static func file(_ function: String, header: String) -> String {
        var lines = [
            "// \(header)",
            "// Written by MacStatusBar&Dock's web apps (site mode); see SiteModeMemory.swift.",
        ]
        var lastCut = ""
        for pref in prefs {
            if pref.cut != lastCut {
                lines.append("// \(pref.cut)")
                lastCut = pref.cut
            }
            lines.append("\(function)(\"\(pref.name)\", \(pref.value.literal));")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The engine's defaults file (`defaults/pref/0-webapps.js`).
    static var defaultPrefsFile: String {
        file("pref", header: "Site mode memory cuts: engine defaults.")
    }

    /// `user.js` for each profile of the app.
    static var userPrefsFile: String {
        file("user_pref", header: "Site mode memory cuts: read at every start, written again before it.")
    }

    /// The same values for `GeckoRuntime.setDefaultPrefs`.
    static var runtimeDefaults: [String: Any] {
        var values: [String: Any] = [:]
        for pref in prefs {
            values[pref.name] = pref.value.runtimeValue
        }
        return values
    }

    // MARK: - P10: each child process's jetsam limit

    /// The memory limit for a Gecko child process, in MB. Reynard sets 75 % of the iPad's
    /// memory for every child; in site mode a content process gets min(1.5 GB, 25 %), the
    /// GPU process 12.5 % between 384 and 768 MB and every other child 256 MB. The GPU
    /// process's floor: a heavy page's GPU process measured 240 to 295 MB on a 12.9-inch
    /// screen, more than an eighth of a 2 GB iPad.
    static func jetsamLimitMB(processType: String, physicalMemoryMB: Int) -> Int {
        switch processType {
        case "tab":
            return min(1536, physicalMemoryMB / 4)
        case "gpu":
            return min(768, max(384, physicalMemoryMB / 8))
        default:
            return 256
        }
    }

    // MARK: - P10: the limit stays after RunningBoard

    /// The engine's children are app extensions (the Helper), and iPadOS's RunningBoard keeps
    /// every app extension's memory limit itself. It applies its own value from the
    /// extension's point in iPadOS's jetsam table (the Helper's point has no limit of its
    /// own there, so the process default applies: with the Helper's increased memory
    /// entitlement that is about 75 % of the iPad's memory) when it takes a new child into
    /// its care and when it updates the child's state with the app's (active, inactive,
    /// background). That can be after the engine reported the child, so a limit set once at
    /// the report does not last. Site mode therefore follows each child's RunningBoard state
    /// (RunningBoard's process monitor for that child) and reads the child's limit back, setting
    /// it again, right after every update RunningBoard publishes for it, so that each time
    /// RunningBoard puts its own value back (a new state of the app, media starting in that
    /// child, a focus change) the child's limit is set again within about a second. The
    /// fixed read-backs after the report and after each app state change and memory warning
    /// stay as a second net, for an iPad whose RunningBoard does not offer the monitor.
    /// Nothing runs between those times: updates come only when a state changes.

    /// A child's limits as the kernel reports them, in MB.
    nonisolated struct JetsamLimits: Equatable {
        let active: Int
        let inactive: Int
    }

    /// What happens to a child after its limits were read back.
    nonisolated enum ChildLimitAction: Equatable {
        /// It has site mode's limit.
        case keep
        /// It has another limit (RunningBoard's), or the kernel did not say: set it again.
        case set
        /// The number is no longer one of this app's engine children (the child ended, or
        /// the number now belongs to another process): it is no longer followed.
        case forget
    }

    /// Read-backs after the engine reports a new child, in seconds after the report.
    static let childCheckDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 8]

    /// Read-backs after each app state change and memory warning, in seconds after it.
    static let stateChangeCheckDelays: [TimeInterval] = [0, 0.5, 2]

    /// Read-backs after RunningBoard published a new state for a child, in seconds after it:
    /// at once, and twice more because RunningBoard may set the limit just after it publishes.
    static let runningBoardUpdateCheckDelays: [TimeInterval] = [0, 0.25, 1]

    /// What makes site mode read the children's limits back.
    nonisolated enum LimitCheckEvent: Equatable {
        /// The engine reported a new child (all children are read back).
        case childStarted
        /// The app changed state or had a memory warning (all children are read back).
        case appStateChanged
        /// RunningBoard published a new state for one child (that child is read back).
        case runningBoardUpdate
    }

    /// The read-backs after `event`, in seconds after it.
    static func limitCheckDelays(after event: LimitCheckEvent) -> [TimeInterval] {
        switch event {
        case .childStarted: return childCheckDelays
        case .appStateChanged: return stateChangeCheckDelays
        case .runningBoardUpdate: return runningBoardUpdateCheckDelays
        }
    }

    /// What to do with a child that should have `wantMB`. `executablePath` is the kernel's
    /// path of the process now holding the number (nil when there is none); only a process
    /// inside the app's own `PlugIns` folder is touched, so a reused number is left alone.
    static func childLimitAction(wantMB: Int, current: JetsamLimits?, executablePath: String?,
                                 plugInsPath: String) -> ChildLimitAction {
        guard let executablePath, isInside(executablePath, folder: plugInsPath) else {
            return .forget
        }
        guard let current else {
            return .set
        }
        return current.active == wantMB && current.inactive == wantMB ? .keep : .set
    }

    /// Whether `path` lies inside `folder` (both real paths, as the kernel reports them).
    /// A leading "/private" is ignored on both, since the kernel and Foundation differ there.
    static func isInside(_ path: String, folder: String) -> Bool {
        let inner = withoutPrivatePrefix(path)
        var outer = withoutPrivatePrefix(folder)
        guard outer.hasPrefix("/"), outer.count > 1 else {
            return false
        }
        if !outer.hasSuffix("/") {
            outer += "/"
        }
        guard inner.hasPrefix(outer) else {
            return false
        }
        let rest = inner.dropFirst(outer.count)
        return !rest.isEmpty && !rest.split(separator: "/", omittingEmptySubsequences: false).contains {
            $0 == ".." || $0 == "." || $0.isEmpty
        }
    }

    static func withoutPrivatePrefix(_ path: String) -> String {
        for top in ["/private/var/", "/private/preboot/", "/private/tmp/"] where path.hasPrefix(top) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    // MARK: - A2: pictures in the history

    /// The back and forward entries nearest the current page that keep their picture for
    /// the swipe-back preview. Older ones lose it when the history is saved.
    static let historyPicturesKept = 5

    /// Whether an entry `distance` steps from the current page keeps its picture.
    static func keepsHistoryPicture(distance: Int) -> Bool {
        return abs(distance) <= historyPicturesKept
    }

    /// History pictures are drawn at this part of the display's scale.
    static let historyPictureScale: CGFloat = 0.5

    // MARK: - A4: a window that is visible but not in front

    /// After this long visible but not in front, the engine is asked to free memory once.
    static let minimizeAfterInactive: TimeInterval = 300

    // MARK: - A3: user.js in every profile

    /// The profiles listed in `profiles.ini`: relative paths only, nothing that leaves the
    /// folder (no "..", no absolute path).
    static func profilePaths(profilesIni: String) -> [String] {
        var paths: [String] = []
        var inProfile = false
        var path: String?
        var relative = false

        func flush() {
            if inProfile, relative, let path, isSafeRelativePath(path), !paths.contains(path) {
                paths.append(path)
            }
            path = nil
            relative = false
        }

        for rawLine in profilesIni.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                flush()
                inProfile = line.hasPrefix("[Profile")
                continue
            }
            guard inProfile, let equals = line.firstIndex(of: "=") else {
                continue
            }
            let key = line[..<equals]
            let value = String(line[line.index(after: equals)...])
            if key == "Path" {
                path = value
            } else if key == "IsRelative" {
                relative = value == "1"
            }
        }
        flush()
        return paths
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else {
            return false
        }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    /// The names written last time, kept next to user.js, so that a pref dropped from the
    /// list is also taken out of prefs.js (Gecko saves user.js values there).
    static let managedNamesFileName = "sitemode-prefs.txt"

    /// prefs.js without the lines of `names`.
    static func prefsJS(_ text: String, removing names: Set<String>) -> String {
        guard !names.isEmpty else {
            return text
        }
        let kept = text.components(separatedBy: "\n").filter { line in
            !names.contains { line.hasPrefix("user_pref(\"\($0)\",") }
        }
        return kept.joined(separator: "\n")
    }

    /// Writes user.js into every profile listed in `profilesDirectory`'s profiles.ini.
    /// Returns the number of profiles written. A profile folder that is a link, or is not a
    /// folder, is left alone. Nothing happens before the app's first launch (no profile yet).
    @discardableResult
    static func writeUserPrefs(profilesDirectory: URL, fileManager: FileManager = .default) -> Int {
        let ini = profilesDirectory.appendingPathComponent("profiles.ini")
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else {
            return 0
        }
        let names = prefs.map(\.name)
        let content = userPrefsFile
        var written = 0
        for path in profilePaths(profilesIni: text) {
            let profile = profilesDirectory.appendingPathComponent(path, isDirectory: true)
            guard let attributes = try? fileManager.attributesOfItem(atPath: profile.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory else {
                continue
            }
            let userJS = profile.appendingPathComponent("user.js")
            if (try? String(contentsOf: userJS, encoding: .utf8)) != content {
                guard (try? content.write(to: userJS, atomically: true, encoding: .utf8)) != nil else {
                    continue
                }
            }

            let managed = profile.appendingPathComponent(managedNamesFileName)
            let previous = Set(((try? String(contentsOf: managed, encoding: .utf8)) ?? "")
                .components(separatedBy: "\n").filter { !$0.isEmpty })
            let dropped = previous.subtracting(names)
            let prefsFile = profile.appendingPathComponent("prefs.js")
            if !dropped.isEmpty, let prefsText = try? String(contentsOf: prefsFile, encoding: .utf8) {
                let cleaned = prefsJS(prefsText, removing: dropped)
                if cleaned != prefsText {
                    try? cleaned.write(to: prefsFile, atomically: true, encoding: .utf8)
                }
            }
            let list = names.joined(separator: "\n") + "\n"
            if (try? String(contentsOf: managed, encoding: .utf8)) != list {
                try? list.write(to: managed, atomically: true, encoding: .utf8)
            }
            written += 1
        }
        return written
    }

    /// The folder with profiles.ini: `Library/Application Support/.mozilla/firefox` in the
    /// app's data container (iPadOS 14 and later), or MOZ_APP_DATA where main.swift set it.
    static func profilesDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  fileManager: FileManager = .default) -> URL? {
        if let appData = environment["MOZ_APP_DATA"], !appData.isEmpty {
            return URL(fileURLWithPath: appData, isDirectory: true)
        }
        return fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(".mozilla", isDirectory: true)
            .appendingPathComponent("firefox", isDirectory: true)
    }
}
