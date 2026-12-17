# Site mode

Site mode turns this app into one website's own app, for the web apps of the MacStatusBar&Dock jailbreak tweak. Each web app is a copy of the app with its own name, icon, bundle ID and data, and a `SiteMode` dictionary in its `Info.plist`. Without that dictionary the app is Reynard, unchanged.

## Info.plist keys

```xml
<key>SiteMode</key>
<dict>
    <key>StartURL</key>
    <string>https://example.com/app</string>
    <key>Scope</key>
    <array>
        <string>https://example.com/</string>
        <string>https://*.example.com/</string>
    </array>
</dict>
```

- `StartURL` (required): an http or https URL. The app opens it at every launch.
- `Scope` (optional): URL prefixes that belong to the app. A URL is in scope when its scheme, host and port match an entry and its path starts with the entry's path. `*.` before a host also matches its subdomains. Without `Scope`, the scope is the start URL's origin. The start URL's origin is always in scope.
- `BlockTrackers` (optional): `standard`, `strict` or `off`, the app's own Enhanced Tracking Protection. Without it the default is Reynard's (Standard). A value that changed since the app's last launch replaces an earlier choice made in the app's Settings; otherwise that choice wins, so the newest choice always counts.
- `KeepRunning` (optional, a boolean): the app is never unloaded while it is hidden (see Background unloading).
- `DebugPages` (optional, for test copies only): `true` adds about:memory (Command-Option-Shift-M) and about:processes (Command-Option-Shift-P) to the File menu. They open in a window over the site. A site app made for use should not have this key.

The default scope is narrow on purpose. Whoever writes the keys should usually give the site and its subdomains, for example `https://example.com/` and `https://*.example.com/` for a start URL on `www.example.com`, so that the site's own sign-in, file and media hosts stay in the app (see Known limits).

## What changes in site mode

- **No browser interface.** No address bar, toolbars, tabs, tab overview, sidebar or homepage. The page fills the window below the status bar.
- **Standalone display mode.** Pages see `display-mode: standalone`, as for an installed web app.
- **Links.**
  - Pages in scope load in the app.
  - A link the person follows from the site to another site goes to the browser. So do links opened in the background (Command-click), links from the context menu and Open in Browser. The app hands the URL to the system as it is and does not choose a browser itself.
  - With MacStatusBar&Dock, SpringBoard opens such a link in Reynard when Reynard is installed and starts (`reynard://open?url=`), otherwise in the default browser (Safari). If Reynard cannot start, the link opens in the default browser instead of being lost, and later links go straight there until SpringBoard restarts or Reynard is installed again.
  - Redirects and scripted navigations stay in the app, so sign-in flows that pass through an identity provider work. Sign-in requests (OAuth 2.0, OpenID Connect, SAML, WS-Federation) also stay.
  - Every window the site opens with `window.open()` (a sign-in window, a payment window, or a blank window it fills in) opens in the app, over the site, and keeps every page it loads.
  - A link with `target="_blank"` also opens a window first, because the engine asks for both kinds of window the same way. The window's first load decides: when it is a link the person followed to another site, the link opens in the browser and the window closes again, so the window can show for a moment.
  - A window that calls `window.close()` closes and the site shows again. The site's own page cannot close the app. When it calls `window.close()`, the engine has already marked its window closed and would drop every message posted to it, so the site opens again at its start page in a new session. A page that closes itself again within 10 seconds of that stays as it is, and so does a page whose download is still running.
  - Other URL schemes (`mailto:`, `tel:`, other apps) work as in Reynard.
- **A slim bar** appears only while a window over the site (a popup the site opened, or a tab an add-on opened) or a page outside the scope is showing. It names the page's host. Its button closes that window, or goes back to the start page.
- **Library and Settings.** The Library shows Downloads and Settings only, as a sheet (there is no sidebar on iPad either). Its links open in the browser, About links to this fork's source, and clearing open tabs returns to the start page.
- **Menus and keyboard shortcuts** are the site's: Print, Open in Browser, Copy Link, Downloads and Settings; Back, Forward and Home; Reload and zoom. Browser commands (tabs, address bar, history and bookmark lists, reader, sidebar, Find in Page, Find Selection) are removed. Link and image menus offer Open Link in Browser and Open Image in Browser, and link previews are off. Links on error pages open in the browser.
- **No reload loop.** When a page's content process is killed, Reynard reloads the page. In site mode the third kill of one page's process with less than 2 minutes between kills shows Page Stopped Working with Try Again instead.
- **The updater is off.** A site app never checks for or offers Reynard updates.
- **Its own name.** Text that would name Reynard shows the app's `CFBundleDisplayName` instead, including untitled print jobs and data exports. Credit lines that name Minh Ton keep Reynard's name. Settings call the website mode Desktop or Mobile, not Firefox.

## Memory

Each site app is one site, so site mode leaves out what a browser keeps for many tabs:

- **Engine prefs.** No spare content process; one content process for the site; a smaller painted area above and below the screen; fewer spare compositor surfaces and smaller compositor tiles; at most 64 MB of decoded images, which expire after 30 seconds; two pages kept for Back; an 8 MB memory cache; a smaller canvas cache; media decoded in the site's own content process (no separate media decoder or utility process); slower growth of the JavaScript heap; a smaller font word cache; telemetry off; no system add-on or add-on update checks (without them the engine asked Mozilla's update server for desktop system add-ons and fetched add-on details, though a web app has no add-ons). DNS over HTTPS (Reynard's own setting, with its region lookup), the connectivity checks and Remote Settings (certificate revocation, tracking protection lists) stay on. Networking runs in the app's own process without a pref: since Gecko 162 there is no separate socket process. The list is in `SiteModeMemory.swift`. It reaches the engine three ways, so it applies however the engine is installed:
  - `tools/sitemode/0-webapps.js`, for the engine's `GeckoView.framework/Frameworks/defaults/pref/` folder where the tweak unpacks the engine itself. Gecko reads that folder's files in reverse alphabetical order and the last file wins, so the name sorts before the engine's own `mobile.js`;
  - `user.js` in each of the app's profiles, written at every launch before the engine starts;
  - the same values as runtime defaults at launch, for the first launch, before the app has a profile.
  - When a site app reuses an engine installed elsewhere (its `Frameworks` a link to a folder of links), Gecko still reads its defaults from the app's own path, `<app>/Frameworks/GeckoView.framework/Frameworks/defaults/pref/`, so that folder must be a real folder in the copy's own overlay holding `0-webapps.js` (with links to the engine's other defaults files), never a link to the engine's folder and never a file written into the engine. `tools/sitemode/check-layout.sh <app>` checks a copy; `tools/sitemode/tests/layout-test.sh` tests that check.
  - The official engine ships Gecko's `.purgecaches` marker (a developer-build file) in `GeckoView.framework/Frameworks/`. Gecko reads it as "throw the startup caches away" at every start and then tries to delete it, which a site app can't do in an engine folder it does not own, so every start compiles the engine's own scripts again (about 11 MB more in the app's main process). An engine copy for site apps leaves the marker out; `check-layout.sh` fails while it is reachable from the app.
- **Memory limits per process.** Reynard lets every engine process use up to 75 % of the iPad's memory. In site mode a content process gets 1.5 GB or a quarter of the iPad's memory, whichever is less, the GPU process an eighth but at least 384 MB and at most 768 MB (a heavy page's GPU process uses up to about 300 MB), and every other engine process 256 MB. The engine's processes are app extensions, and iPadOS's RunningBoard sets an app extension's memory limit again from its own table when it takes the process into its care and when the app changes state (active, inactive, background). That table has no limit of its own for the extension type the engine uses, so the process would fall back to the large default. Site mode therefore follows each engine process's state in RunningBoard (a process monitor for that one process ID, the same updates RunningBoard sets the limit with) and reads the limit back 0, 0.25 and 1 second after every update, so a limit RunningBoard put back is set again within about a second. It also reads every limit back shortly after a process starts, after every app state change and after a memory warning, and sets it again where it differs (on an iPadOS where RunningBoard offers no monitor, these fixed times are all there is). It only touches processes that run from the app's own `PlugIns` folder; a process's monitor ends with the process, and nothing runs on a timer.
- **No Reader View**, so its extension and the process it runs in never start.
- **Pictures.** No tab pictures (there is no tab overview). The pictures that back and forward swipes show are drawn at half the display's scale, and only the 5 nearest pages on each side keep theirs.
- **A window left in the back.** When the app stays visible but not in front (another window is) for 5 minutes, the engine is asked once to free memory, the way it does when the app goes to the background. This goes through a method of the engine's app delegate (`handleForegroundTransition:`); when an engine does not have it, nothing happens.

## Background unloading

The tweak ends a web app that stayed hidden for a while (10, 20 or 30 minutes, by the iPad's memory), and hidden web apps least recently used first when iPadOS warns that memory runs short. The app's side:

- **Its state.** The app publishes a 64-bit state under the Darwin notification name `com.besiktasliseba.msbd.webapp.state.<bundle ID>` and posts `com.besiktasliseba.msbd.webapp.statechanged` after each change: when it starts, goes to the background, comes back, and when media playback or a download starts or ends. Bits 0-7 are flags (1: the state is valid, 2: hidden, 4: `KeepRunning` on, 8: media playing, 16: a download running), bits 8-31 the app's process ID, bits 32-63 the time it was hidden in seconds since 1970. `SiteModeUnloadState.swift` holds the format and `tools/sitemode/test-unloadstate.sh` tests it. An app that publishes no valid state is never unloaded.
- **Not now.** `KeepRunning`, media playing and a running download each keep the app from being unloaded. The tweak also never unloads an app with a window on screen.
- **Back where it was.** Reynard saves the page's session (address, history, scroll position and form fields) when the app leaves the front. When the app goes to the background it notes the time in its own defaults and removes the note when it comes back. A note found at launch means the previous process ended while the app was hidden, unloaded or ended by iPadOS for memory: the site's page then opens from its saved session instead of the start page. Windows the site had opened over it do not come back, and neither does what a page kept only in memory (text typed into a page that does not keep it in a form field, a live connection). The same happens when the app is quit from the App Switcher while it is hidden.
- Nothing of this runs on a timer in the app.

## Known limits

Site mode decides from what the engine reports about each load:

- The engine marks no form post. A form on the site that posts to another site when the person clicks (for example a sign-in form that posts to a single sign-on host, or a 3-D Secure "Continue" button) counts as a followed link. It opens in the browser as a plain page load (GET), without the form data. Put such hosts in `Scope`.
- The engine marks no download either. A file link on another host (a CDN, for example) counts as a followed link and downloads in the browser, not in the app. Put the host in `Scope` to keep its downloads in the app.
- A link with `target="_blank"` that goes to an address inside the scope and is then redirected to another site (a link redirector) opens in a window over the site, not in the browser. Open in Browser in the File menu sends it there.

## What a site app bundle needs

- Its own `CFBundleIdentifier`, `CFBundleDisplayName` and icons. Set both `CFBundleIcons` and `CFBundleIcons~ipad` to the site's own icon files, with no `CFBundleIconName` in either. Reynard's build has `CFBundleIconName` (Reynard's icon in the asset catalog) under both keys, and on iPad `CFBundleIcons~ipad` is the one used.
- `PlugIns/Reynard Helper.appex` with the bundle ID `<app ID>.Helper`. The folder name is fixed in the engine.
- No `CFBundleURLTypes` and no `OpenIn.appex`, so the site app never claims web links or appears in share sheets.
- No `UIRequiresFullScreen`, so the app can be used in windows.
- `UIApplicationSupportsMultipleScenes` off: a site app has one window (Reynard's own multiple windows, since 0.23, stay off in site mode).
- `UTImportedTypeDeclarations` (Firefox Add-on Package) can be removed: a site app does not install add-ons from files.
- The same entitlements as Reynard's TrollStore build, with the app's own `application-identifier`.
- On a Dopamine jailbreak, the app and its Helper signed with `jb.pmap_cs.custom_trust` set to `PMAP_CS_APP_STORE`, as TrollStore Lite signs apps. Without it they run as first-party binaries, and iPadOS 18.5 kills the Helper (`EXC_GUARD` in `thread_set_exception_ports`) when a page uses WebAssembly. The engine's own binaries can stay as the release signs them.
- When the app is removed: iPadOS keeps each Helper crash report twice, in `/var/mobile/Library/Logs/CrashReporter` and in `/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/DiagnosticReports`, named after the Helper's executable. The remover can delete the app's own reports by that name in both folders.

## Building

Site mode builds like Reynard (see Building in the README). `tools/sitemode/` also builds the app layer against the engine of an official Reynard release, without building Gecko. The source must be at that release's commit (`engine.lock`).

1. `tools/development/build-deps.sh` (idevice and ZIPFoundation), as for Reynard.
2. `tools/sitemode/stage-engine.sh` downloads the release's TrollStore package named in `engine.lock`, checks its sha256 and stages its engine and the two Gecko headers the app layer needs.
3. `tools/release/build-app.sh --no-signing` and `tools/release/create-ipa.sh --trollstore`, as for Reynard.
4. `tools/sitemode/check-build.sh` compares the result with the official package: libraries, engine symbols, entitlements and version.
5. `tools/sitemode/check-prefs.sh` checks the memory prefs against the official engine: every name known to it, `0-webapps.js` read after its own defaults files, the Mac test of `SiteModeMemory.swift` (`tools/sitemode/test-memory.sh`; `--write` writes `0-webapps.js` from the code), the engine-reuse layout test (`tools/sitemode/tests/layout-test.sh`), and the crash-loop breaker test (`tools/sitemode/test-killloop.sh`).
6. `tools/sitemode/collect-app-layer.sh` packs the app layer without the engine, with `engine-defaults/0-webapps.js`.
