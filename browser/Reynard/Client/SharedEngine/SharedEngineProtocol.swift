//
//  SharedEngineProtocol.swift
//  Reynard
//
//  Shared engine wire protocol, context mapping, key translation and session lifecycle model
//  for site apps. Added in the MacStatusBarAndDock-WebApps fork.
//  Foundation only so tools/sitemode/test-shared-engine.sh compiles and tests it on a Mac.
//

import CoreGraphics
import Darwin
import Foundation
import SQLite3

nonisolated enum SharedEngineConfig {
    /// Info.plist key enabling headless shared-engine host mode.
    static let infoPlistKey = "WebEngineHost"

    /// Optional Info.plist overrides used by isolated test copies.
    static let socketPathInfoKey = "WebEngineHostSocketPath"
    static let snapshotDirectoryInfoKey = "WebEngineHostSnapshotDirectory"

    /// Default bundle identifier of the headless shared engine host.
    static let defaultHostBundleId = "local.webapp.engine"
    static let defaultHostHelperSuffix = ".Helper"

    /// Default Unix domain stream socket path (74 bytes, under Darwin sun_path 104-byte limit).
    static let defaultSocketPath = "/var/jb/var/mobile/Library/Caches/com.besiktasliseba.webapps/engine.sock"
    static let defaultSnapshotDirectory = "/var/jb/var/mobile/Library/Caches/com.besiktasliseba.webapps/snapshots"

    /// Maximum JSON payload frame size (1 MiB).
    static let maxFrameBytes: UInt32 = 1_048_576

    /// Seconds a disconnected session stays warm after its window closes before closing.
    static let closeGraceSeconds: TimeInterval = 60.0

    /// Content process pool cap in shared-engine mode: keeps third-party iframe processes
    /// bounded while letting concurrent site apps run in separate content processes.
    static let sharedContentProcessLimit = 4

    static func isEnabled(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> Bool {
        if let flag = infoDictionary?[infoPlistKey] as? Bool {
            return flag
        }
        if infoDictionary?[infoPlistKey] is [String: Any] {
            return true
        }
        return false
    }

    static func socketPath(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> String {
        if let dict = infoDictionary?[infoPlistKey] as? [String: Any],
           let custom = dict["SocketPath"] as? String,
           !custom.isEmpty {
            return custom
        }
        if let custom = infoDictionary?[socketPathInfoKey] as? String, !custom.isEmpty {
            return custom
        }
        return defaultSocketPath
    }

    static let defaultPendingClearsDirectory = "/var/jb/var/mobile/Library/Caches/com.besiktasliseba.webapps/pending-clears"

    /// Contexts whose website data must still go (SharedEnginePendingClears).
    static func pendingClearsDirectory(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> String {
        if let dict = infoDictionary?[infoPlistKey] as? [String: Any],
           let custom = dict["PendingClearsDirectory"] as? String,
           !custom.isEmpty {
            return custom
        }
        return defaultPendingClearsDirectory
    }

    static func snapshotDirectory(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> String {
        if let dict = infoDictionary?[infoPlistKey] as? [String: Any],
           let custom = dict["SnapshotDirectory"] as? String,
           !custom.isEmpty {
            return custom
        }
        if let custom = infoDictionary?[snapshotDirectoryInfoKey] as? String, !custom.isEmpty {
            return custom
        }
        return defaultSnapshotDirectory
    }

    /// Prefs written into the shared engine host profile: SiteModeMemory's cuts with the
    /// shared content-process pool size in place of the single-app limit.
    static var hostPrefs: [SiteModeMemory.Pref] {
        return SiteModeMemory.prefs.map { pref in
            if pref.name == "dom.ipc.processCount" {
                return SiteModeMemory.Pref(
                    name: pref.name,
                    value: .int(sharedContentProcessLimit),
                    cut: "Shared engine content process pool"
                )
            }
            return pref
        }
    }

    static var hostRuntimeDefaults: [String: Any] {
        var values = SiteModeMemory.runtimeDefaults
        values["dom.ipc.processCount"] = sharedContentProcessLimit
        return values
    }

    static var hostUserPrefsFile: String {
        return SiteModeMemory.file("user_pref", header: "Shared engine host memory cuts: read at every start, written again before it.",
                                   prefs: hostPrefs, writtenBy: "see SharedEngineProtocol.swift")
    }

    /// Writes the host's user.js through SiteModeMemory.writeUserPrefs: the same prefs.js clean-up
    /// of prefs dropped from the table, with the host's own table.
    @discardableResult
    static func writeHostUserPrefs(profilesDirectory: URL, fileManager: FileManager = .default) -> Int {
        return SiteModeMemory.writeUserPrefs(profilesDirectory: profilesDirectory, prefs: hostPrefs,
                                             content: hostUserPrefsFile, fileManager: fileManager)
    }

    /// Production site apps are `local.webapp.<16 lowercase hex>`. Isolated test copies are
    /// `local.webapps<digits>.<slug>` (excluding `.engine` and `.Helper`).
    static func isAllowedClientAppId(_ appId: String) -> Bool {
        if appId == defaultHostBundleId || appId.hasSuffix(defaultHostHelperSuffix) {
            return false
        }
        let prodPrefix = "local.webapp."
        if appId.hasPrefix(prodPrefix) {
            let suffix = appId.dropFirst(prodPrefix.count)
            guard suffix.count == 16 else {
                return false
            }
            return suffix.utf8.allSatisfy { isLowercaseHex($0) }
        }
        let testPrefix = "local.webapps"
        if appId.hasPrefix(testPrefix) {
            let rest = appId.dropFirst(testPrefix.count)
            guard let dotIndex = rest.firstIndex(of: ".") else {
                return false
            }
            let digits = rest[..<dotIndex]
            let slug = rest[rest.index(after: dotIndex)...]
            guard !digits.isEmpty,
                  digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  !slug.isEmpty,
                  slug.count <= 24,
                  slug != "engine" else {
                return false
            }
            return slug.utf8.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39)
                    || (byte >= 0x61 && byte <= 0x7A)
                    || byte == 0x2D
            }
        }
        return false
    }

    /// Maps an allowed web app bundle ID injectively onto a GeckoView `sessionContextId`
    /// matching `^gvctx(-)?([a-f0-9]+)$`:
    /// - `local.webapp.<16 hex>` -> `gvctx<16 hex>` (no hyphen)
    /// - `local.webapps<digits>.<slug>` -> `gvctx-<hex of digits.slug>` (with hyphen, disjoint)
    static func sessionContextId(forAppId appId: String) -> String? {
        guard isAllowedClientAppId(appId) else {
            return nil
        }
        let prodPrefix = "local.webapp."
        if appId.hasPrefix(prodPrefix) {
            return "gvctx" + appId.dropFirst(prodPrefix.count)
        }
        let testPrefix = "local.webapps"
        let tail = String(appId.dropFirst(testPrefix.count))
        let hex = tail.utf8.map { String(format: "%02x", $0) }.joined()
        return "gvctx-" + hex
    }

    static func isValidSessionContextId(_ value: String) -> Bool {
        guard value.hasPrefix("gvctx") else {
            return false
        }
        var rest = value.dropFirst(5)
        if rest.first == "-" {
            rest = rest.dropFirst()
        }
        guard !rest.isEmpty else {
            return false
        }
        return rest.utf8.allSatisfy { isLowercaseHex($0) }
    }

    /// Resolves the enclosing `.app` bundle directory from a kernel-reported executable path,
    /// rejecting `.appex` plug-ins and paths outside an `.app` bundle.
    static func appBundlePath(forExecutablePath executablePath: String) -> String? {
        guard executablePath.hasPrefix("/"),
              !executablePath.contains("/PlugIns/"),
              !executablePath.contains(".appex/") else {
            return nil
        }
        let url = URL(fileURLWithPath: executablePath)
        let bundleURL = url.deletingLastPathComponent()
        guard bundleURL.pathExtension == "app" else {
            return nil
        }
        return bundleURL.path
    }

    /// Where the root tool installs web apps (WebAppsRule.h kMSBDWebAppsFolder) and its record of
    /// them (WebAppRecord.h kMSBDWebAppRecordFile, root's file).
    static let applicationsFolder = "/var/jb/Applications"
    static let recordFile = "/var/jb/var/lib/macstatusbaranddock/webapps.plist"
    static let recordMaxBytes = 256 * 1024

    /// Test-only: `AllowLabClients` true in the host's `WebEngineHost` dictionary
    /// lets test copies `local.webapps<digits>.<slug>` attach. The tool never writes it.
    static func allowsLabClients(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> Bool {
        return (infoDictionary?[infoPlistKey] as? [String: Any])?["AllowLabClients"] as? Bool ?? false
    }

    static func isProductionClientAppId(_ appId: String) -> Bool {
        return isAllowedClientAppId(appId) && appId.hasPrefix("local.webapp.")
    }

    /// Who may attach to a web app's session. The peer's executable (as the
    /// kernel names it) must be in the bundle at the id's own place, `<applications>/<id>.app`
    /// (a lab copy: any bundle directly in that folder), which is:
    /// - a real folder, not a link, whose real path is the folder's real path + `/<id>.app`;
    /// - owned by `owner` (root on the iPad) and not writable by group or others, as are its
    ///   Info.plist and the executable, so no other user can change what runs there;
    /// - named in its Info.plist `CFBundleIdentifier`;
    /// - a production id with an entry (id + path) in root's record of web apps.
    static func verifyPeerBundle(
        claimedAppId: String,
        executablePath: String,
        allowLabClients: Bool = false,
        applicationsFolder: String = applicationsFolder,
        recordPath: String = recordFile,
        owner: uid_t = 0,
        fileManager: FileManager = .default
    ) -> Bool {
        let production = isProductionClientAppId(claimedAppId)
        guard isAllowedClientAppId(claimedAppId), production || allowLabClients,
              let bundlePath = appBundlePath(forExecutablePath: executablePath),
              let realFolder = realPath(applicationsFolder),
              let realBundle = realPath(bundlePath),
              let realExecutable = realPath(executablePath) else {
            return false
        }
        let bundleName = (realBundle as NSString).lastPathComponent
        let canonicalBundle = applicationsFolder + "/" + bundleName
        // No link on the way to the bundle except the applications folder's own (/var/jb is one).
        guard bundlePath == realBundle || bundlePath == canonicalBundle else {
            return false
        }
        if production {
            guard realBundle == realFolder + "/" + claimedAppId + ".app" else {
                return false
            }
        } else {
            guard (realBundle as NSString).deletingLastPathComponent == realFolder, bundleName.hasSuffix(".app") else {
                return false
            }
        }
        guard isOwnedFolder(canonicalBundle, owner: owner),
              (realExecutable as NSString).deletingLastPathComponent == realBundle,
              isOwnedFile(realExecutable, owner: owner) else {
            return false
        }
        let infoPlistPath = realBundle + "/Info.plist"
        guard isOwnedFile(infoPlistPath, owner: owner),
              let data = fileManager.contents(atPath: infoPlistPath), data.count <= recordMaxBytes,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == claimedAppId else {
            return false
        }
        guard production else {
            return true
        }
        return recordHas(appId: claimedAppId, path: applicationsFolder + "/" + claimedAppId + ".app",
                         recordPath: recordPath, owner: owner)
    }

    /// Root's record names this id at this path (WebAppRecord.h MSBDWebAppRecordHas): a regular
    /// file, not a link, owned by `owner`, not writable by group or others, version 1.
    static func recordHas(appId: String, path: String, recordPath: String = recordFile, owner: uid_t = 0) -> Bool {
        let fd = open(recordPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return false
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == owner,
              (st.st_mode & (S_IWGRP | S_IWOTH)) == 0, st.st_size > 0, st.st_size <= off_t(recordMaxBytes) else {
            return false
        }
        var data = Data(count: Int(st.st_size))
        let got = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, Int(st.st_size)) }
        guard got == Int(st.st_size),
              let record = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              (record["version"] as? NSNumber)?.intValue == 1,
              let apps = record["apps"] as? [[String: Any]] else {
            return false
        }
        return apps.contains { ($0["id"] as? String) == appId && ($0["path"] as? String) == path }
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else {
            return nil
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A real folder (lstat: not a link) owned by `owner`, not writable by group or others.
    private static func isOwnedFolder(_ path: String, owner: uid_t) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == owner
            && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    /// A regular file (lstat: not a link) owned by `owner`, not writable by group or others.
    private static func isOwnedFile(_ path: String, owner: uid_t) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == owner
            && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    private static func isLowercaseHex(_ byte: UInt8) -> Bool {
        return (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
    }
}

// MARK: - Length-Prefixed JSON Wire Framing

nonisolated enum SharedEngineWireError: Error, Equatable {
    case emptyFrame
    case frameTooLarge(UInt32)
    case invalidJSON
}

nonisolated struct SharedEngineFrameCodec {
    static func encode(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let payload = try? JSONSerialization.data(withJSONObject: object, options: []) else {
            throw SharedEngineWireError.invalidJSON
        }
        guard !payload.isEmpty else {
            throw SharedEngineWireError.emptyFrame
        }
        guard payload.count <= Int(SharedEngineConfig.maxFrameBytes) else {
            throw SharedEngineWireError.frameTooLarge(UInt32(clamping: payload.count))
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var framed = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }
}

nonisolated final class SharedEngineFrameDecoder {
    private var buffer = Data()

    var bufferedByteCount: Int {
        return buffer.count
    }

    func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    func append(_ chunk: Data) throws -> [[String: Any]] {
        if !chunk.isEmpty {
            buffer.append(chunk)
        }
        var frames: [[String: Any]] = []
        while buffer.count >= 4 {
            let b0 = UInt32(buffer[buffer.startIndex])
            let b1 = UInt32(buffer[buffer.startIndex + 1])
            let b2 = UInt32(buffer[buffer.startIndex + 2])
            let b3 = UInt32(buffer[buffer.startIndex + 3])
            let length = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            if length == 0 {
                buffer.removeAll()
                throw SharedEngineWireError.emptyFrame
            }
            if length > SharedEngineConfig.maxFrameBytes {
                buffer.removeAll()
                throw SharedEngineWireError.frameTooLarge(length)
            }
            let totalNeeded = 4 + Int(length)
            guard buffer.count >= totalNeeded else {
                break
            }
            let start = buffer.startIndex + 4
            let end = start + Int(length)
            let payload = buffer.subdata(in: start..<end)
            buffer.removeSubrange(buffer.startIndex..<end)
            guard let json = try? JSONSerialization.jsonObject(with: payload, options: []),
                  let dict = json as? [String: Any] else {
                throw SharedEngineWireError.invalidJSON
            }
            frames.append(dict)
        }
        return frames
    }
}

// MARK: - USB HID Usage to Windows Virtual KeyCode & WebEvent Flags

nonisolated enum SharedEngineKeyMap {
    /// UIKeyModifierFlags raw values from UIKit.
    static let uiAlphaShift = 1 << 16
    static let uiShift      = 1 << 17
    static let uiControl    = 1 << 18
    static let uiAlternate  = 1 << 19
    static let uiCommand    = 1 << 20
    static let uiNumericPad = 1 << 21

    /// WebEventFlags raw values from GeckoKeyboardSupport.h (WebCore WebEvent).
    static let webCommand   = 1 << 16
    static let webShift     = 1 << 17
    static let webCapsLock  = 1 << 18
    static let webOption    = 1 << 19
    static let webControl   = 1 << 20

    static func webEventFlags(fromUIModifierFlags uiFlags: Int) -> UInt32 {
        var out = 0
        if (uiFlags & uiCommand) != 0    { out |= webCommand }
        if (uiFlags & uiShift) != 0      { out |= webShift }
        if (uiFlags & uiAlphaShift) != 0 { out |= webCapsLock }
        if (uiFlags & uiAlternate) != 0  { out |= webOption }
        if (uiFlags & uiControl) != 0    { out |= webControl }
        return UInt32(out)
    }

    /// Translates USB HID Keyboard/Keypad Page (0x07) usage codes into Windows Virtual Key
    /// codes (`VK_*`) consumed by WebCore's `WebEvent` and Gecko's `GeckoKeyboardSupport`.
    static func windowsVirtualKeyCode(hidUsagePage: Int, hidUsage: Int) -> UInt16 {
        guard hidUsagePage == 0x07 || hidUsagePage == 0 else {
            return 0
        }
        switch hidUsage {
        case 0x04...0x1D: // A-Z -> 'A' (0x41) ... 'Z' (0x5A)
            return UInt16(0x41 + (hidUsage - 0x04))
        case 0x1E...0x26: // 1-9 -> '1' (0x31) ... '9' (0x39)
            return UInt16(0x31 + (hidUsage - 0x1E))
        case 0x27: // 0 -> '0' (0x30)
            return 0x30
        case 0x28, 0x58: // Return / Keypad Enter -> VK_RETURN
            return 0x0D
        case 0x29: // Escape -> VK_ESCAPE
            return 0x1B
        case 0x2A: // Delete (Backspace) -> VK_BACK
            return 0x08
        case 0x2B: // Tab -> VK_TAB
            return 0x09
        case 0x2C: // Space -> VK_SPACE
            return 0x20
        case 0x2D: // '-' -> VK_OEM_MINUS
            return 0xBD
        case 0x2E: // '=' -> VK_OEM_PLUS
            return 0xBB
        case 0x2F: // '[' -> VK_OEM_4
            return 0xDB
        case 0x30: // ']' -> VK_OEM_6
            return 0xDD
        case 0x31: // '\' -> VK_OEM_5
            return 0xDC
        case 0x33: // ';' -> VK_OEM_1
            return 0xBA
        case 0x34: // '\'' -> VK_OEM_7
            return 0xDE
        case 0x35: // '`' -> VK_OEM_3
            return 0xC0
        case 0x36: // ',' -> VK_OEM_COMMA
            return 0xBC
        case 0x37: // '.' -> VK_OEM_PERIOD
            return 0xBE
        case 0x38: // '/' -> VK_OEM_2
            return 0xBF
        case 0x39: // Caps Lock -> VK_CAPITAL
            return 0x14
        case 0x3A...0x45: // F1..F12 -> VK_F1 (0x70) .. VK_F12 (0x7B)
            return UInt16(0x70 + (hidUsage - 0x3A))
        case 0x49: // Insert -> VK_INSERT
            return 0x2D
        case 0x4A: // Home -> VK_HOME
            return 0x24
        case 0x4B: // Page Up -> VK_PRIOR
            return 0x21
        case 0x4C: // Delete Forward -> VK_DELETE
            return 0x2E
        case 0x4D: // End -> VK_END
            return 0x23
        case 0x4E: // Page Down -> VK_NEXT
            return 0x22
        case 0x4F: // Right Arrow -> VK_RIGHT
            return 0x27
        case 0x50: // Left Arrow -> VK_LEFT
            return 0x25
        case 0x51: // Down Arrow -> VK_DOWN
            return 0x28
        case 0x52: // Up Arrow -> VK_UP
            return 0x26
        case 0xE0, 0xE4: // Left/Right Control -> VK_CONTROL
            return 0x11
        case 0xE1, 0xE5: // Left/Right Shift -> VK_SHIFT
            return 0x10
        case 0xE2, 0xE6: // Left/Right Option -> VK_MENU
            return 0x12
        case 0xE3: // Left Command -> VK_LWIN
            return 0x5B
        case 0xE7: // Right Command -> VK_RWIN
            return 0x5C
        default:
            return 0
        }
    }
}

// MARK: - Session Snapshot Store

nonisolated struct SharedEngineSnapshot: Equatable {
    let appId: String
    let sessionContextId: String
    let url: String
    let title: String
    let serializedGeckoState: String?
    let updatedAt: TimeInterval

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "appId": appId,
            "sessionContextId": sessionContextId,
            "url": url,
            "title": title,
            "updatedAt": updatedAt,
        ]
        if let serializedGeckoState {
            dict["serializedGeckoState"] = serializedGeckoState
        }
        return dict
    }

    init(
        appId: String,
        sessionContextId: String,
        url: String,
        title: String,
        serializedGeckoState: String?,
        updatedAt: TimeInterval
    ) {
        self.appId = appId
        self.sessionContextId = sessionContextId
        self.url = url
        self.title = title
        self.serializedGeckoState = serializedGeckoState
        self.updatedAt = updatedAt
    }

    init?(dictionary: [String: Any]) {
        guard let appId = dictionary["appId"] as? String,
              SharedEngineConfig.isAllowedClientAppId(appId),
              let sessionContextId = dictionary["sessionContextId"] as? String,
              SharedEngineConfig.isValidSessionContextId(sessionContextId),
              let url = dictionary["url"] as? String,
              !url.isEmpty else {
            return nil
        }
        self.appId = appId
        self.sessionContextId = sessionContextId
        self.url = url
        self.title = dictionary["title"] as? String ?? ""
        self.serializedGeckoState = dictionary["serializedGeckoState"] as? String
        self.updatedAt = (dictionary["updatedAt"] as? NSNumber)?.doubleValue ?? 0
    }
}

nonisolated final class SharedEngineSnapshotStore {
    let directoryURL: URL
    private let fileManager: FileManager

    init(directoryPath: String, fileManager: FileManager = .default) {
        self.directoryURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        self.fileManager = fileManager
    }

    private func fileURL(forAppId appId: String) -> URL? {
        guard SharedEngineConfig.isAllowedClientAppId(appId) else {
            return nil
        }
        return directoryURL.appendingPathComponent("\(appId).json", isDirectory: false)
    }

    @discardableResult
    func save(_ snapshot: SharedEngineSnapshot) -> Bool {
        guard let targetURL = fileURL(forAppId: snapshot.appId) else {
            return false
        }
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try? fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard let attrs = try? fileManager.attributesOfItem(atPath: directoryURL.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              let data = try? JSONSerialization.data(withJSONObject: snapshot.toDictionary(), options: []) else {
            return false
        }
        return (try? data.write(to: targetURL, options: .atomic)) != nil
    }

    func load(appId: String) -> SharedEngineSnapshot? {
        guard let targetURL = fileURL(forAppId: appId),
              let attrs = try? fileManager.attributesOfItem(atPath: targetURL.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: targetURL),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        return SharedEngineSnapshot(dictionary: json)
    }

    func remove(appId: String) {
        guard let targetURL = fileURL(forAppId: appId) else {
            return
        }
        try? fileManager.removeItem(at: targetURL)
    }
}

// MARK: - Pending Website Data Clears

/// One web app context whose website data must go: Delete Web App, Clear Website Data, or the
/// root tool's `remove` verb while the host is not running. Written BEFORE the clear is
/// dispatched, so a host that ends mid-clear dispatches it again at its next start.
nonisolated struct SharedEnginePendingClear: Equatable {
    let contextId: String
    let appId: String?
    let queuedAt: TimeInterval
    /// Clear Website Data with the app kept open: the app's data made after the clear is its own.
    var keepsSession: Bool
    /// The host runs that dispatched it (at most `SharedEngineClearPolicy.maxRuns` kept).
    var runs: [String]

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = ["contextId": contextId, "queuedAt": queuedAt, "keepsSession": keepsSession, "runs": runs]
        if let appId {
            dict["appId"] = appId
        }
        return dict
    }

    init(contextId: String, appId: String?, queuedAt: TimeInterval, keepsSession: Bool, runs: [String] = []) {
        self.contextId = contextId
        self.appId = appId
        self.queuedAt = queuedAt
        self.keepsSession = keepsSession
        self.runs = runs
    }

    init?(dictionary: [String: Any]) {
        guard let contextId = dictionary["contextId"] as? String,
              SharedEngineConfig.isValidSessionContextId(contextId) else {
            return nil
        }
        let appId = dictionary["appId"] as? String
        if let appId, SharedEngineConfig.sessionContextId(forAppId: appId) != contextId {
            return nil
        }
        self.contextId = contextId
        self.appId = appId
        self.queuedAt = (dictionary["queuedAt"] as? NSNumber)?.doubleValue ?? 0
        self.keepsSession = dictionary["keepsSession"] as? Bool ?? false
        self.runs = ((dictionary["runs"] as? [String]) ?? []).filter { !$0.isEmpty && $0.count <= 64 }
    }
}

/// `<pending-clears folder>/<gvctx...>.json`, one file per context, so the host and the root tool
/// never write the same file. The root tool writes its files as mobile, mode 0600.
nonisolated final class SharedEnginePendingClears {
    static let maxEntries = 256
    static let maxFileBytes = 4096
    let directoryURL: URL
    private let fileManager: FileManager

    init(directoryPath: String, fileManager: FileManager = .default) {
        self.directoryURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        self.fileManager = fileManager
    }

    func fileURL(contextId: String) -> URL? {
        guard SharedEngineConfig.isValidSessionContextId(contextId) else {
            return nil
        }
        return directoryURL.appendingPathComponent("\(contextId).json", isDirectory: false)
    }

    /// Records a clear (merged with one already there: it keeps the session only if both do).
    @discardableResult
    func add(contextId: String, appId: String?, keepsSession: Bool, now: TimeInterval) -> SharedEnginePendingClear? {
        guard fileURL(contextId: contextId) != nil else {
            return nil
        }
        if let appId, SharedEngineConfig.sessionContextId(forAppId: appId) != contextId {
            return nil
        }
        var entry = SharedEnginePendingClear(contextId: contextId, appId: appId, queuedAt: now, keepsSession: keepsSession)
        if let existing = load(contextId: contextId) {
            entry = SharedEnginePendingClear(contextId: contextId, appId: appId ?? existing.appId, queuedAt: existing.queuedAt,
                                             keepsSession: existing.keepsSession && keepsSession, runs: existing.runs)
        } else if all().count >= Self.maxEntries {
            return nil
        }
        return save(entry) ? entry : nil
    }

    @discardableResult
    func save(_ entry: SharedEnginePendingClear) -> Bool {
        guard let url = fileURL(contextId: entry.contextId) else {
            return false
        }
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
        }
        guard let attrs = try? fileManager.attributesOfItem(atPath: directoryURL.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              let data = try? JSONSerialization.data(withJSONObject: entry.toDictionary(), options: [.sortedKeys]) else {
            return false
        }
        guard (try? data.write(to: url, options: .atomic)) != nil else {
            return false
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    func load(contextId: String) -> SharedEnginePendingClear? {
        guard let url = fileURL(contextId: contextId),
              let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= Self.maxFileBytes,
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let entry = SharedEnginePendingClear(dictionary: json),
              entry.contextId == contextId else {
            return nil
        }
        return entry
    }

    /// Every good entry, oldest first. A file that is not a good entry for its own name is skipped.
    func all() -> [SharedEnginePendingClear] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directoryURL.path) else {
            return []
        }
        var entries: [SharedEnginePendingClear] = []
        for name in names where name.hasSuffix(".json") {
            if let entry = load(contextId: String(name.dropLast(5))) {
                entries.append(entry)
            }
        }
        return entries.sorted { ($0.queuedAt, $0.contextId) < ($1.queuedAt, $1.contextId) }
    }

    func remove(contextId: String) {
        guard let url = fileURL(contextId: contextId) else {
            return
        }
        try? fileManager.removeItem(at: url)
    }
}

/// When a dispatched clear is done, and when the idle host may exit.
nonisolated enum SharedEngineClearPolicy {
    /// Gecko clears cookies, site data and QuotaManager storage asynchronously and its handler
    /// never answers (GeckoViewStorageController.clearSessionContextData). The host keeps
    /// running at least this long after it dispatched a clear.
    static let settleSeconds: TimeInterval = 5
    /// A context whose data still shows after this many host runs is dropped with a log line.
    static let maxRuns = 6

    /// Seconds until the idle host may exit (0: now). Never within `settleSeconds` of a clear
    /// it dispatched.
    static func exitDelay(now: TimeInterval, lastClearDispatchedAt: TimeInterval?) -> TimeInterval {
        guard let last = lastClearDispatchedAt else {
            return 0
        }
        return max(0, last + settleSeconds - now)
    }

    nonisolated enum Verdict: Equatable {
        case keep
        case drop(String)
    }

    /// - dispatchedAt: when THIS host run dispatched the entry (nil: not yet in this run).
    /// - residue: rows / folders of the context still in the profile (nil: could not tell).
    /// - openedAfterDispatch: the context's app attached after the dispatch in this run.
    static func verdict(for entry: SharedEnginePendingClear, dispatchedAt: TimeInterval?, now: TimeInterval,
                        residue: Int?, openedAfterDispatch: Bool) -> Verdict {
        guard let dispatchedAt, now - dispatchedAt >= settleSeconds else {
            return .keep
        }
        if openedAfterDispatch {
            return .drop("the app opened again after the clear; its new data is its own")
        }
        if entry.keepsSession {
            return .drop("cleared with the app open; settled")
        }
        if residue == 0 {
            return .drop("none of the context's data is left")
        }
        if entry.runs.count >= maxRuns {
            return .drop("still \(residue.map(String.init) ?? "unknown") items after \(entry.runs.count) host runs; given up")
        }
        return .keep
    }
}

/// What of one context is still in a Gecko profile: cookies and permissions rows whose origin
/// attributes name the context, and QuotaManager origin folders (IndexedDB, Cache API, local
/// storage) with it in their name. Gecko writes the context into the origin suffix as
/// `geckoViewUserContextId=<id>` (OriginAttributes; both spellings are matched).
nonisolated enum SharedEngineResidue {
    static func mentions(_ text: String, contextId: String) -> Bool {
        for key in ["geckoViewUserContextId=", "geckoViewSessionContextId="] {
            var range = text.startIndex..<text.endIndex
            let needle = key + contextId
            while let found = text.range(of: needle, range: range) {
                if found.upperBound == text.endIndex || text[found.upperBound] == "&" {
                    return true
                }
                range = found.upperBound..<text.endIndex
            }
        }
        return false
    }

    /// Items of the context left in one profile folder; nil when a store could not be read.
    static func count(profile: URL, contextId: String, fileManager: FileManager = .default) -> Int? {
        var total = 0
        for (file, table, column) in [("cookies.sqlite", "moz_cookies", "originAttributes"),
                                      ("permissions.sqlite", "moz_perms", "origin")] {
            let path = profile.appendingPathComponent(file).path
            guard fileManager.fileExists(atPath: path) else {
                continue
            }
            guard let values = SharedEngineSQLite.column(path: path, table: table, column: column) else {
                return nil
            }
            total += values.filter { mentions($0, contextId: contextId) }.count
        }
        for repository in ["default", "temporary"] {
            let folder = profile.appendingPathComponent("storage", isDirectory: true)
                .appendingPathComponent(repository, isDirectory: true)
            let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
            total += names.filter { mentions($0, contextId: contextId) }.count
        }
        return total
    }

    /// Over every profile in profiles.ini; nil when any store could not be read.
    static func count(profilesDirectory: URL, contextId: String, fileManager: FileManager = .default) -> Int? {
        guard let text = try? String(contentsOf: profilesDirectory.appendingPathComponent("profiles.ini"), encoding: .utf8) else {
            return 0
        }
        var total = 0
        for path in SiteModeMemory.profilePaths(profilesIni: text) {
            guard let n = count(profile: profilesDirectory.appendingPathComponent(path, isDirectory: true),
                                contextId: contextId, fileManager: fileManager) else {
                return nil
            }
            total += n
        }
        return total
    }
}

/// One text column of one table, read-only (the profile's own sqlite files, while Gecko may
/// have them open). nil when the file or table cannot be read.
nonisolated enum SharedEngineSQLite {
    static func column(path: String, table: String, column: String) -> [String]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(column) FROM \(table)", -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE {
                return values
            }
            guard rc == SQLITE_ROW else {
                return nil
            }
            if let text = sqlite3_column_text(statement, 0) {
                values.append(String(cString: text))
            } else {
                values.append("")
            }
        }
    }
}

// MARK: - Session Lifecycle State Machine

nonisolated struct SharedEngineSessionDescriptor: Equatable {
    let appId: String
    let sessionContextId: String
    var appName: String
    var startURL: String
    var scope: [String]
    var blockTrackers: String?
    var connectedConnectionId: UInt64?
    var peerPid: Int32
    var isForeground: Bool
    var isFocused: Bool
    var disconnectGraceDeadline: TimeInterval?
    var currentURL: String
    var currentTitle: String
}

nonisolated final class SharedEngineLifecycleRegistry {
    let closeGraceSeconds: TimeInterval
    private(set) var sessionsByAppId: [String: SharedEngineSessionDescriptor] = [:]
    private(set) var hasAcceptedAnySession = false

    init(closeGraceSeconds: TimeInterval = SharedEngineConfig.closeGraceSeconds) {
        self.closeGraceSeconds = closeGraceSeconds
    }

    var isHostForegroundWanted: Bool {
        return sessionsByAppId.values.contains { $0.connectedConnectionId != nil && $0.isForeground }
    }

    var shouldExitWhenIdle: Bool {
        return hasAcceptedAnySession && sessionsByAppId.isEmpty
    }

    nonisolated struct AttachOutcome: Equatable {
        let descriptor: SharedEngineSessionDescriptor
        let createdNewSession: Bool
        let cancelledGraceTimer: Bool
        let evictedPreviousConnectionId: UInt64?
    }

    func attach(
        appId: String,
        appName: String,
        startURL: String,
        scope: [String],
        blockTrackers: String?,
        connectionId: UInt64,
        peerPid: Int32,
        isForeground: Bool
    ) -> AttachOutcome? {
        guard let contextId = SharedEngineConfig.sessionContextId(forAppId: appId) else {
            return nil
        }
        hasAcceptedAnySession = true

        if var existing = sessionsByAppId[appId] {
            let previousConnection = existing.connectedConnectionId
            let hadGrace = existing.disconnectGraceDeadline != nil
            existing.appName = appName
            existing.startURL = startURL
            existing.scope = scope
            existing.blockTrackers = blockTrackers
            existing.connectedConnectionId = connectionId
            existing.peerPid = peerPid
            existing.isForeground = isForeground
            existing.isFocused = isForeground
            existing.disconnectGraceDeadline = nil
            sessionsByAppId[appId] = existing
            return AttachOutcome(
                descriptor: existing,
                createdNewSession: false,
                cancelledGraceTimer: hadGrace,
                evictedPreviousConnectionId: (previousConnection != connectionId) ? previousConnection : nil
            )
        }

        let created = SharedEngineSessionDescriptor(
            appId: appId,
            sessionContextId: contextId,
            appName: appName,
            startURL: startURL,
            scope: scope,
            blockTrackers: blockTrackers,
            connectedConnectionId: connectionId,
            peerPid: peerPid,
            isForeground: isForeground,
            isFocused: isForeground,
            disconnectGraceDeadline: nil,
            currentURL: startURL,
            currentTitle: appName
        )
        sessionsByAppId[appId] = created
        return AttachOutcome(
            descriptor: created,
            createdNewSession: true,
            cancelledGraceTimer: false,
            evictedPreviousConnectionId: nil
        )
    }

    func setForeground(appId: String, connectionId: UInt64, isForeground: Bool, isFocused: Bool) -> Bool {
        guard var session = sessionsByAppId[appId],
              session.connectedConnectionId == connectionId else {
            return false
        }
        session.isForeground = isForeground
        session.isFocused = isFocused
        sessionsByAppId[appId] = session
        return true
    }

    func updatePageState(appId: String, url: String?, title: String?) {
        guard var session = sessionsByAppId[appId] else {
            return
        }
        if let url, !url.isEmpty {
            session.currentURL = url
        }
        if let title {
            session.currentTitle = title
        }
        sessionsByAppId[appId] = session
    }

    /// Disconnects a window without destroying the session yet; starts the 60 s close grace.
    @discardableResult
    func noteClientDisconnected(appId: String, connectionId: UInt64, now: TimeInterval) -> Bool {
        guard var session = sessionsByAppId[appId],
              session.connectedConnectionId == connectionId else {
            return false
        }
        session.connectedConnectionId = nil
        session.isForeground = false
        session.isFocused = false
        session.disconnectGraceDeadline = now + closeGraceSeconds
        sessionsByAppId[appId] = session
        return true
    }

    /// Force Quit or explicit session close: removes only this web app's session immediately.
    @discardableResult
    func closeImmediately(appId: String) -> SharedEngineSessionDescriptor? {
        return sessionsByAppId.removeValue(forKey: appId)
    }

    /// Reaps disconnected sessions whose 60 s grace deadline has passed at `now`.
    func expireDisconnectedSessions(at now: TimeInterval) -> [SharedEngineSessionDescriptor] {
        var expired: [SharedEngineSessionDescriptor] = []
        for (appId, session) in sessionsByAppId {
            if session.connectedConnectionId == nil,
               let deadline = session.disconnectGraceDeadline,
               now >= deadline {
                expired.append(session)
                sessionsByAppId.removeValue(forKey: appId)
            }
        }
        return expired.sorted { $0.appId < $1.appId }
    }
}
