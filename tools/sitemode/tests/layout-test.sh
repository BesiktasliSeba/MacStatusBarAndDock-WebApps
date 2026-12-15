#!/bin/sh
#
# Test of check-layout.sh on fake app copies in a temporary folder:
#   good-own     the engine unpacked into the copy, 0-webapps.js in its own defaults folder      -> pass
#   good-overlay engine reuse: Frameworks -> overlay, overlay files link into a shared engine,
#                a real defaults/pref folder with links to the engine's files + 0-webapps.js     -> pass
#   direct-link  Frameworks -> the shared engine itself (it has no 0-webapps.js)                 -> FAIL
#   linked-prefs overlay whose defaults/pref is a link to the shared engine's folder             -> FAIL
#   stale        0-webapps.js present but not the expected text                                  -> FAIL
#   sorts-first  a defaults file that sorts before 0-webapps.js (read after 0-webapps.js)        -> FAIL
#   purge-marker the engine's .purgecaches reachable from the copy (the official engine ships it)    -> FAIL
#   engine-write the copy's defaults folder IS the shared engine's folder (0-webapps.js put there) -> FAIL
# Exit 0 when every case gives its expected result.

set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
CHECK="$SCRIPT_DIR/../check-layout.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
status=0

printf 'pref("dom.ipc.processPrelaunch.enabled", false);\n' > "$WORK/expected.js"

# a shared engine (stand-in for an installed Reynard's Frameworks folder): no 0-webapps.js
ENGINE="$WORK/engine"
mkdir -p "$ENGINE/GeckoView.framework/Frameworks/defaults/pref" "$ENGINE/GeckoView.framework/Frameworks/modules"
: > "$ENGINE/XUL"
: > "$ENGINE/libmozglue.dylib"
: > "$ENGINE/GeckoView.framework/GeckoView"
: > "$ENGINE/GeckoView.framework/Frameworks/greprefs.js"
: > "$ENGINE/GeckoView.framework/Frameworks/defaults/pref/mobile.js"
: > "$ENGINE/GeckoView.framework/Frameworks/defaults/pref/PdfJsDefaultPrefs.js"
ENGINE_GRE="$ENGINE/GeckoView.framework/Frameworks"

# engine-reuse overlay: top-level links, a real GeckoView.framework, a real defaults/pref
make_overlay() { # <dir> <pref folder mode: real|link>
	o="$1"
	mkdir -p "$o/GeckoView.framework/Frameworks/defaults"
	ln -s "$ENGINE/XUL" "$o/XUL"
	ln -s "$ENGINE/libmozglue.dylib" "$o/libmozglue.dylib"
	: > "$o/GeckoView.framework/GeckoView"
	ln -s "$ENGINE_GRE/greprefs.js" "$o/GeckoView.framework/Frameworks/greprefs.js"
	ln -s "$ENGINE_GRE/modules" "$o/GeckoView.framework/Frameworks/modules"
	if [ "$2" = real ]; then
		mkdir "$o/GeckoView.framework/Frameworks/defaults/pref"
		ln -s "$ENGINE_GRE/defaults/pref/mobile.js" "$o/GeckoView.framework/Frameworks/defaults/pref/mobile.js"
		ln -s "$ENGINE_GRE/defaults/pref/PdfJsDefaultPrefs.js" "$o/GeckoView.framework/Frameworks/defaults/pref/PdfJsDefaultPrefs.js"
		cp "$WORK/expected.js" "$o/GeckoView.framework/Frameworks/defaults/pref/0-webapps.js"
	else
		ln -s "$ENGINE_GRE/defaults/pref" "$o/GeckoView.framework/Frameworks/defaults/pref"
	fi
}
make_app() { # <name> -> $WORK/<name>.app with an empty executable
	mkdir -p "$WORK/$1.app"
	: > "$WORK/$1.app/$1"
}

run_case() { # <name> <expect pass|fail> <app>
	out="$("$CHECK" "$3" "$WORK/expected.js" --engine "$ENGINE_GRE" 2>&1)"
	rc=$?
	if { [ "$2" = pass ] && [ "$rc" = 0 ]; } || { [ "$2" = fail ] && [ "$rc" = 1 ]; }; then
		echo "ok   $1 (expected $2): $(printf '%s\n' "$out" | tail -n 1)"
	else
		echo "FAIL $1: expected $2, check-layout.sh exit $rc"
		printf '%s\n' "$out" | sed 's/^/     /'
		status=1
	fi
}

# good-own: the engine unpacked into the copy itself
make_app own
mkdir -p "$WORK/own.app/Frameworks/GeckoView.framework/Frameworks/defaults/pref"
: > "$WORK/own.app/Frameworks/XUL"
: > "$WORK/own.app/Frameworks/GeckoView.framework/Frameworks/greprefs.js"
: > "$WORK/own.app/Frameworks/GeckoView.framework/Frameworks/defaults/pref/mobile.js"
cp "$WORK/expected.js" "$WORK/own.app/Frameworks/GeckoView.framework/Frameworks/defaults/pref/0-webapps.js"
run_case good-own pass "$WORK/own.app"

make_overlay "$WORK/overlay-good" real
make_app overlay
ln -s "$WORK/overlay-good" "$WORK/overlay.app/Frameworks"
run_case good-overlay pass "$WORK/overlay.app"

make_app direct
ln -s "$ENGINE" "$WORK/direct.app/Frameworks"
run_case direct-link fail "$WORK/direct.app"

make_overlay "$WORK/overlay-linked" link
make_app linked
ln -s "$WORK/overlay-linked" "$WORK/linked.app/Frameworks"
run_case linked-prefs fail "$WORK/linked.app"

make_overlay "$WORK/overlay-stale" real
printf 'pref("browser.sessionhistory.max_total_viewers", 2);\n' > "$WORK/overlay-stale/GeckoView.framework/Frameworks/defaults/pref/0-webapps.js"
make_app stale
ln -s "$WORK/overlay-stale" "$WORK/stale.app/Frameworks"
run_case stale fail "$WORK/stale.app"

make_overlay "$WORK/overlay-first" real
: > "$WORK/overlay-first/GeckoView.framework/Frameworks/defaults/pref/0-aaa.js"
make_app first
ln -s "$WORK/overlay-first" "$WORK/first.app/Frameworks"
run_case sorts-first fail "$WORK/first.app"

make_overlay "$WORK/overlay-purge" real
printf '\n' > "$WORK/overlay-purge/GeckoView.framework/Frameworks/.purgecaches"
make_app purge
ln -s "$WORK/overlay-purge" "$WORK/purge.app/Frameworks"
run_case purge-marker fail "$WORK/purge.app"

# engine-write: last, it changes the shared engine (as a copy writing into an installed Reynard.app would)
make_overlay "$WORK/overlay-into" link
cp "$WORK/expected.js" "$ENGINE_GRE/defaults/pref/0-webapps.js"
make_app into
ln -s "$WORK/overlay-into" "$WORK/into.app/Frameworks"
run_case engine-write fail "$WORK/into.app"

[ "$status" = 0 ] && echo "layout-test: 0 failed" || echo "layout-test: FAILED"
exit "$status"
