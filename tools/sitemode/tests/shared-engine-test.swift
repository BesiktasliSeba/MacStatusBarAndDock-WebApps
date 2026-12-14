// Mac test of browser/Reynard/Client/SharedEngine/SharedEngineProtocol.swift, compiled together
// with SiteModeMemory.swift by tools/sitemode/test-shared-engine.sh.

import Darwin
import Foundation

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

// 4. Peer executable bundle verification (real .app directory, matching CFBundleIdentifier, rejects symlinks and .appex).
let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    .appendingPathComponent("reynard-shared-engine-test-\(getpid())-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempRoot) }

let fakeAppDir = tempRoot.appendingPathComponent("local.webapp.0123456789abcdef.app", isDirectory: true)
try! FileManager.default.createDirectory(at: fakeAppDir, withIntermediateDirectories: true)
let fakePlist: [String: Any] = [
    "CFBundleIdentifier": validProdA,
    "CFBundleExecutable": "WebAppThinHost",
]
let plistData = try! PropertyListSerialization.data(fromPropertyList: fakePlist, format: .xml, options: 0)
try! plistData.write(to: fakeAppDir.appendingPathComponent("Info.plist"))
let fakeExecPath = fakeAppDir.appendingPathComponent("WebAppThinHost").path

check(SharedEngineConfig.verifyPeerBundle(claimedAppId: validProdA, executablePath: fakeExecPath),
      "verifies peer executable inside real .app bundle with matching CFBundleIdentifier")
check(!SharedEngineConfig.verifyPeerBundle(claimedAppId: validProdB, executablePath: fakeExecPath),
      "rejects peer claiming another web app's CFBundleIdentifier")
check(!SharedEngineConfig.verifyPeerBundle(
    claimedAppId: validProdA,
    executablePath: fakeAppDir.appendingPathComponent("PlugIns/Reynard Helper.appex/Reynard Helper").path
), "rejects .appex helper executable trying to impersonate a site app")

let symlinkAppDir = tempRoot.appendingPathComponent("symlinked.app")
try! FileManager.default.createSymbolicLink(at: symlinkAppDir, withDestinationURL: fakeAppDir)
check(!SharedEngineConfig.verifyPeerBundle(
    claimedAppId: validProdA,
    executablePath: symlinkAppDir.appendingPathComponent("WebAppThinHost").path
), "rejects peer bundle behind a symlinked .app directory")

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

if failures > 0 {
    print("\(failures) check(s) failed (\(passed) passed)")
    exit(1)
}
print("all \(passed) shared-engine checks passed")
