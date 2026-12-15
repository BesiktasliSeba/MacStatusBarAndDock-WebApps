#!/bin/sh
#
# Checks that a site-mode app copy will really read site mode's defaults file.
#
#   check-layout.sh <app.app> [<expected 0-webapps.js>] [--engine <shared engine Frameworks dir>]
#
# GeckoView finds its GRE folder from the app's own path, not from where XUL really lives:
# XUL asks CFBundle for the main bundle's executable and appends
# Frameworks/GeckoView.framework/Frameworks (strings "Frameworks", "GeckoView.framework" next to
# CFBundleGetMainBundle / CFBundleCopyExecutableURL in XUL). So in an engine-reuse
# layout (<app>/Frameworks -> an overlay whose files link into an installed engine)
# Gecko reads <app>/Frameworks/GeckoView.framework/Frameworks/defaults/pref/*.js through the links,
# and the cuts only apply when THAT folder holds our 0-webapps.js. The checks:
#   1. <GRE>/defaults/pref/0-webapps.js exists (through any links) and is the expected file;
#   2. every other file in that folder sorts after 0-webapps.js (Gecko reads the folder in reverse
#      order, the last file read wins: ours must be read last);
#   3. with --engine: the pref folder is not the shared engine's own folder and the shared engine
#      holds no 0-webapps.js (a copy must never write into the engine it borrows, e.g. an installed Reynard.app);
#   4. <GRE>/greprefs.js and <app>/Frameworks/XUL exist (the engine is really reachable).
#   5. no <GRE>/.purgecaches: the official engine ships this Gecko developer-build marker, and Gecko reads it as "throw the
#      startup caches away" at every start, then tries to delete it, which a copy can't do in a folder it does not own: every
#      start compiled the engine's own scripts again (about 11 MB more in the app's main process). A copy's engine leaves it out.
# Runs on the Mac (CI, tests) and on an iPad (POSIX sh, ls / cmp / sort / sed only). Exit 0 = good.

set -u

APP=""
EXPECT=""
ENGINE=""
while [ $# -gt 0 ]; do
	case "$1" in
	--engine)
		ENGINE="${2:-}"
		shift 2
		;;
	*)
		if [ -z "$APP" ]; then APP="$1"; else EXPECT="$1"; fi
		shift
		;;
	esac
done
[ -n "$APP" ] || {
	echo "usage: check-layout.sh <app.app> [<expected 0-webapps.js>] [--engine <dir>]"
	exit 2
}
if [ -z "$EXPECT" ]; then
	EXPECT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/0-webapps.js"
fi

status=0
fail() {
	echo "FAIL: $*"
	status=1
}
physical() { (CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P); }

GRE="$APP/Frameworks/GeckoView.framework/Frameworks"
PREF="$GRE/defaults/pref"

if [ ! -f "$APP/Frameworks/XUL" ]; then fail "no XUL at $APP/Frameworks/XUL"; fi
if [ ! -f "$GRE/greprefs.js" ]; then fail "no greprefs.js in $GRE: the engine is not reachable from the app's path"; fi
if [ -e "$GRE/.purgecaches" ]; then fail "$GRE/.purgecaches is there: Gecko would throw its startup caches away at every start"; fi

if [ ! -d "$PREF" ]; then
	fail "no defaults folder $PREF"
elif [ ! -f "$PREF/0-webapps.js" ]; then
	fail "Gecko reads $PREF and it holds no 0-webapps.js: the copy would run without site mode's cuts"
elif [ ! -f "$EXPECT" ]; then
	fail "the expected file $EXPECT is missing"
elif ! cmp -s "$PREF/0-webapps.js" "$EXPECT"; then
	fail "$PREF/0-webapps.js is not the expected file $EXPECT"
else
	echo "read by Gecko: $PREF/0-webapps.js (the expected file)"
fi

if [ -d "$PREF" ]; then
	for file in "$PREF"/*; do
		[ -e "$file" ] || continue
		base="$(basename "$file")"
		[ "$base" = 0-webapps.js ] && continue
		if [ "$(printf '%s\n%s\n' "$base" 0-webapps.js | LC_ALL=C sort | sed -n 1p)" != 0-webapps.js ]; then
			fail "$base sorts before 0-webapps.js: Gecko would read it after ours"
		fi
	done
fi

if [ -n "$ENGINE" ]; then
	enginePref="$(physical "$ENGINE/defaults/pref")"
	ourPref="$(physical "$PREF")"
	if [ -n "$enginePref" ] && [ "$enginePref" = "$ourPref" ]; then
		fail "the copy's defaults folder IS the shared engine's folder $enginePref: a copy must not write into the engine it borrows"
	fi
	if [ -e "$ENGINE/defaults/pref/0-webapps.js" ]; then
		fail "the shared engine $ENGINE holds a 0-webapps.js: only copies' own overlays may hold it"
	fi
fi

[ "$status" = 0 ] && echo "layout OK: $APP"
exit "$status"
