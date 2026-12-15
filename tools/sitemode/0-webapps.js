// Site mode memory cuts: engine defaults.
// Written by MacStatusBar&Dock's web apps (site mode); see SiteModeMemory.swift.
// P1 no spare content process
pref("dom.ipc.processPrelaunch.enabled", false);
// P2 networking in the parent, no socket process
pref("network.process.enabled", false);
// P3 one content process for the app's site
pref("fission.webContentIsolationStrategy", 2);
pref("dom.ipc.processCount", 1);
// P4 smaller painted area around the screen
pref("apz.y_stationary_size_multiplier", "1.5");
pref("apz.y_skate_size_multiplier", "1.5");
// P5 fewer spare compositor surfaces
pref("gfx.webrender.compositor.surface-pool-size", 10);
// P6 decoded images: 128 MB at most
pref("image.mem.surfacecache.max_size_kb", 131072);
// P6 decoded images expire after 30 s
pref("image.mem.surfacecache.min_expiration_ms", 30000);
// P7 two pages kept for Back
pref("browser.sessionhistory.max_total_viewers", 2);
// P8 8 MB memory cache
pref("browser.cache.memory.capacity", 8192);
// P9 smaller canvas cache
pref("gfx.canvas.accelerated.cache-size", 64);
pref("gfx.canvas.accelerated.reserve-empty-cache", 16);
// Telemetry off
pref("toolkit.telemetry.enabled", false);
pref("datareporting.healthreport.uploadEnabled", false);
// No system add-on or add-on update traffic
pref("extensions.systemAddon.update.enabled", false);
pref("extensions.getAddons.cache.enabled", false);
pref("extensions.update.enabled", false);
