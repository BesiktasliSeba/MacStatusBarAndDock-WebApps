//
//  SharedEngineHostController.swift
//  Reynard
//
//  Headless shared Gecko runtime host serving thin UIKit site apps over a local Unix domain
//  stream socket. Each site app keeps its own process, window, scene, bundle ID, menu bar
//  identity and remote Core Animation layer context, while one Gecko parent and GPU process
//  draw all hosted sessions in isolated `gvctx...` contexts.
//  Added in the MacStatusBarAndDock-WebApps fork.
//

import Darwin
import Foundation
import GeckoView
import UIKit

final class SharedEngineHostController: NSObject {
    static let shared = SharedEngineHostController()

    private let registry = SharedEngineLifecycleRegistry()
    private lazy var snapshotStore = SharedEngineSnapshotStore(
        directoryPath: SharedEngineConfig.snapshotDirectory()
    )
    private let settingsManager = SessionSettingsManager()
    private let trackingProtection = TrackingProtectionManager()

    private var listener: SEUnixSocketListener?
    private var graceSweepTimer: Timer?
    private var nextConnectionId: UInt64 = 1
    private var connections: [UInt64: ClientConnection] = [:]
    private var hostedSessions: [String: HostedWebSession] = [:]
    private var isEngineMarkedForeground = false

    // Pending website data clears outlive this run until they are verified done.
    private lazy var pendingClears = SharedEnginePendingClears(
        directoryPath: SharedEngineConfig.pendingClearsDirectory()
    )
    private let runId = UUID().uuidString
    private var clearsDispatchedAt: [String: TimeInterval] = [:]
    private var openedAfterClear: Set<String> = []
    private var lastClearDispatchedAt: TimeInterval?
    private var clearSettleScheduled = false
    private var exitRecheckScheduled = false

    private final class ClientConnection {
        let id: UInt64
        let peerPid: Int32
        let executablePath: String
        let socket: SEUnixSocketConnection
        let decoder = SharedEngineFrameDecoder()
        var attachedAppId: String?

        init(id: UInt64, peer: SEUnixPeerInfo, socket: SEUnixSocketConnection) {
            self.id = id
            self.peerPid = peer.processId
            self.executablePath = peer.executablePath
            self.socket = socket
        }

        func send(_ message: [String: Any]) {
            guard let framed = try? SharedEngineFrameCodec.encode(message) else {
                return
            }
            _ = socket.sendData(framed)
        }
    }

    func start() {
        guard SharedEngineConfig.isEnabled(), listener == nil else {
            return
        }

        // Before the first attach: every clear a previous run did not finish, and every one the
        // root tool queued while no host ran.
        dispatchPendingClears()

        let socketPath = SharedEngineConfig.socketPath()
        listener = SEUnixSocketListener(
            socketPath: socketPath,
            queue: .main
        ) { [weak self] peer in
            self?.acceptPeer(peer)
        }

        graceSweepTimer = Timer.scheduledTimer(
            timeInterval: 5.0,
            target: self,
            selector: #selector(handleGraceSweepTimer),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func handleGraceSweepTimer() {
        sweepExpiredSessions()
    }

    private func acceptPeer(_ peer: SEUnixPeerInfo) {
        let connectionId = nextConnectionId
        nextConnectionId += 1

        var holder: ClientConnection?
        let socket = SEUnixSocketConnection(
            fileDescriptor: peer.fileDescriptor,
            queue: .main,
            dataHandler: { [weak self] chunk in
                guard let self, let conn = holder else { return }
                self.handleIncomingData(chunk, from: conn)
            },
            closeHandler: { [weak self] in
                guard let self, let conn = holder else { return }
                self.handleConnectionClosed(conn)
            }
        )
        let connection = ClientConnection(id: connectionId, peer: peer, socket: socket)
        holder = connection
        connections[connectionId] = connection
    }

    private func handleIncomingData(_ chunk: Data, from connection: ClientConnection) {
        let frames: [[String: Any]]
        do {
            frames = try connection.decoder.append(chunk)
        } catch {
            connection.send([
                "type": "error",
                "code": "wire_error",
                "message": "Invalid frame on shared engine socket",
            ])
            disconnect(connection)
            return
        }

        for frame in frames {
            handleMessage(frame, from: connection)
        }
    }

    private func disconnect(_ connection: ClientConnection) {
        connections.removeValue(forKey: connection.id)
        connection.socket.closeConnection()
        if let appId = connection.attachedAppId {
            connection.attachedAppId = nil
            if registry.noteClientDisconnected(
                appId: appId,
                connectionId: connection.id,
                now: Date().timeIntervalSince1970
            ) {
                hostedSessions[appId]?.clientDidDisconnect()
                synchronizeHostLifecycle()
            }
        }
    }

    private func handleConnectionClosed(_ connection: ClientConnection) {
        connections.removeValue(forKey: connection.id)
        if let appId = connection.attachedAppId {
            connection.attachedAppId = nil
            if registry.noteClientDisconnected(
                appId: appId,
                connectionId: connection.id,
                now: Date().timeIntervalSince1970
            ) {
                hostedSessions[appId]?.clientDidDisconnect()
                synchronizeHostLifecycle()
            }
        }
    }

    private func handleMessage(_ message: [String: Any], from connection: ClientConnection) {
        guard let type = message["type"] as? String else {
            return
        }

        if type == "attach" {
            handleAttach(message, from: connection)
            return
        }

        guard let appId = connection.attachedAppId,
              let hosted = hostedSessions[appId],
              registry.sessionsByAppId[appId]?.connectedConnectionId == connection.id else {
            connection.send([
                "type": "error",
                "code": "not_attached",
                "message": "Attach must succeed before session commands",
            ])
            return
        }

        switch type {
        case "setForeground":
            let fg = message["foreground"] as? Bool ?? false
            let focused = message["focused"] as? Bool ?? fg
            if registry.setForeground(appId: appId, connectionId: connection.id, isForeground: fg, isFocused: focused) {
                hosted.setForeground(fg, focused: focused)
                synchronizeHostLifecycle()
            }

        case "resize":
            let width = CGFloat((message["width"] as? NSNumber)?.doubleValue ?? 1024.0)
            let height = CGFloat((message["height"] as? NSNumber)?.doubleValue ?? 768.0)
            let scale = CGFloat((message["scale"] as? NSNumber)?.doubleValue ?? Double(UIScreen.main.scale))
            let darkMode = message["darkMode"] as? Bool ?? false
            hosted.resize(size: CGSize(width: width, height: height), scale: scale, darkMode: darkMode)

        case "touch":
            let phase = message["phase"] as? String ?? "cancelled"
            let timestamp = (message["timestamp"] as? NSNumber)?.doubleValue ?? 0
            let modifiers = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            let buttons = (message["buttonMask"] as? NSNumber)?.intValue ?? 0
            let touches = message["touches"] as? [[String: Any]] ?? []
            hosted.surface?.dispatchTouches(
                touches,
                phase: phase,
                timestamp: timestamp,
                modifierFlags: modifiers,
                buttonMask: buttons
            )

        case "pointerHover":
            let state = message["state"] as? String ?? "changed"
            let x = CGFloat((message["x"] as? NSNumber)?.doubleValue ?? 0)
            let y = CGFloat((message["y"] as? NSNumber)?.doubleValue ?? 0)
            let modifiers = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            hosted.surface?.dispatchPointerHover(
                at: CGPoint(x: x, y: y),
                state: state,
                modifierFlags: modifiers
            )

        case "scroll":
            let state = message["state"] as? String ?? "changed"
            let x = CGFloat((message["x"] as? NSNumber)?.doubleValue ?? 0)
            let y = CGFloat((message["y"] as? NSNumber)?.doubleValue ?? 0)
            let dx = CGFloat((message["deltaX"] as? NSNumber)?.doubleValue ?? 0)
            let dy = CGFloat((message["deltaY"] as? NSNumber)?.doubleValue ?? 0)
            let timestamp = (message["timestamp"] as? NSNumber)?.doubleValue ?? 0
            let modifiers = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            let continuous = message["continuous"] as? Bool ?? true
            hosted.surface?.dispatchScroll(
                at: CGPoint(x: x, y: y),
                delta: CGPoint(x: dx, y: dy),
                state: state,
                timestamp: timestamp,
                modifierFlags: modifiers,
                continuous: continuous
            )

        case "pinch":
            let state = message["state"] as? String ?? "changed"
            let x = CGFloat((message["x"] as? NSNumber)?.doubleValue ?? 0)
            let y = CGFloat((message["y"] as? NSNumber)?.doubleValue ?? 0)
            let scale = CGFloat((message["scale"] as? NSNumber)?.doubleValue ?? 1.0)
            let modifiers = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            hosted.surface?.dispatchPinch(
                at: CGPoint(x: x, y: y),
                scale: scale,
                state: state,
                modifierFlags: modifiers
            )

        case "secondaryClick":
            let x = CGFloat((message["x"] as? NSNumber)?.doubleValue ?? 0)
            let y = CGFloat((message["y"] as? NSNumber)?.doubleValue ?? 0)
            let modifiers = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            hosted.surface?.dispatchSecondaryClick(
                at: CGPoint(x: x, y: y),
                modifierFlags: modifiers
            )

        case "key":
            let phase = message["phase"] as? String ?? "down"
            let usagePage = (message["usagePage"] as? NSNumber)?.intValue ?? 0x07
            let usage = (message["usage"] as? NSNumber)?.intValue ?? 0
            let chars = message["characters"] as? String ?? ""
            let charsNoMod = message["charactersIgnoringModifiers"] as? String ?? chars
            let uiMods = (message["modifierFlags"] as? NSNumber)?.intValue ?? 0
            let repeating = message["repeating"] as? Bool ?? false
            let timestamp = (message["timestamp"] as? NSNumber)?.doubleValue ?? 0
            let vk = SharedEngineKeyMap.windowsVirtualKeyCode(hidUsagePage: usagePage, hidUsage: usage)
            let webMods = SharedEngineKeyMap.webEventFlags(fromUIModifierFlags: uiMods)
            hosted.surface?.dispatchHardwareKey(
                withPhase: phase,
                windowsVirtualKey: vk,
                characters: chars,
                charactersIgnoringModifiers: charsNoMod,
                webModifiers: webMods,
                repeating: repeating,
                timestamp: timestamp
            )

        case "modifiers":
            let oldFlags = (message["oldFlags"] as? NSNumber)?.intValue ?? 0
            let newFlags = (message["newFlags"] as? NSNumber)?.intValue ?? 0
            hosted.surface?.dispatchModifierFlagsChange(from: oldFlags, to: newFlags)

        case "textInsert":
            if let text = message["text"] as? String {
                hosted.surface?.insertText(text)
            }

        case "textDeleteBackward":
            hosted.surface?.deleteBackward()

        case "textReplace":
            let start = (message["startOffset"] as? NSNumber)?.intValue ?? 0
            let end = (message["endOffset"] as? NSNumber)?.intValue ?? start
            let text = message["text"] as? String ?? ""
            hosted.surface?.replaceStartOffset(start, endOffset: end, withText: text)

        case "textSetMarked":
            let text = message["text"] as? String ?? ""
            let selLoc = (message["selectedLocation"] as? NSNumber)?.intValue ?? text.utf16.count
            let selLen = (message["selectedLength"] as? NSNumber)?.intValue ?? 0
            hosted.surface?.setMarkedText(text, selectedLocation: selLoc, selectedLength: selLen)

        case "textUnmark":
            hosted.surface?.unmarkText()

        case "textDictation":
            if let text = message["text"] as? String {
                hosted.surface?.insertDictationText(text)
            }

        case "navigate":
            let action = message["action"] as? String ?? ""
            let url = message["url"] as? String
            hosted.performNavigation(action: action, url: url)

        case "clearData":
            let closeAfter = message["includeSessionClose"] as? Bool ?? false
            if closeAfter {
                closeHostedSessionImmediately(appId: appId, clearStorage: true)
                connection.attachedAppId = nil
                disconnect(connection)
            } else {
                clearWebsiteData(contextId: hosted.sessionContextId, appId: appId, keepsSession: true)
            }

        case "promptReply":
            hosted.handlePromptReply(message)

        case "permissionReply":
            hosted.handlePermissionReply(message)

        case "detach":
            connection.attachedAppId = nil
            _ = registry.noteClientDisconnected(
                appId: appId,
                connectionId: connection.id,
                now: Date().timeIntervalSince1970
            )
            hosted.clientDidDisconnect()
            disconnect(connection)
            synchronizeHostLifecycle()

        case "closeSession":
            let clearStorage = message["clearStorage"] as? Bool ?? false
            connection.attachedAppId = nil
            closeHostedSessionImmediately(appId: appId, clearStorage: clearStorage)
            disconnect(connection)

        default:
            break
        }
    }

    private func handleAttach(_ message: [String: Any], from connection: ClientConnection) {
        guard let appId = message["appId"] as? String,
              SharedEngineConfig.isAllowedClientAppId(appId),
              SharedEngineConfig.verifyPeerBundle(
                claimedAppId: appId,
                executablePath: connection.executablePath,
                allowLabClients: SharedEngineConfig.allowsLabClients()
              ),
              let startURLString = message["startURL"] as? String,
              let startURL = URL(string: startURLString),
              SiteMode.isWebURL(startURL) else {
            connection.send([
                "type": "error",
                "code": "peer_rejected",
                "message": "Client app ID or peer bundle verification failed",
            ])
            disconnect(connection)
            return
        }

        let appName = (message["appName"] as? String) ?? startURL.host ?? appId
        let scope = (message["scope"] as? [String]) ?? []
        let blockTrackers = message["blockTrackers"] as? String
        let width = CGFloat((message["width"] as? NSNumber)?.doubleValue ?? 1024.0)
        let height = CGFloat((message["height"] as? NSNumber)?.doubleValue ?? 768.0)
        let scale = CGFloat((message["scale"] as? NSNumber)?.doubleValue ?? Double(UIScreen.main.scale))
        let darkMode = message["darkMode"] as? Bool ?? false
        let isForeground = message["foreground"] as? Bool ?? true
        let desktopMode = message["desktopMode"] as? Bool

        guard let outcome = registry.attach(
            appId: appId,
            appName: appName,
            startURL: startURL.absoluteString,
            scope: scope,
            blockTrackers: blockTrackers,
            connectionId: connection.id,
            peerPid: connection.peerPid,
            isForeground: isForeground
        ) else {
            disconnect(connection)
            return
        }

        if let evictedId = outcome.evictedPreviousConnectionId,
           let oldConn = connections.removeValue(forKey: evictedId) {
            oldConn.attachedAppId = nil
            oldConn.socket.closeConnection()
        }

        connection.attachedAppId = appId
        let contextId = outcome.descriptor.sessionContextId
        if let entry = pendingClears.load(contextId: contextId) {
            // Queued while this host ran (the root tool): the clear goes before the session's own
            // loads; what the app stores after it is its own.
            if clearsDispatchedAt[contextId] == nil {
                dispatchClear(entry)
            }
            openedAfterClear.insert(contextId)
        }
        synchronizeHostLifecycle()

        let hosted: HostedWebSession
        let restoredFromSnapshot: Bool
        if let existing = hostedSessions[appId] {
            hosted = existing
            restoredFromSnapshot = false
            hosted.rebindClient(
                peerPid: connection.peerPid,
                size: CGSize(width: width, height: height),
                scale: scale,
                darkMode: darkMode,
                isForeground: isForeground,
                sendHandler: { [weak connection] payload in
                    connection?.send(payload)
                }
            )
        } else {
            let savedSnapshot = snapshotStore.load(appId: appId)
            let created = HostedWebSession(
                descriptor: outcome.descriptor,
                settingsManager: settingsManager,
                trackingProtection: trackingProtection,
                snapshotStore: snapshotStore,
                registry: registry,
                initialSize: CGSize(width: width, height: height),
                scale: scale,
                darkMode: darkMode,
                desktopMode: desktopMode,
                isForeground: isForeground,
                restoringSnapshot: savedSnapshot,
                sendHandler: { [weak connection] payload in
                    connection?.send(payload)
                }
            )
            hostedSessions[appId] = created
            hosted = created
            restoredFromSnapshot = (savedSnapshot != nil)
        }

        connection.send([
            "type": "attached",
            "appId": appId,
            "sessionContextId": outcome.descriptor.sessionContextId,
            "contextId": hosted.contextId,
            "hostPid": getpid(),
            "url": hosted.currentURL,
            "title": hosted.currentTitle,
            "canGoBack": hosted.canGoBack,
            "canGoForward": hosted.canGoForward,
            "isLoading": hosted.isLoading,
            "restoredFromSnapshot": restoredFromSnapshot,
        ])
    }

    private func closeHostedSessionImmediately(appId: String, clearStorage: Bool) {
        let removed = registry.closeImmediately(appId: appId)
        let hosted = hostedSessions.removeValue(forKey: appId)
        // The session closes first, so nothing it still saves comes after the clear.
        hosted?.close()
        if clearStorage,
           let contextId = hosted?.sessionContextId ?? removed?.sessionContextId
               ?? SharedEngineConfig.sessionContextId(forAppId: appId) {
            clearWebsiteData(contextId: contextId, appId: appId, keepsSession: false)
        }
        synchronizeHostLifecycle()
    }

    // MARK: - Website data clears

    /// Every pending clear not yet dispatched in this run.
    private func dispatchPendingClears() {
        for entry in pendingClears.all() where clearsDispatchedAt[entry.contextId] == nil {
            dispatchClear(entry)
        }
    }

    /// Records the clear first (so a host that ends mid-clear repeats it at its next start),
    /// then dispatches it.
    private func clearWebsiteData(contextId: String, appId: String?, keepsSession: Bool) {
        if let entry = pendingClears.add(contextId: contextId, appId: appId, keepsSession: keepsSession,
                                         now: Date().timeIntervalSince1970) {
            dispatchClear(entry)
            return
        }
        NSLog("SharedEngine: could not record the clear of %@; clearing without a record", contextId)
        dispatchClear(SharedEnginePendingClear(contextId: contextId, appId: appId,
                                               queuedAt: Date().timeIntervalSince1970, keepsSession: keepsSession),
                      record: false)
    }

    /// GeckoView:ClearSessionContextData is one-way (its handler never answers), so the host
    /// keeps running SharedEngineClearPolicy.settleSeconds after it and then checks the profile.
    private func dispatchClear(_ entry: SharedEnginePendingClear, record: Bool = true) {
        GeckoStorageController.clearSessionContextData(contextId: entry.contextId)
        if let appId = entry.appId {
            snapshotStore.remove(appId: appId)
        }
        let now = Date().timeIntervalSince1970
        clearsDispatchedAt[entry.contextId] = now
        openedAfterClear.remove(entry.contextId)
        lastClearDispatchedAt = now
        if record, !entry.runs.contains(runId) {
            var updated = entry
            updated.runs = Array((entry.runs + [runId]).suffix(SharedEngineClearPolicy.maxRuns))
            pendingClears.save(updated)
        }
        NSLog("SharedEngine: website data of %@ cleared (%@)", entry.contextId,
              entry.keepsSession ? "app kept open" : "app gone")
        scheduleClearSettle()
    }

    private func scheduleClearSettle() {
        guard !clearSettleScheduled else {
            return
        }
        clearSettleScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + SharedEngineClearPolicy.settleSeconds + 0.25) { [weak self] in
            guard let self else {
                return
            }
            self.clearSettleScheduled = false
            self.settlePendingClears()
            self.synchronizeHostLifecycle()
        }
    }

    /// Drops the entries that are done (SharedEngineClearPolicy.verdict); the rest stay for the
    /// next start, which dispatches them again (the clear is idempotent).
    private func settlePendingClears() {
        dispatchPendingClears()
        let now = Date().timeIntervalSince1970
        let profiles = SiteModeMemory.profilesDirectory()
        for entry in pendingClears.all() {
            let dispatchedAt = clearsDispatchedAt[entry.contextId]
            let opened = openedAfterClear.contains(entry.contextId)
            let residue = (opened || entry.keepsSession) ? nil
                : profiles.flatMap { SharedEngineResidue.count(profilesDirectory: $0, contextId: entry.contextId) }
            switch SharedEngineClearPolicy.verdict(for: entry, dispatchedAt: dispatchedAt, now: now,
                                                   residue: residue, openedAfterDispatch: opened) {
            case .keep:
                if let dispatchedAt, now - dispatchedAt < SharedEngineClearPolicy.settleSeconds {
                    scheduleClearSettle()
                } else {
                    NSLog("SharedEngine: %@ still has %@ items after the clear; kept for the next start",
                          entry.contextId, residue.map(String.init) ?? "unknown")
                }
            case .drop(let why):
                pendingClears.remove(contextId: entry.contextId)
                NSLog("SharedEngine: clear of %@ done: %@", entry.contextId, why)
            }
        }
    }

    private func sweepExpiredSessions() {
        let now = Date().timeIntervalSince1970
        let expired = registry.expireDisconnectedSessions(at: now)
        guard !expired.isEmpty else {
            return
        }
        for descriptor in expired {
            if let hosted = hostedSessions.removeValue(forKey: descriptor.appId) {
                hosted.flushAndSaveSnapshot()
                hosted.close()
            }
        }
        synchronizeHostLifecycle()
    }

    private func synchronizeHostLifecycle() {
        let wantsForeground = registry.isHostForegroundWanted
        if wantsForeground != isEngineMarkedForeground {
            isEngineMarkedForeground = wantsForeground
            SESetGeckoAppShellForeground(wantsForeground, wantsForeground)
        }
        // P10: an attach, a detach, a closed session and the engine's foreground
        // change all move the engine's children in RunningBoard, which can put its own limit back.
        // The children's RunningBoard monitors catch that too; these re-checks are the net.
        SiteModeChildLimits.shared.stateChanged(wantsForeground ? "host sessions changed (engine in front)"
                                                                : "host sessions changed (engine in the back)")

        if registry.shouldExitWhenIdle && connections.isEmpty && hostedSessions.isEmpty {
            // Never exit within the settle time of a clear this run dispatched.
            let delay = SharedEngineClearPolicy.exitDelay(now: Date().timeIntervalSince1970,
                                                          lastClearDispatchedAt: lastClearDispatchedAt)
            if delay > 0 {
                if !exitRecheckScheduled {
                    exitRecheckScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.05) { [weak self] in
                        self?.exitRecheckScheduled = false
                        self?.synchronizeHostLifecycle()
                    }
                }
                return
            }
            settlePendingClears()
            listener?.stop()
            listener = nil
            graceSweepTimer?.invalidate()
            graceSweepTimer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                Self.endIdleHost()
            }
        }
    }

    /// The idle host ends with `_exit`, Gecko's own immediate-exit path, not
    /// `exit`, which would run atexit handlers and C++ static destructors while Gecko's threads
    /// still run. Everything the host keeps is already on disk here: the sessions' snapshots
    /// were saved when they closed, and every clear had its settle time.
    private static func endIdleHost() -> Never {
        _exit(0)
    }
}

// MARK: - Per-Site Hosted GeckoSession

private final class HostedWebSession: NavigationDelegate, ContentDelegate, ProgressDelegate, HistoryDelegate, PromptDelegate, PermissionEmbedderDelegate, PrintDelegate {
    let appId: String
    let sessionContextId: String
    let siteMode: SiteMode
    private let settingsManager: SessionSettingsManager
    private let trackingProtection: TrackingProtectionManager
    private let snapshotStore: SharedEngineSnapshotStore
    private weak var registry: SharedEngineLifecycleRegistry?

    private var mainSession: GeckoSession
    private var popupSession: GeckoSession?
    private var popupIsAtFirstLoad = false

    private(set) var surface: SEHostedSessionSurface?
    private var sendToClient: (([String: Any]) -> Void)?

    private var currentSize: CGSize
    private var currentScale: CGFloat
    private var isDarkMode: Bool
    private var prefersDesktopMode: Bool?
    private var isForeground: Bool
    private var isFocused: Bool

    private(set) var currentURL: String
    private(set) var currentTitle: String
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private var progress = 0
    private var pageStoppedWorking = false
    private var needsReloadOnForeground = false
    private var recentKills: [Date] = []
    private var lastCloseReopen: Date?
    private var latestSerializedState: String?

    private var pendingPrompts: [String: CheckedContinuation<PromptResponse?, Never>] = [:]
    private var pendingContentPermissions: [String: (permission: ContentPermission, continuation: CheckedContinuation<ContentPermission.Value, Never>)] = [:]
    private var pendingMediaPermissions: [String: CheckedContinuation<Bool, Never>] = [:]

    var contextId: UInt32 {
        return surface?.contextId ?? 0
    }

    private var activeSession: GeckoSession {
        return popupSession ?? mainSession
    }

    init(
        descriptor: SharedEngineSessionDescriptor,
        settingsManager: SessionSettingsManager,
        trackingProtection: TrackingProtectionManager,
        snapshotStore: SharedEngineSnapshotStore,
        registry: SharedEngineLifecycleRegistry,
        initialSize: CGSize,
        scale: CGFloat,
        darkMode: Bool,
        desktopMode: Bool?,
        isForeground: Bool,
        restoringSnapshot: SharedEngineSnapshot?,
        sendHandler: @escaping ([String: Any]) -> Void
    ) {
        self.appId = descriptor.appId
        self.sessionContextId = descriptor.sessionContextId
        self.settingsManager = settingsManager
        self.trackingProtection = trackingProtection
        self.snapshotStore = snapshotStore
        self.registry = registry
        self.currentSize = initialSize
        self.currentScale = scale
        self.isDarkMode = darkMode
        self.prefersDesktopMode = desktopMode
        self.isForeground = isForeground
        self.isFocused = isForeground
        self.currentURL = restoringSnapshot?.url ?? descriptor.startURL
        self.currentTitle = restoringSnapshot?.title ?? descriptor.appName
        self.latestSerializedState = restoringSnapshot?.serializedGeckoState
        self.sendToClient = sendHandler

        var siteDict: [String: Any] = ["StartURL": descriptor.startURL]
        if !descriptor.scope.isEmpty {
            siteDict["Scope"] = descriptor.scope
        }
        if let trackers = descriptor.blockTrackers {
            siteDict["BlockTrackers"] = trackers
        }
        let infoDict: [String: Any] = [
            "CFBundleDisplayName": descriptor.appName,
            "SiteMode": siteDict,
        ]
        self.siteMode = SiteMode(infoDictionary: infoDict) ?? SiteMode(infoDictionary: [
            "CFBundleDisplayName": descriptor.appName,
            "SiteMode": ["StartURL": "https://example.invalid/"],
        ])!

        let baseSettings = settingsManager.settings(for: descriptor.startURL, tabID: nil)
        let websiteMode: WebsiteModeSetting
        if let desktopMode {
            let mode = desktopMode ? 1 : 0
            websiteMode = WebsiteModeSetting(
                userAgentOverride: baseSettings.websiteMode.userAgentOverride,
                platformOverride: baseSettings.websiteMode.platformOverride,
                appVersionOverride: baseSettings.websiteMode.appVersionOverride,
                oscpuOverride: baseSettings.websiteMode.oscpuOverride,
                buildIDOverride: baseSettings.websiteMode.buildIDOverride,
                userAgentMode: mode,
                viewportMode: mode
            )
        } else {
            websiteMode = baseSettings.websiteMode
        }

        let geckoSettings = GeckoSessionSettings(
            websiteMode: websiteMode,
            pageZoom: baseSettings.pageZoom,
            language: baseSettings.language,
            displayMode: .standalone,
            sessionContextId: descriptor.sessionContextId
        )
        self.mainSession = GeckoSession(settings: geckoSettings, isPrivateMode: false)

        bindDelegates(to: mainSession)
        mainSession.open()
        attachSurface(for: mainSession, peerPid: descriptor.peerPid)
        mainSession.setActive(isForeground)
        mainSession.setFocused(isForeground)

        if let serialized = restoringSnapshot?.serializedGeckoState,
           let state = GeckoSessionState(serializedString: serialized),
           !state.isEmpty {
            mainSession.restoreState(state)
        } else {
            mainSession.load(currentURL)
        }
    }

    private func makeSessionSettings(for url: String) -> GeckoSessionSettings {
        let base = settingsManager.settings(for: url, tabID: nil)
        let websiteMode: WebsiteModeSetting
        if let prefersDesktopMode {
            let mode = prefersDesktopMode ? 1 : 0
            websiteMode = WebsiteModeSetting(
                userAgentOverride: base.websiteMode.userAgentOverride,
                platformOverride: base.websiteMode.platformOverride,
                appVersionOverride: base.websiteMode.appVersionOverride,
                oscpuOverride: base.websiteMode.oscpuOverride,
                buildIDOverride: base.websiteMode.buildIDOverride,
                userAgentMode: mode,
                viewportMode: mode
            )
        } else {
            websiteMode = base.websiteMode
        }
        return GeckoSessionSettings(
            websiteMode: websiteMode,
            pageZoom: base.pageZoom,
            language: base.language,
            displayMode: .standalone,
            sessionContextId: sessionContextId
        )
    }

    private func bindDelegates(to session: GeckoSession) {
        session.navigationDelegate = self
        session.contentDelegate = self
        session.progressDelegate = self
        session.historyDelegate = self
        session.promptDelegate = self
        session.permissionDelegate = self
        session.printDelegate = self
        session.contentBlockingDelegate = trackingProtection
    }

    private func attachSurface(for session: GeckoSession, peerPid: Int32) {
        guard let engineView = session.engineView else {
            return
        }
        surface?.invalidateSurface()
        let newSurface = SEHostedSessionSurface(
            engineView: engineView,
            initialSize: currentSize,
            scale: currentScale,
            darkMode: isDarkMode,
            peerPid: peerPid
        )
        newSurface.editableStateChangedHandler = { [weak self] snapshot in
            self?.sendEditableState(snapshot)
        }
        surface = newSurface
    }

    func rebindClient(
        peerPid: Int32,
        size: CGSize,
        scale: CGFloat,
        darkMode: Bool,
        isForeground: Bool,
        sendHandler: @escaping ([String: Any]) -> Void
    ) {
        self.sendToClient = sendHandler
        self.currentSize = size
        self.currentScale = scale
        self.isDarkMode = darkMode
        surface?.updatePeerProcessId(peerPid)
        surface?.updateSize(size, scale: scale, darkMode: darkMode)
        setForeground(isForeground, focused: isForeground)
        pushStateChanged()
    }

    func clientDidDisconnect() {
        sendToClient = nil
        cancelPendingContinuations()
        setForeground(false, focused: false)
        flushAndSaveSnapshot()
    }

    func setForeground(_ foreground: Bool, focused: Bool) {
        isForeground = foreground
        isFocused = focused
        activeSession.setActive(foreground)
        activeSession.setFocused(focused)
        surface?.setFocusedSession(focused)
        if foreground && needsReloadOnForeground {
            needsReloadOnForeground = false
            pageStoppedWorking = false
            activeSession.reload()
        }
    }

    func resize(size: CGSize, scale: CGFloat, darkMode: Bool) {
        currentSize = size
        currentScale = scale
        isDarkMode = darkMode
        surface?.updateSize(size, scale: scale, darkMode: darkMode)
    }

    func performNavigation(action: String, url: String?) {
        switch action {
        case "back":
            if popupSession != nil && !canGoBack {
                closePopupSession()
            } else {
                activeSession.goBack()
            }
        case "forward":
            activeSession.goForward()
        case "reload":
            pageStoppedWorking = false
            activeSession.reload()
        case "tryAgain":
            recentKills.removeAll()
            pageStoppedWorking = false
            activeSession.reload()
        case "stop":
            activeSession.stop()
        case "home":
            closePopupSession()
            pageStoppedWorking = false
            mainSession.load(siteMode.startURL.absoluteString)
        case "closePopup":
            closePopupSession()
        case "exitFullScreen":
            activeSession.exitFullScreen()
        case "load":
            if let url, let parsed = URL(string: url), SiteMode.isWebURL(parsed) {
                pageStoppedWorking = false
                activeSession.load(parsed.absoluteString)
            }
        case "printPDF":
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.onPrint(session: self.activeSession, browsingContextId: nil)
            }
        default:
            break
        }
    }

    func flushAndSaveSnapshot() {
        mainSession.flushSessionState()
        persistSnapshot()
    }

    private func persistSnapshot() {
        guard SiteMode.isWebURL(URL(string: currentURL) ?? siteMode.startURL) else {
            return
        }
        let snap = SharedEngineSnapshot(
            appId: appId,
            sessionContextId: sessionContextId,
            url: currentURL,
            title: currentTitle,
            serializedGeckoState: latestSerializedState,
            updatedAt: Date().timeIntervalSince1970
        )
        snapshotStore.save(snap)
    }

    func close() {
        sendToClient = nil
        cancelPendingContinuations()
        surface?.invalidateSurface()
        surface = nil
        if let popup = popupSession {
            trackingProtection.removeSession(popup)
            popup.close()
            popupSession = nil
        }
        trackingProtection.removeSession(mainSession)
        mainSession.close()
    }

    private func closePopupSession() {
        guard let popup = popupSession else {
            return
        }
        popupSession = nil
        popupIsAtFirstLoad = false
        trackingProtection.removeSession(popup)
        popup.close()

        let peerPid = registry?.sessionsByAppId[appId]?.peerPid ?? 0
        attachSurface(for: mainSession, peerPid: peerPid)
        mainSession.setActive(isForeground)
        mainSession.setFocused(isFocused)
        if let contextId = surface?.contextId {
            sendToClient?([
                "type": "contextChanged",
                "contextId": contextId,
            ])
        }
        pushStateChanged()
    }

    private func cancelPendingContinuations() {
        for (_, cont) in pendingPrompts {
            cont.resume(returning: nil)
        }
        pendingPrompts.removeAll()

        for (_, entry) in pendingContentPermissions {
            entry.continuation.resume(returning: .deny)
        }
        pendingContentPermissions.removeAll()

        for (_, cont) in pendingMediaPermissions {
            cont.resume(returning: false)
        }
        pendingMediaPermissions.removeAll()
    }

    private func sendEditableState(_ snapshot: SEEditableStateSnapshot) {
        sendToClient?([
            "type": "inputState",
            "isEditable": snapshot.isEditable,
            "keyboardType": snapshot.keyboardType,
            "returnKeyType": snapshot.returnKeyType,
            "autocapitalizationType": snapshot.autocapitalizationType,
            "autocorrectionType": snapshot.autocorrectionType,
            "isSecureTextEntry": snapshot.isSecureTextEntry,
            "text": snapshot.text,
            "selectedLocation": snapshot.selectedLocation,
            "selectedLength": snapshot.selectedLength,
            "markedLocation": snapshot.markedLocation == NSNotFound ? -1 : snapshot.markedLocation,
            "markedLength": snapshot.markedLength,
            "caretX": Double(snapshot.caretRect.origin.x),
            "caretY": Double(snapshot.caretRect.origin.y),
            "caretW": Double(snapshot.caretRect.size.width),
            "caretH": Double(snapshot.caretRect.size.height),
        ])
    }

    private func pushStateChanged() {
        let outOfScope = !siteMode.contains(currentURL)
        sendToClient?([
            "type": "stateChanged",
            "url": currentURL,
            "title": currentTitle,
            "canGoBack": canGoBack,
            "canGoForward": canGoForward,
            "isLoading": isLoading,
            "progress": progress,
            "isOutOfScope": outOfScope,
            "hasPopupWindow": popupSession != nil,
            "pageStoppedWorking": pageStoppedWorking,
        ])
    }

    // MARK: - NavigationDelegate

    func onLocationChange(session: GeckoSession, url: String?, permissions: [ContentPermission]) {
        guard session === activeSession else { return }
        if let url, !url.isEmpty {
            currentURL = url
            if session === mainSession {
                registry?.updatePageState(appId: appId, url: url, title: nil)
                persistSnapshot()
            }
        }
        pushStateChanged()
    }

    func onCanGoBack(session: GeckoSession, canGoBack: Bool) {
        guard session === activeSession else { return }
        self.canGoBack = canGoBack
        pushStateChanged()
    }

    func onCanGoForward(session: GeckoSession, canGoForward: Bool) {
        guard session === activeSession else { return }
        self.canGoForward = canGoForward
        pushStateChanged()
    }

    func onLoadRequest(session: GeckoSession, request: LoadRequest) async -> AllowOrDeny {
        let place: SiteMode.Place
        if session === popupSession {
            place = popupIsAtFirstLoad ? .newWindow : .window
            popupIsAtFirstLoad = false
        } else {
            place = .site
        }

        guard let decision = siteMode.navigation(for: request, in: place, pageURL: currentURL) else {
            if let schemeURL = URL(string: request.uri),
               let scheme = schemeURL.scheme?.lowercased(),
               scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" && scheme != "data" {
                sendToClient?([
                    "type": "openExternal",
                    "url": schemeURL.absoluteString,
                ])
                return .deny
            }
            return .allow
        }

        switch decision {
        case .stay:
            return .allow
        case .openOutside(let externalURL):
            sendToClient?([
                "type": "openExternal",
                "url": externalURL.absoluteString,
            ])
            if place == .newWindow {
                closePopupSession()
            }
            return .deny
        }
    }

    func onNewSession(
        session: GeckoSession,
        uri: String,
        windowId: String,
        target: LoadRequestTarget
    ) async -> GeckoSession? {
        if target == .background {
            if let url = URL(string: uri), SiteMode.isWebURL(url) {
                sendToClient?([
                    "type": "openExternal",
                    "url": url.absoluteString,
                ])
            }
            return nil
        }

        closePopupSession()
        let popupSettings = makeSessionSettings(for: uri.isEmpty ? currentURL : uri)
        let popup = GeckoSession(settings: popupSettings, isPrivateMode: false)
        bindDelegates(to: popup)
        popup.open(windowId: windowId)
        popupSession = popup
        popupIsAtFirstLoad = true

        let peerPid = registry?.sessionsByAppId[appId]?.peerPid ?? 0
        attachSurface(for: popup, peerPid: peerPid)
        popup.setActive(isForeground)
        popup.setFocused(isFocused)
        if let contextId = surface?.contextId {
            sendToClient?([
                "type": "contextChanged",
                "contextId": contextId,
            ])
        }
        pushStateChanged()
        return popup
    }

    // MARK: - ContentDelegate

    func onTitleChange(session: GeckoSession, title: String) {
        guard session === activeSession else { return }
        currentTitle = title
        if session === mainSession {
            registry?.updatePageState(appId: appId, url: nil, title: title)
            persistSnapshot()
        }
        pushStateChanged()
    }

    func onFullScreen(session: GeckoSession, fullScreen: Bool) {
        guard session === activeSession else { return }
        sendToClient?([
            "type": "fullScreen",
            "active": fullScreen,
        ])
    }

    func onCloseRequest(session: GeckoSession) {
        if session === popupSession {
            closePopupSession()
            return
        }
        guard SiteMode.reopensAfterClose(at: Date(), lastReopen: &lastCloseReopen) else {
            return
        }
        let peerPid = registry?.sessionsByAppId[appId]?.peerPid ?? 0
        let oldMain = mainSession
        let reopened = GeckoSession(
            settings: makeSessionSettings(for: siteMode.startURL.absoluteString),
            isPrivateMode: false
        )
        bindDelegates(to: reopened)
        reopened.open()
        mainSession = reopened
        attachSurface(for: reopened, peerPid: peerPid)
        reopened.setActive(isForeground)
        reopened.setFocused(isFocused)
        trackingProtection.removeSession(oldMain)
        oldMain.close()
        currentURL = siteMode.startURL.absoluteString
        reopened.load(currentURL)
        if let contextId = surface?.contextId {
            sendToClient?([
                "type": "contextChanged",
                "contextId": contextId,
            ])
        }
        pushStateChanged()
    }

    func onCrash(session: GeckoSession) {
        handleContentTermination(for: session)
    }

    func onKill(session: GeckoSession) {
        handleContentTermination(for: session)
    }

    private func handleContentTermination(for session: GeckoSession) {
        guard session === activeSession else { return }
        if !isForeground {
            needsReloadOnForeground = true
            return
        }
        if SiteMode.reloadsAfterKill(at: Date(), recentKills: &recentKills) {
            pageStoppedWorking = false
            session.reload()
        } else {
            pageStoppedWorking = true
            pushStateChanged()
        }
    }

    func onExternalResponse(session: GeckoSession, response: ExternalResponseInfo) async -> Bool {
        return true
    }

    func onExternalResponseComplete(session: GeckoSession, localFilePath: String, succeeded: Bool) {
        guard succeeded else { return }
        sendToClient?([
            "type": "presentShare",
            "filePath": localFilePath,
            "filename": (localFilePath as NSString).lastPathComponent,
            "isPrintPDF": false,
        ])
    }

    func onSavePdf(session: GeckoSession, request: SavePdfInfo) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.onPrint(session: session, browsingContextId: nil)
        }
    }

    // MARK: - ProgressDelegate & HistoryDelegate

    func onPageStart(session: GeckoSession, url: String) {
        guard session === activeSession else { return }
        isLoading = true
        progress = 5
        pageStoppedWorking = false
        pushStateChanged()
    }

    func onPageStop(session: GeckoSession, success: Bool) {
        guard session === activeSession else { return }
        isLoading = false
        progress = 100
        pushStateChanged()
    }

    func onProgressChange(session: GeckoSession, progress: Int) {
        guard session === activeSession else { return }
        self.progress = progress
        pushStateChanged()
    }

    func onSessionStateChange(session: GeckoSession, sessionState: GeckoSessionState) {
        guard session === mainSession else { return }
        latestSerializedState = sessionState.serializedString()
        persistSnapshot()
    }

    func onHistoryStateChange(session: GeckoSession, sessionState: GeckoSessionState) {
        guard session === mainSession else { return }
        latestSerializedState = sessionState.serializedString()
        persistSnapshot()
    }

    // MARK: - PrintDelegate

    func onPrint(session: GeckoSession, browsingContextId: Int64?) async throws {
        let pdfURL = try await session.printToPDF(browsingContextId: browsingContextId)
        let baseTitle = currentTitle.isEmpty ? siteMode.appName : currentTitle
        sendToClient?([
            "type": "presentShare",
            "filePath": pdfURL.path,
            "filename": "\(baseTitle).pdf",
            "mimeType": "application/pdf",
            "isPrintPDF": true,
        ])
    }

    // MARK: - PromptDelegate

    private func serializeChoices(_ choices: [PromptChoice]) -> [[String: Any]] {
        return choices.map { choice in
            var dict: [String: Any] = [
                "id": choice.id,
                "label": choice.label,
                "disabled": choice.disabled,
                "selected": choice.selected,
                "separator": choice.separator,
            ]
            if let items = choice.items {
                dict["items"] = serializeChoices(items)
            }
            return dict
        }
    }

    func onPrompt(session: GeckoSession, request: PromptRequest) async -> PromptResponse? {
        guard sendToClient != nil else {
            return nil
        }

        let promptId = request.id
        var payload: [String: Any] = [
            "type": "presentPrompt",
            "promptId": promptId,
        ]

        switch request {
        case .alert(let req):
            payload["kind"] = "alert"
            payload["title"] = req.title
            payload["message"] = req.message
        case .button(let req):
            payload["kind"] = "button"
            payload["title"] = req.title
            payload["message"] = req.message
            payload["buttonTitles"] = req.buttonTitles
        case .text(let req):
            payload["kind"] = "text"
            payload["title"] = req.title
            payload["message"] = req.message
            payload["defaultValue"] = req.value
        case .auth(let req):
            payload["kind"] = "auth"
            payload["title"] = req.title
            payload["message"] = req.message
            payload["mode"] = req.mode
            payload["uri"] = req.uri
            payload["username"] = req.username
        case .beforeUnload:
            payload["kind"] = "beforeUnload"
            payload["title"] = siteMode.appName
            payload["message"] = "Leave this page? Changes made on the page may not be saved."
        case .folderUpload(let req):
            payload["kind"] = "folderUpload"
            payload["title"] = siteMode.appName
            payload["message"] = "Upload all files from \"\(req.directoryName)\"?"
        case .choice(let req):
            payload["kind"] = "choice"
            payload["mode"] = req.mode
            payload["choices"] = serializeChoices(req.choices)
        case .color(let req):
            payload["kind"] = "color"
            payload["defaultValue"] = req.value
        case .dateTime(let req):
            payload["kind"] = "dateTime"
            payload["mode"] = req.mode
            payload["defaultValue"] = req.value
        case .share(let req):
            payload["kind"] = "share"
            payload["title"] = req.title
            payload["message"] = req.text
            if let url = req.url {
                payload["uri"] = url
            }
        case .file:
            return nil
        }

        return await withCheckedContinuation { continuation in
            if let existing = pendingPrompts.removeValue(forKey: promptId) {
                existing.resume(returning: nil)
            }
            pendingPrompts[promptId] = continuation
            sendToClient?(payload)
        }
    }

    func onPromptDismiss(session: GeckoSession, promptId: String) {
        if let cont = pendingPrompts.removeValue(forKey: promptId) {
            cont.resume(returning: nil)
        }
        sendToClient?([
            "type": "dismissPrompt",
            "promptId": promptId,
        ])
    }

    func handlePromptReply(_ message: [String: Any]) {
        guard let promptId = message["promptId"] as? String,
              let continuation = pendingPrompts.removeValue(forKey: promptId) else {
            return
        }
        if message["cancelled"] as? Bool == true {
            continuation.resume(returning: nil)
            return
        }
        if let buttonIndex = (message["buttonIndex"] as? NSNumber)?.intValue {
            continuation.resume(returning: .button(buttonIndex))
        } else if let text = message["text"] as? String {
            continuation.resume(returning: .text(text))
        } else if let username = message["username"] as? String {
            let password = message["password"] as? String ?? ""
            continuation.resume(returning: .auth(username: username, password: password))
        } else if let allowed = message["allowed"] as? Bool {
            continuation.resume(returning: .beforeUnload(allowed: allowed))
        } else if let choices = message["choices"] as? [String] {
            continuation.resume(returning: .choices(choices))
        } else if let color = message["color"] as? String {
            continuation.resume(returning: .color(color))
        } else if let dt = message["datetime"] as? String {
            continuation.resume(returning: .dateTime(dt))
        } else if let rawShare = (message["shareResult"] as? NSNumber)?.intValue,
                  let shareResult = SharePromptResult(rawValue: rawShare) {
            continuation.resume(returning: .share(shareResult))
        } else {
            continuation.resume(returning: .button(0))
        }
    }

    // MARK: - PermissionEmbedderDelegate

    func permissionDelegate(
        decideContentPermission permission: ContentPermission,
        session: GeckoSession
    ) async -> ContentPermission.Value {
        guard sendToClient != nil else {
            return .deny
        }
        let requestId = UUID().uuidString
        let permName = permission.permission?.rawValue ?? "unknown"
        let host = ContentPermission.permissionHost(from: permission.uri)

        let decision = await withCheckedContinuation { (continuation: CheckedContinuation<ContentPermission.Value, Never>) in
            pendingContentPermissions[requestId] = (permission, continuation)
            sendToClient?([
                "type": "presentPermission",
                "requestId": requestId,
                "kind": "content",
                "host": host,
                "uri": permission.uri,
                "permission": permName,
                "video": false,
                "audio": false,
            ])
        }

        if decision == .allow || decision == .deny {
            PermissionDelegate.setPermission(permission, value: decision)
        }
        return decision
    }

    func permissionDelegate(
        decideMediaPermission request: MediaPermissionRequest,
        session: GeckoSession
    ) async -> Bool {
        guard sendToClient != nil else {
            return false
        }
        let requestId = UUID().uuidString
        return await withCheckedContinuation { continuation in
            pendingMediaPermissions[requestId] = continuation
            sendToClient?([
                "type": "presentPermission",
                "requestId": requestId,
                "kind": "media",
                "host": request.host,
                "uri": request.uri,
                "permission": request.videoRequested && request.audioRequested
                    ? "camera_and_microphone"
                    : (request.videoRequested ? "camera" : "microphone"),
                "video": request.videoRequested,
                "audio": request.audioRequested,
            ])
        }
    }

    func handlePermissionReply(_ message: [String: Any]) {
        guard let requestId = message["requestId"] as? String else {
            return
        }
        let kind = message["kind"] as? String ?? "content"
        if kind == "media" {
            if let cont = pendingMediaPermissions.removeValue(forKey: requestId) {
                cont.resume(returning: message["granted"] as? Bool ?? false)
            }
            return
        }
        if let entry = pendingContentPermissions.removeValue(forKey: requestId) {
            let granted = message["granted"] as? Bool ?? false
            entry.continuation.resume(returning: granted ? .allow : .deny)
        }
    }
}
