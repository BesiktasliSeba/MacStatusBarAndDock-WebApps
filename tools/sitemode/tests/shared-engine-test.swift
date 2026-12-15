// Mac test of browser/Reynard/Client/SharedEngine/SharedEngineProtocol.swift, compiled together
// with SiteModeMemory.swift by tools/sitemode/test-shared-engine.sh.

import Darwin
import Foundation
import SQLite3

var passed = 0
var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS  " : "FAIL  ") + what)
    if ok {
        passed += 1
    } else {
        failures += 1
    }
}

// 1. Info.plist activation and overrides.
check(!SharedEngineConfig.isEnabled(infoDictionary: nil), "WebEngineHost is off when Info.plist is nil")
check(!SharedEngineConfig.isEnabled(infoDictionary: [:]), "WebEngineHost is off without the key")
check(!SharedEngineConfig.isEnabled(infoDictionary: ["WebEngineHost": false]), "WebEngineHost false stays off")
check(SharedEngineConfig.isEnabled(infoDictionary: ["WebEngineHost": true]), "WebEngineHost boolean true enables host mode")
check(SharedEngineConfig.isEnabled(infoDictionary: ["WebEngineHost": ["SocketPath": "/tmp/custom.sock"]]),
      "WebEngineHost dictionary enables host mode")
check(SharedEngineConfig.socketPath(infoDictionary: ["WebEngineHostSocketPath": "/tmp/override.sock"]) == "/tmp/override.sock",
      "WebEngineHostSocketPath overrides the default socket path")
check(SharedEngineConfig.defaultSocketPath.utf8.count < 104,
      "default AF_UNIX socket path fits Darwin sockaddr_un.sun_path (< 104 bytes)")

// 2. Host memory prefs keep SiteModeMemory cuts while allowing separate content processes per open site app.
check(SharedEngineConfig.hostRuntimeDefaults["dom.ipc.processCount"] as? Int == SharedEngineConfig.sharedContentProcessLimit,
      "shared host overrides dom.ipc.processCount to \(SharedEngineConfig.sharedContentProcessLimit)")
check(SharedEngineConfig.hostRuntimeDefaults["dom.ipc.processPrelaunch.enabled"] as? Bool == false
      && SharedEngineConfig.hostRuntimeDefaults["network.process.enabled"] as? Bool == false
      && SharedEngineConfig.hostRuntimeDefaults["fission.webContentIsolationStrategy"] as? Int == 2
      && SharedEngineConfig.hostRuntimeDefaults.count == SiteModeMemory.prefs.count,
      "shared host preserves every other SiteModeMemory cut")

// 3. Client bundle ID validation and injective GeckoView sessionContextId (`^gvctx(-)?([a-f0-9]+)$`).
let geckoRegex = try! NSRegularExpression(pattern: "^gvctx(-)?([a-f0-9]+)$")
func matchesGeckoViewContextRegex(_ s: String) -> Bool {
    let range = NSRange(location: 0, length: s.utf16.count)
    return geckoRegex.firstMatch(in: s, options: [], range: range) != nil
}

let validProdA = "local.webapp.0123456789abcdef"
let validProdB = "local.webapp.fedcba9876543210"
let validTestA = "local.webapps1.wiki"
let validTestB = "local.webapps1.osm"

for id in [validProdA, validProdB, validTestA, validTestB] {
    check(SharedEngineConfig.isAllowedClientAppId(id), "accepts client app ID \(id)")
    let ctx = SharedEngineConfig.sessionContextId(forAppId: id) ?? ""
    check(SharedEngineConfig.isValidSessionContextId(ctx) && matchesGeckoViewContextRegex(ctx),
          "context ID \(ctx) for \(id) satisfies GeckoViewNavigation's ^gvctx(-)?([a-f0-9]+)$ regex")
}

check(SharedEngineConfig.sessionContextId(forAppId: validProdA) == "gvctx0123456789abcdef",
      "production app ID maps directly to gvctx<16 hex>")
let distinctContexts: Set<String> = [
    SharedEngineConfig.sessionContextId(forAppId: validProdA)!,
    SharedEngineConfig.sessionContextId(forAppId: validProdB)!,
    SharedEngineConfig.sessionContextId(forAppId: validTestA)!,
    SharedEngineConfig.sessionContextId(forAppId: validTestB)!,
]
check(distinctContexts.count == 4, "distinct app IDs map injectively to distinct GeckoView contexts")

let rejectedIds = [
    "",
    "local.webapp.engine",
    "local.webapp.0123456789abcdef.Helper",
    "local.webapp.0123456789abcde",
    "local.webapp.0123456789abcdef0",
    "local.webapp.0123456789ABCDEF",
    "local.webapp.0123456789abcdeg",
    "local.webapps1.engine",
    "local.webapps1.wiki.Helper",
    "local.webapps.wiki",
    "com.besiktasliseba.macstatusbaranddock",
    "com.apple.mobilesafari",
]
for bad in rejectedIds {
    check(!SharedEngineConfig.isAllowedClientAppId(bad) && SharedEngineConfig.sessionContextId(forAppId: bad) == nil,
          "rejects disallowed client app ID '\(bad)'")
}

// 4. Who may attach to a web app's session: the bundle at the id's own place in the
//    applications folder, owned by the expected user and not writable by group or others, its
//    Info.plist naming the id, and the id with that path in the record. Here the expected user is the
//    test's own (root on the iPad).
let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    .appendingPathComponent("reynard-shared-engine-test-\(getpid())-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempRoot) }

let me = getuid()
let appsFolder = tempRoot.appendingPathComponent("Applications", isDirectory: true)
try! FileManager.default.createDirectory(at: appsFolder, withIntermediateDirectories: true)
chmod(appsFolder.path, 0o755)
let recordPath = tempRoot.appendingPathComponent("webapps.plist").path

@discardableResult
func makeBundle(_ dir: URL, id: String) -> String {
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    chmod(dir.path, 0o755)
    let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleExecutable": "WebAppThinHost"]
    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try! data.write(to: dir.appendingPathComponent("Info.plist"))
    chmod(dir.appendingPathComponent("Info.plist").path, 0o644)
    let exe = dir.appendingPathComponent("WebAppThinHost").path
    FileManager.default.createFile(atPath: exe, contents: Data([0xCF, 0xFA, 0xED, 0xFE]))
    chmod(exe, 0o755)
    return exe
}
func writeRecord(_ apps: [[String: Any]], mode: mode_t = 0o644) {
    let record: [String: Any] = ["version": 1, "apps": apps, "retired": []]
    let data = try! PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
    try? FileManager.default.removeItem(atPath: recordPath)
    try! data.write(to: URL(fileURLWithPath: recordPath))
    chmod(recordPath, mode)
}
func verify(_ id: String, _ exe: String, lab: Bool = false, owner: uid_t = me) -> Bool {
    return SharedEngineConfig.verifyPeerBundle(claimedAppId: id, executablePath: exe, allowLabClients: lab,
                                               applicationsFolder: appsFolder.path, recordPath: recordPath, owner: owner)
}

let ownApp = appsFolder.appendingPathComponent("\(validProdA).app", isDirectory: true)
let ownExe = makeBundle(ownApp, id: validProdA)
let entryA: [String: Any] = ["id": validProdA, "path": appsFolder.path + "/\(validProdA).app"]
writeRecord([entryA])
check(verify(validProdA, ownExe), "peer verify: accepts the web app at its own place, owned, in the record")

// An app anywhere else with a copied Info.plist that claims the id must be rejected.
let elsewhere = tempRoot.appendingPathComponent("Containers/Evil.app", isDirectory: true)
let evilExe = makeBundle(elsewhere, id: validProdA)
check(!verify(validProdA, evilExe), "peer verify: rejects a bundle elsewhere whose copied Info.plist claims the id")
check(!SharedEngineConfig.verifyPeerBundle(claimedAppId: validProdA, executablePath: evilExe),
      "peer verify: rejects it with the iPad's defaults too (/var/jb/Applications, root's record, root)")
let wrongName = appsFolder.appendingPathComponent("Other.app", isDirectory: true)
let wrongNameExe = makeBundle(wrongName, id: validProdA)
check(!verify(validProdA, wrongNameExe), "peer verify: rejects a bundle in the folder that is not the id's own place")
check(!verify(validProdB, ownExe), "peer verify: rejects a peer claiming another web app's id")
check(!verify(validProdA, ownExe, owner: me == 0 ? 501 : 0), "peer verify: rejects a bundle not owned by the expected user (root on the iPad)")

chmod(ownApp.path, 0o775)
check(!verify(validProdA, ownExe), "peer verify: rejects a group-writable bundle folder")
chmod(ownApp.path, 0o755)
chmod(ownApp.appendingPathComponent("Info.plist").path, 0o666)
check(!verify(validProdA, ownExe), "peer verify: rejects an Info.plist others can write")
chmod(ownApp.appendingPathComponent("Info.plist").path, 0o644)
chmod(ownExe, 0o757)
check(!verify(validProdA, ownExe), "peer verify: rejects an executable others can write")
chmod(ownExe, 0o755)
check(verify(validProdA, ownExe), "peer verify: accepted again with the modes restored")

writeRecord([])
check(!verify(validProdA, ownExe), "peer verify: rejects an app the record does not name")
writeRecord([["id": validProdA, "path": "/var/jb/Applications/elsewhere.app"]])
check(!verify(validProdA, ownExe), "peer verify: rejects a record entry with another path")
writeRecord([entryA], mode: 0o664)
check(!verify(validProdA, ownExe), "peer verify: rejects a record others can write")
let realRecord = tempRoot.appendingPathComponent("real-record.plist").path
writeRecord([entryA])
try! FileManager.default.moveItem(atPath: recordPath, toPath: realRecord)
try! FileManager.default.createSymbolicLink(atPath: recordPath, withDestinationPath: realRecord)
check(!verify(validProdA, ownExe), "peer verify: rejects a record that is a link")
try! FileManager.default.removeItem(atPath: recordPath)
writeRecord([entryA])

check(!verify(validProdA, ownApp.appendingPathComponent("PlugIns/Reynard Helper.appex/Reynard Helper").path),
      "rejects .appex helper executable trying to impersonate a site app")
let symlinkAppDir = appsFolder.appendingPathComponent("symlinked.app")
try! FileManager.default.createSymbolicLink(at: symlinkAppDir, withDestinationURL: ownApp)
check(!verify(validProdA, symlinkAppDir.appendingPathComponent("WebAppThinHost").path),
      "rejects peer bundle behind a symlinked .app directory")
let linkedPlace = appsFolder.appendingPathComponent("\(validProdB).app")
makeBundle(tempRoot.appendingPathComponent("B-real.app", isDirectory: true), id: validProdB)
try! FileManager.default.createSymbolicLink(at: linkedPlace, withDestinationURL: tempRoot.appendingPathComponent("B-real.app"))
writeRecord([entryA, ["id": validProdB, "path": appsFolder.path + "/\(validProdB).app"]])
check(!verify(validProdB, linkedPlace.appendingPathComponent("WebAppThinHost").path),
      "peer verify: rejects an id's place that is a link to a bundle elsewhere")

// Test copies only with the host's lab-only key.
let labApp = appsFolder.appendingPathComponent("WA7Wiki.app", isDirectory: true)
let labExe = makeBundle(labApp, id: validTestA)
check(!verify(validTestA, labExe), "peer verify: rejects a test id without the host's lab-only key")
check(verify(validTestA, labExe, lab: true), "peer verify: accepts a test copy in the folder with AllowLabClients")
let labElsewhereExe = makeBundle(tempRoot.appendingPathComponent("Lab/WA7Wiki.app", isDirectory: true), id: validTestA)
check(!verify(validTestA, labElsewhereExe, lab: true), "peer verify: rejects a test copy outside the applications folder")
check(!SharedEngineConfig.allowsLabClients(infoDictionary: ["WebEngineHost": true])
      && !SharedEngineConfig.allowsLabClients(infoDictionary: nil)
      && SharedEngineConfig.allowsLabClients(infoDictionary: ["WebEngineHost": ["AllowLabClients": true]]),
      "peer verify: AllowLabClients only from the host's WebEngineHost dictionary")
check(SharedEngineConfig.isProductionClientAppId(validProdA) && !SharedEngineConfig.isProductionClientAppId(validTestA),
      "peer verify: production ids are local.webapp.<16 hex> only")

// 5. Length-prefixed JSON wire framing (fragmented 1-byte chunks, multi-frame batching, oversized rejection).
let sampleMsg: [String: Any] = [
    "type": "textSetMarked",
    "text": "日本語テスト",
    "selectedLocation": 3,
    "selectedLength": 0,
]
let encodedA = try! SharedEngineFrameCodec.encode(sampleMsg)
let encodedB = try! SharedEngineFrameCodec.encode(["type": "navigate", "action": "reload"])
var combined = Data()
combined.append(encodedA)
combined.append(encodedB)

let decoder = SharedEngineFrameDecoder()
var decodedFrames: [[String: Any]] = []
for byte in combined {
    let out = try! decoder.append(Data([byte]))
    decodedFrames.append(contentsOf: out)
}
check(decodedFrames.count == 2
      && decodedFrames[0]["type"] as? String == "textSetMarked"
      && decodedFrames[0]["text"] as? String == "日本語テスト"
      && decodedFrames[1]["action"] as? String == "reload"
      && decoder.bufferedByteCount == 0,
      "frame decoder reassembles UTF-8 CJK JSON frames across 1-byte reads")

var zeroHeader = Data([0, 0, 0, 0])
var caughtEmpty = false
do {
    _ = try decoder.append(zeroHeader)
} catch SharedEngineWireError.emptyFrame {
    caughtEmpty = true
} catch {}
check(caughtEmpty, "frame decoder rejects 0-length frame")

var hugeHeader = Data([0x00, 0x20, 0x00, 0x00]) // 2 MiB > 1 MiB max
var caughtHuge = false
do {
    _ = try decoder.append(hugeHeader)
} catch SharedEngineWireError.frameTooLarge(let sz) {
    caughtHuge = (sz == 0x0020_0000)
} catch {}
check(caughtHuge, "frame decoder rejects > 1 MiB frame before allocating payload")

// 6. Hardware keyboard HID usage -> Windows VK and UIKeyModifierFlags -> WebEventFlags (matching GeckoKeyboardSupport.h).
check(SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x04) == 0x41
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x1D) == 0x5A
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x28) == 0x0D
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x29) == 0x1B
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x2A) == 0x08
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x2B) == 0x09
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x4F) == 0x27
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x50) == 0x25
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x51) == 0x28
      && SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: 0x07, hidUsage: 0x52) == 0x26,
      "HID usages translate to Windows virtual key codes for letters, Return, Esc, Backspace, Tab and arrows")

let uiAllMods = SharedEngineKeyMap.uiCommand | SharedEngineKeyMap.uiShift | SharedEngineKeyMap.uiAlphaShift | SharedEngineKeyMap.uiAlternate | SharedEngineKeyMap.uiControl
let webMods = SharedEngineKeyMap.webEventFlags(fromUIModifierFlags: uiAllMods)
check(Int(webMods) == ((1 << 16) | (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)),
      "UIKeyModifierFlags map bit-for-bit to GeckoKeyboardSupport.h WebEventFlags (Command=1<<16, Shift=1<<17, Caps=1<<18, Option=1<<19, Control=1<<20)")

// 7. Snapshot persistence store.
let snapDir = tempRoot.appendingPathComponent("snapshots", isDirectory: true).path
let store = SharedEngineSnapshotStore(directoryPath: snapDir)
let snap = SharedEngineSnapshot(
    appId: validProdA,
    sessionContextId: "gvctx0123456789abcdef",
    url: "https://en.wikipedia.org/wiki/Main_Page",
    title: "Wikipedia",
    serializedGeckoState: "{\"history\":{\"entries\":[{\"url\":\"https://en.wikipedia.org/wiki/Main_Page\"}],\"index\":1}}",
    updatedAt: 1_700_000_000
)
check(store.save(snap), "saves session snapshot atomically")
check(store.load(appId: validProdA) == snap, "loads saved session snapshot back identically")
store.remove(appId: validProdA)
check(store.load(appId: validProdA) == nil, "removes session snapshot on clearData / delete")

// 8. Session lifecycle registry: 2 concurrent apps, foreground tracking, 60 s disconnect grace, reattach, Force Quit isolation, idle exit.
let registry = SharedEngineLifecycleRegistry(closeGraceSeconds: 60.0)
check(!registry.isHostForegroundWanted && !registry.shouldExitWhenIdle,
      "fresh host neither requests foreground nor exits before first session")

let attachA = registry.attach(
    appId: validProdA,
    appName: "Wiki",
    startURL: "https://en.wikipedia.org/",
    scope: ["https://*.wikipedia.org/"],
    blockTrackers: "standard",
    connectionId: 1,
    peerPid: 1001,
    isForeground: true
)!
let attachB = registry.attach(
    appId: validProdB,
    appName: "OSM",
    startURL: "https://www.openstreetmap.org/",
    scope: ["https://*.openstreetmap.org/"],
    blockTrackers: "strict",
    connectionId: 2,
    peerPid: 1002,
    isForeground: false
)!
check(attachA.createdNewSession && attachB.createdNewSession && registry.sessionsByAppId.count == 2,
      "attaches two concurrent site apps in two distinct sessions")
check(registry.isHostForegroundWanted, "host stays foreground while at least one connected site app is foreground")

_ = registry.setForeground(appId: validProdA, connectionId: 1, isForeground: false, isFocused: false)
check(!registry.isHostForegroundWanted, "host drops foreground state when all connected site apps enter background")

// Window A disconnects at t = 1000 -> 60 s grace. Reattaching at t = 1030 reuses live session.
check(registry.noteClientDisconnected(appId: validProdA, connectionId: 1, now: 1000.0),
      "window disconnect starts 60 s close grace without destroying session")
check(registry.expireDisconnectedSessions(at: 1059.0).isEmpty && registry.sessionsByAppId[validProdA] != nil,
      "disconnected session survives at 59 s (< 60 s grace)")
let reattachA = registry.attach(
    appId: validProdA,
    appName: "Wiki",
    startURL: "https://en.wikipedia.org/",
    scope: ["https://*.wikipedia.org/"],
    blockTrackers: "standard",
    connectionId: 3,
    peerPid: 1003,
    isForeground: true
)!
check(!reattachA.createdNewSession && reattachA.cancelledGraceTimer && registry.isHostForegroundWanted,
      "reopening window within 60 s cancels grace timer and reattaches live session")

// Force Quit of app B closes ONLY app B immediately; app A stays untouched.
let closedB = registry.closeImmediately(appId: validProdB)
check(closedB?.appId == validProdB && registry.sessionsByAppId[validProdB] == nil && registry.sessionsByAppId[validProdA] != nil,
      "Force Quit of one site app closes only its session and leaves other site apps untouched")

// Window A disconnects at t = 2000 and is not reopened -> expires at t = 2060 -> host exits idle.
_ = registry.noteClientDisconnected(appId: validProdA, connectionId: 3, now: 2000.0)
let expired = registry.expireDisconnectedSessions(at: 2060.0)
check(expired.map(\.appId) == [validProdA] && registry.shouldExitWhenIdle,
      "after last session's 60 s grace expires, host marks itself ready for clean idle exit")

// 9. Real AF_UNIX domain stream socket loopback check (kernel LOCAL_PEERPID + framed request/reply).
let sockPath = "/tmp/reynard-se-\(getpid()).sock"
unlink(sockPath)
defer { unlink(sockPath) }

let listenFd = socket(AF_UNIX, SOCK_STREAM, 0)
check(listenFd >= 0, "creates AF_UNIX socket")
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
sockPath.withCString { cstr in
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
        strncpy(raw, cstr, 103)
    }
}
let bindRc = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(listenFd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
check(bindRc == 0 && chmod(sockPath, 0o600) == 0 && listen(listenFd, 4) == 0,
      "binds 0600 AF_UNIX listener")

let clientFd = socket(AF_UNIX, SOCK_STREAM, 0)
let connRc = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.connect(clientFd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
let acceptedFd = Darwin.accept(listenFd, nil, nil)
check(connRc == 0 && acceptedFd >= 0, "connects client to AF_UNIX listener")

var peerPid: pid_t = 0
var pidLen = socklen_t(MemoryLayout<pid_t>.size)
let LOCAL_PEERPID_OPT: Int32 = 0x002
let gsoRc = getsockopt(acceptedFd, 0, LOCAL_PEERPID_OPT, &peerPid, &pidLen)
check(gsoRc == 0 && peerPid == getpid(), "kernel LOCAL_PEERPID matches connecting process PID (\(peerPid))")

let wireHello = try! SharedEngineFrameCodec.encode(["type": "attach", "appId": validProdA])
_ = wireHello.withUnsafeBytes { raw in
    Darwin.write(clientFd, raw.baseAddress!, raw.count)
}
var readBuf = [UInt8](repeating: 0, count: 512)
let nRead = Darwin.read(acceptedFd, &readBuf, readBuf.count)
let loopDecoder = SharedEngineFrameDecoder()
let loopFrames = try! loopDecoder.append(Data(readBuf.prefix(max(0, nRead))))
check(loopFrames.count == 1 && loopFrames[0]["appId"] as? String == validProdA,
      "framed JSON attach message round-trips across live AF_UNIX socket")

Darwin.close(clientFd)
Darwin.close(acceptedFd)
Darwin.close(listenFd)

// 10. Pending website data clears and profile residue.
let clearsDir = tempRoot.appendingPathComponent("pending-clears", isDirectory: true)
let clears = SharedEnginePendingClears(directoryPath: clearsDir.path)
let ctxA = SharedEngineConfig.sessionContextId(forAppId: validProdA)!
let ctxB = SharedEngineConfig.sessionContextId(forAppId: validProdB)!
check(clears.all().isEmpty, "clear policy: no pending clears at first")
let added = clears.add(contextId: ctxA, appId: validProdA, keepsSession: false, now: 100)
var stA = stat()
check(added != nil && clears.load(contextId: ctxA) == added && stat(clears.fileURL(contextId: ctxA)!.path, &stA) == 0
      && (stA.st_mode & 0o777) == 0o600, "clear policy: a clear is recorded in its own 0600 file before it is dispatched")
check(clears.add(contextId: "gvctx../../x", appId: nil, keepsSession: false, now: 1) == nil
      && clears.add(contextId: ctxB, appId: validProdA, keepsSession: false, now: 1) == nil,
      "clear policy: refuses a bad context id and an app id of another context")
clears.add(contextId: ctxB, appId: validProdB, keepsSession: true, now: 90)
let merged = clears.add(contextId: ctxB, appId: nil, keepsSession: false, now: 120)
check(merged?.keepsSession == false && merged?.queuedAt == 90 && merged?.appId == validProdB,
      "clear policy: a second clear of the same context merges (an app delete wins over a keep-open clear)")
check(clears.all().map(\.contextId) == [ctxB, ctxA], "clear policy: pending clears in queue order")
try! "{\"contextId\": \"\(ctxA)\"}".write(to: clearsDir.appendingPathComponent("\(ctxB).json"), atomically: true, encoding: .utf8)
check(clears.all().map(\.contextId) == [ctxA], "clear policy: a file whose content names another context is skipped")
clears.remove(contextId: ctxA)
clears.remove(contextId: ctxB)
check(clears.all().isEmpty, "clear policy: entries removed")

let settle = SharedEngineClearPolicy.settleSeconds
check(SharedEngineClearPolicy.exitDelay(now: 50, lastClearDispatchedAt: nil) == 0, "clear policy: no clear: the idle host may exit")
check(SharedEngineClearPolicy.exitDelay(now: 100.1, lastClearDispatchedAt: 100) > settle - 0.2,
      "clear policy: 0.1 s after a clear it waits \(settle - 0.1) s more")
check(SharedEngineClearPolicy.exitDelay(now: 100 + settle, lastClearDispatchedAt: 100) == 0, "clear policy: after the settle time it may exit")

let fresh = SharedEnginePendingClear(contextId: ctxA, appId: validProdA, queuedAt: 0, keepsSession: false, runs: ["r1"])
func verdict(_ e: SharedEnginePendingClear, _ dispatchedAt: TimeInterval?, _ residue: Int?, opened: Bool = false) -> SharedEngineClearPolicy.Verdict {
    return SharedEngineClearPolicy.verdict(for: e, dispatchedAt: dispatchedAt, now: 1000, residue: residue, openedAfterDispatch: opened)
}
func isDrop(_ v: SharedEngineClearPolicy.Verdict) -> Bool {
    if case .drop = v { return true }
    return false
}
check(verdict(fresh, nil, 0) == .keep, "clear policy: kept until this run dispatched it")
check(verdict(fresh, 1000 - settle + 1, 0) == .keep, "clear policy: kept within the settle time")
check(isDrop(verdict(fresh, 900, 0)), "clear policy: dropped once settled and none of the context's data is left")
check(verdict(fresh, 900, 3) == .keep, "clear policy: kept while data of the context is still in the profile")
check(verdict(fresh, 900, nil) == .keep, "clear policy: kept when the profile could not be read")
check(isDrop(verdict(fresh, 900, 3, opened: true)), "clear policy: dropped when the app opened again after the clear")
var keepOpen = fresh
keepOpen.keepsSession = true
check(isDrop(verdict(keepOpen, 900, 3)), "clear policy: a Clear Website Data with the app open is done once settled")
var stubborn = fresh
stubborn.runs = (1...SharedEngineClearPolicy.maxRuns).map { "r\($0)" }
check(isDrop(verdict(stubborn, 900, 3)), "clear policy: given up (logged) after \(SharedEngineClearPolicy.maxRuns) host runs")

// Residue in a fake profile: cookies.sqlite, permissions.sqlite, QuotaManager origin folders.
let profiles = tempRoot.appendingPathComponent("firefox", isDirectory: true)
let profile = profiles.appendingPathComponent("abcd.default", isDirectory: true)
try! FileManager.default.createDirectory(at: profile.appendingPathComponent("storage/default"), withIntermediateDirectories: true)
try! "[Profile0]\nName=default\nIsRelative=1\nPath=abcd.default\n".write(to: profiles.appendingPathComponent("profiles.ini"), atomically: true, encoding: .utf8)
func makeDB(_ file: String, _ sql: [String]) {
    var db: OpaquePointer?
    sqlite3_open(profile.appendingPathComponent(file).path, &db)
    for q in sql { sqlite3_exec(db, q, nil, nil, nil) }
    sqlite3_close(db)
}
let ctxT = SharedEngineConfig.sessionContextId(forAppId: "local.webapps1.a")!
let ctxTLonger = SharedEngineConfig.sessionContextId(forAppId: "local.webapps1.ab")!
check(ctxTLonger.hasPrefix(ctxT), "clear residue: test contexts \(ctxT) and \(ctxTLonger) share a prefix")
makeDB("cookies.sqlite", ["CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY, originAttributes TEXT, name TEXT)",
                          "INSERT INTO moz_cookies (originAttributes, name) VALUES ('^geckoViewUserContextId=\(ctxA)', 'a1')",
                          "INSERT INTO moz_cookies (originAttributes, name) VALUES ('^geckoViewUserContextId=\(ctxA)&partitionKey=x', 'a2')",
                          "INSERT INTO moz_cookies (originAttributes, name) VALUES ('^geckoViewUserContextId=\(ctxB)', 'b')",
                          "INSERT INTO moz_cookies (originAttributes, name) VALUES ('^geckoViewUserContextId=\(ctxTLonger)', 't')",
                          "INSERT INTO moz_cookies (originAttributes, name) VALUES ('', 'plain')"])
makeDB("permissions.sqlite", ["CREATE TABLE moz_perms (id INTEGER PRIMARY KEY, origin TEXT)",
                              "INSERT INTO moz_perms (origin) VALUES ('https://en.wikipedia.org^geckoViewUserContextId=\(ctxA)')"])
for name in ["https+++en.wikipedia.org^geckoViewUserContextId=\(ctxA)", "https+++osm.org^geckoViewUserContextId=\(ctxB)",
             "https+++a.org^geckoViewUserContextId=\(ctxTLonger)", "https+++plain.org"] {
    try! FileManager.default.createDirectory(at: profile.appendingPathComponent("storage/default/\(name)"), withIntermediateDirectories: true)
}
check(SharedEngineResidue.count(profilesDirectory: profiles, contextId: ctxA) == 4,
      "clear residue: 2 cookies + 1 permission + 1 storage folder of the deleted app are found")
check(SharedEngineResidue.count(profilesDirectory: profiles, contextId: ctxB) == 2, "clear residue: another app's data counted for it only")
check(SharedEngineResidue.count(profilesDirectory: profiles, contextId: ctxT) == 0,
      "clear residue: a context is not matched inside a longer one")
check(SharedEngineResidue.count(profilesDirectory: tempRoot.appendingPathComponent("no-profiles"), contextId: ctxA) == 0,
      "clear residue: no profile yet: nothing left")
try! Data("not a database".utf8).write(to: profile.appendingPathComponent("permissions.sqlite"))
check(SharedEngineResidue.count(profilesDirectory: profiles, contextId: ctxA) == nil,
      "clear residue: an unreadable store means 'cannot tell' (kept), never 'clean'")

// 11. The host's user.js goes through SiteModeMemory.writeUserPrefs: a pref dropped from the host's
//    table also leaves prefs.js.
let hostProfiles = tempRoot.appendingPathComponent("host-firefox", isDirectory: true)
let hostProfile = hostProfiles.appendingPathComponent("h.default", isDirectory: true)
try! FileManager.default.createDirectory(at: hostProfile, withIntermediateDirectories: true)
try! "[Profile0]\nName=default\nIsRelative=1\nPath=h.default\n".write(to: hostProfiles.appendingPathComponent("profiles.ini"), atomically: true, encoding: .utf8)
let hostNames = SharedEngineConfig.hostPrefs.map(\.name)
try! (hostNames + ["sitemode.test.dropped"]).joined(separator: "\n").write(
    to: hostProfile.appendingPathComponent(SiteModeMemory.managedNamesFileName), atomically: true, encoding: .utf8)
try! "user_pref(\"sitemode.test.dropped\", 7);\nuser_pref(\"browser.other\", 1);\n".write(
    to: hostProfile.appendingPathComponent("prefs.js"), atomically: true, encoding: .utf8)
check(SharedEngineConfig.writeHostUserPrefs(profilesDirectory: hostProfiles) == 1, "host user.js: the host profile is written")
let hostPrefsJS = (try? String(contentsOf: hostProfile.appendingPathComponent("prefs.js"), encoding: .utf8)) ?? ""
check(!hostPrefsJS.contains("sitemode.test.dropped") && hostPrefsJS.contains("browser.other"),
      "host user.js: a pref dropped from the host's table leaves prefs.js; other prefs stay")
check((try? String(contentsOf: hostProfile.appendingPathComponent("user.js"), encoding: .utf8)) == SharedEngineConfig.hostUserPrefsFile
      && SharedEngineConfig.hostUserPrefsFile.contains("user_pref(\"dom.ipc.processCount\", \(SharedEngineConfig.sharedContentProcessLimit));"),
      "host user.js: user.js is the host's table (its own content process count)")
let managedNow = (try? String(contentsOf: hostProfile.appendingPathComponent(SiteModeMemory.managedNamesFileName), encoding: .utf8)) ?? ""
check(managedNow == hostNames.joined(separator: "\n") + "\n", "host user.js: the host's names are kept for next time")

if failures > 0 {
    print("\(failures) check(s) failed (\(passed) passed)")
    exit(1)
}
print("all \(passed) shared-engine checks passed")
