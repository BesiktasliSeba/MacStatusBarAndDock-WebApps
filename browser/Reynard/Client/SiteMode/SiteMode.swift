//
//  SiteMode.swift
//  Reynard
//
//  Site mode for MacStatusBar&Dock web apps. Added in the MacStatusBarAndDock-WebApps fork.
//

import Foundation
import os
import GeckoView
import UIKit

/// Site mode turns the app into one website's own app when its Info.plist has a
/// `SiteMode` dictionary:
///
///     <key>SiteMode</key>
///     <dict>
///         <key>StartURL</key>
///         <string>https://example.com/app</string>
///         <key>Scope</key>
///         <array>
///             <string>https://example.com/</string>
///             <string>https://*.example.com/</string>
///         </array>
///         <key>BlockTrackers</key>
///         <string>strict</string>
///         <key>KeepRunning</key>
///         <true/>
///     </dict>
///
/// `Scope` is optional; without it the scope is the start URL's origin. Each entry is a URL
/// prefix: same scheme, host and port, and a path that starts with the entry's path.
/// `*.` before a host also matches its subdomains. The app's name comes from the bundle
/// (CFBundleDisplayName) and its icon from the bundle's icon keys.
///
/// `BlockTrackers` is optional: "standard" (Reynard's default), "strict" or "off", the app's own
/// Enhanced Tracking Protection. A value that changed since the app's last launch replaces the
/// person's earlier choice in the app's settings; otherwise that choice wins (the newest wins).
///
/// `KeepRunning` (a boolean, optional) keeps the app running while it is hidden: MacStatusBar&Dock
/// never unloads it (SiteModeUnload).
///
/// `DebugPages` (a boolean) is for test copies only and is never written by
/// MacStatusBar&Dock's tool: it adds about:memory and about:processes to the File menu.
///
/// Without the key the app is the normal browser and nothing here changes its behaviour.
///
/// SiteMode is nonisolated so that string lookups on any thread can use the app's name.
nonisolated struct SiteMode {
    static let current = SiteMode(infoDictionary: Bundle.main.infoDictionary)

    static var isEnabled: Bool {
        return current != nil
    }

    /// The pages `DebugPages` opens (test copies only).
    static let debugPageAddresses = ["about:memory", "about:processes"]

    nonisolated struct ScopeRule: Equatable {
        let scheme: String
        let host: String
        private(set) var includesSubdomains: Bool
        let port: Int
        private(set) var pathPrefix: String

        init?(_ value: String) {
            var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            var includesSubdomains = false
            if let range = value.range(of: "://*.") {
                value.replaceSubrange(range, with: "://")
                includesSubdomains = true
            }
            guard let components = URLComponents(string: value),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host?.lowercased(),
                  !host.isEmpty else {
                return nil
            }
            self.scheme = scheme
            self.host = host
            self.includesSubdomains = includesSubdomains
            self.port = components.port ?? SiteMode.defaultPort(for: scheme)
            self.pathPrefix = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        }

        func contains(_ components: URLComponents) -> Bool {
            guard let scheme = components.scheme?.lowercased(),
                  scheme == self.scheme,
                  let host = components.host?.lowercased(),
                  (components.port ?? SiteMode.defaultPort(for: scheme)) == port else {
                return false
            }
            guard host == self.host || (includesSubdomains && host.hasSuffix("." + self.host)) else {
                return false
            }
            let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            return path.hasPrefix(pathPrefix)
        }
        
        /// The whole origin of this rule's host.
        var origin: ScopeRule {
            var rule = self
            rule.includesSubdomains = false
            rule.pathPrefix = "/"
            return rule
        }
    }

    /// What site mode does with a top-level load.
    nonisolated enum Navigation: Equatable {
        /// Load it in the app.
        case stay
        /// Open it in the browser and do not load it here.
        case openOutside(URL)
    }

    /// Where a top-level load happens.
    nonisolated enum Place: Equatable {
        /// The site's own window.
        case site
        /// A window the site opened, shown over the site.
        case window
        /// A window the site just opened, at the first load it was opened for.
        case newWindow
    }

    let startURL: URL
    let scope: [ScopeRule]
    let appName: String
    /// "standard", "strict" or "off", or nil (Reynard's own default).
    let blockTrackers: String?
    /// Never unloaded while hidden (SiteModeUnload).
    let keepRunning: Bool
    /// Test copies only: about:memory and about:processes in the File menu.
    let debugPages: Bool

    init?(infoDictionary: [String: Any]?) {
        guard let siteMode = infoDictionary?["SiteMode"] as? [String: Any],
              let startValue = siteMode["StartURL"] as? String,
              let startURL = URL(string: startValue),
              Self.isWebURL(startURL),
              let startOrigin = ScopeRule(startURL.absoluteString) else {
            return nil
        }

        let startComponents = URLComponents(url: startURL, resolvingAgainstBaseURL: false)
        var scope = (siteMode["Scope"] as? [String] ?? []).compactMap(ScopeRule.init)
        if scope.isEmpty || !scope.contains(where: { startComponents.map($0.contains) == true }) {
            // The start page is always inside the app.
            scope.append(startOrigin.origin)
        }

        self.startURL = startURL
        self.scope = scope
        let trackers = siteMode["BlockTrackers"] as? String
        self.blockTrackers = trackers == "standard" || trackers == "strict" || trackers == "off" ? trackers : nil
        self.keepRunning = siteMode["KeepRunning"] as? Bool ?? false
        self.debugPages = siteMode["DebugPages"] as? Bool ?? false
        self.appName = (infoDictionary?["CFBundleDisplayName"] as? String)
        ?? (infoDictionary?["CFBundleName"] as? String)
        ?? startURL.host
        ?? ""
    }

    // MARK: - Scope

    func contains(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return scope.contains { $0.contains(components) }
    }

    func contains(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value) else {
            return false
        }
        return contains(url)
    }

    /// Decides a top-level load. Returns nil for URLs that are not http, https or about, which
    /// keep Reynard's own handling (mailto:, tel:, other apps' schemes).
    ///
    /// - about: pages stay: a site opens a blank window and then fills it in (sign-in windows).
    /// - Every new window the site asks for opens in the app. Gecko asks the same way for
    ///   window.open() and for a link with target="_blank", so the window's first load decides
    ///   (`Place.newWindow`).
    /// - Links opened in the background (Command-click) open outside: there are no tabs here.
    /// - Pages inside the scope stay.
    /// - Sign-in requests (OAuth 2.0, OpenID Connect, SAML, WS-Federation) stay, so a site that
    ///   sends the whole page to its identity provider still signs in.
    /// - Everything inside a window the site opened stays, so sign-in windows can move between
    ///   hosts and report back to the page that opened them.
    /// - A new window whose first load is a link the person followed to another site was opened
    ///   by a link with target="_blank": it opens outside. A window the site opened by script
    ///   (window.open(), a sign-in window) does not start with a followed link, so it stays.
    /// - In the app's own window, only a link the person follows from one of the site's pages
    ///   opens outside. Redirects and scripted navigations stay.
    func navigation(for request: LoadRequest, in place: Place, pageURL: String?) -> Navigation? {
        guard let url = URL(string: request.uri) else {
            return nil
        }
        if url.scheme?.lowercased() == "about" {
            return .stay
        }
        guard Self.isWebURL(url) else {
            return nil
        }
        switch request.target {
        case .background:
            return .openOutside(url)
        case .new:
            return .stay
        case .current:
            break
        }
        if contains(url) || Self.isSignInRequest(url) {
            return .stay
        }

        // Reynard's engine marks a link the person followed (not a redirect, not a script).
        let isFollowedLink = request.isUserInitiatedNavigation && !request.isRedirect
        switch place {
        case .window:
            return .stay
        case .newWindow:
            return isFollowedLink ? .openOutside(url) : .stay
        case .site:
            guard isFollowedLink else {
                return .stay
            }
            return contains(request.triggerUri ?? pageURL) ? .openOutside(url) : .stay
        }
    }

    static func isSignInRequest(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        return items.contains { item in
            switch item.name {
            case "client_id", "SAMLRequest":
                return true
            case "wa":
                return item.value == "wsignin1.0"
            default:
                return false
            }
        }
    }

    // MARK: - Leaving The Site

    /// Hands the URL to the system as it is: a web URL goes to the default browser's route. With MacStatusBar&Dock,
    /// SpringBoard takes a web link a site app hands on and opens it in Reynard when Reynard is installed and starts,
    /// otherwise in the default browser. SpringBoard decides because only it can see whether Reynard really started
    /// (an app that cannot start still counts as opened here). Other schemes (mailto:, tel:) go to their own apps.
    @MainActor
    func openOutside(_ url: URL) {
        // A site app must not claim the URL's scheme; if it does, never hand a link back to itself.
        guard let scheme = url.scheme, !Self.bundleClaims(scheme: scheme) else {
            Self.logLink("leaving the site: not handed on (no scheme, or this app claims it)%{public}@", "")
            return
        }
        // The host only (or the scheme for other URLs): never the path or the query.
        let shown = (Self.isWebURL(url) ? url.host : scheme) ?? ""
        Self.logLink("leaving the site: %{public}@ handed to the system", shown)
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened {
                Self.logLink("leaving the site: the system did not open %{public}@", shown)
            }
        }
    }

    private static func logLink(_ message: StaticString, _ shown: String) {
        os_log(message, log: OSLog(subsystem: "SiteMode", category: "links"), type: .default, shown as NSString)
    }

    private static func bundleClaims(scheme: String) -> Bool {
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return urlTypes.contains { urlType in
            let schemes = urlType["CFBundleURLSchemes"] as? [String] ?? []
            return schemes.contains { $0.caseInsensitiveCompare(scheme) == .orderedSame }
        }
    }

    // MARK: - Content Process Kills

    /// Reynard reloads a page whose content process was killed. A page that gets it killed at
    /// every load (WebAssembly without the signing it needs, for example) would then reload
    /// about once a second for ever. After `killLoopLimit` kills of one tab's page with less than
    /// `killLoopQuiet` between one kill and the next, site mode stops reloading it and shows the
    /// page's error, with Try Again. A sliding 30 s window missed slower loops: a heavy page
    /// killed every 16-30 s on a 2 GB iPad never had 3 kills inside one window and reloaded for
    /// ever. The count now starts again only after the page stayed alive
    /// for `killLoopQuiet`.
    static let killLoopLimit = 3
    static let killLoopQuiet: TimeInterval = 120

    /// Adds a kill at `now` to a tab's recent kills and tells whether its page may reload.
    static func reloadsAfterKill(at now: Date, recentKills: inout [Date]) -> Bool {
        if let last = recentKills.last, now.timeIntervalSince(last) >= killLoopQuiet {
            recentKills.removeAll()
        }
        recentKills.append(now)
        return recentKills.count < killLoopLimit
    }

    // MARK: - The Site Closing Itself

    /// When the site's own page calls window.close(), the engine marks that page's window
    /// closed before the app is asked: window.closed is true from then on and every message
    /// posted to the window is dropped, so a sign-in window could no longer report back. The
    /// app keeps its site, so the site opens again at its start page in a new session. A page
    /// that closes itself again within `reopenInterval` of that keeps its window, so a start
    /// page that closes itself cannot reload for ever.
    static let reopenInterval: TimeInterval = 10

    /// Tells whether the site opens again after its page closed itself at `now`, and records it.
    static func reopensAfterClose(at now: Date, lastReopen: inout Date?) -> Bool {
        if let last = lastReopen, now.timeIntervalSince(last) < reopenInterval {
            return false
        }
        lastReopen = now
        return true
    }

    // MARK: - Name

    /// Puts the app's own name in place of "Reynard" in a user-visible string. Credit lines,
    /// which name Reynard's author, keep Reynard's name.
    static func appNamed(_ text: String) -> String {
        guard let current, !text.contains("Minh Ton") else {
            return text
        }
        return text
            .replacingOccurrences(of: "Reynard Browser", with: current.appName)
            .replacingOccurrences(of: "Reynard", with: current.appName)
    }

    // MARK: - Helpers

    /// An http or https URL with a host. The same test as URLUtils.isWebURL, kept here because
    /// URLUtils belongs to the main actor and SiteMode is used from any thread.
    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    fileprivate static func defaultPort(for scheme: String) -> Int {
        return scheme == "http" ? 80 : 443
    }
}
