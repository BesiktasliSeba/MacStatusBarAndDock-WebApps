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
        var lines = [
            "// Shared engine host memory cuts: read at every start, written again before it.",
            "// Written by MacStatusBar&Dock web apps; see SharedEngineProtocol.swift.",
        ]
        var lastCut = ""
        for pref in hostPrefs {
            if pref.cut != lastCut {
                lines.append("// \(pref.cut)")
                lastCut = pref.cut
            }
            lines.append("user_pref(\"\(pref.name)\", \(pref.value.literal));")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @discardableResult
    static func writeHostUserPrefs(profilesDirectory: URL, fileManager: FileManager = .default) -> Int {
        let ini = profilesDirectory.appendingPathComponent("profiles.ini")
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else {
            return 0
        }
        let content = hostUserPrefsFile
        var written = 0
        for path in SiteModeMemory.profilePaths(profilesIni: text) {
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
            written += 1
        }
        return written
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

    /// Verifies that a peer process executable belongs to a real `.app` bundle whose
    /// `Info.plist` `CFBundleIdentifier` matches `claimedAppId`.
    static func verifyPeerBundle(
        claimedAppId: String,
        executablePath: String,
        fileManager: FileManager = .default
    ) -> Bool {
        guard isAllowedClientAppId(claimedAppId),
              let bundlePath = appBundlePath(forExecutablePath: executablePath) else {
            return false
        }
        guard let attrs = try? fileManager.attributesOfItem(atPath: bundlePath),
              attrs[.type] as? FileAttributeType == .typeDirectory else {
            return false
        }
        let infoPlistPath = (bundlePath as NSString).appendingPathComponent("Info.plist")
        guard let plistAttrs = try? fileManager.attributesOfItem(atPath: infoPlistPath),
              plistAttrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: URL(fileURLWithPath: infoPlistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let bundleId = plist["CFBundleIdentifier"] as? String else {
            return false
        }
        return bundleId == claimedAppId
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
