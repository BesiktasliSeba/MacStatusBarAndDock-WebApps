#!/bin/sh
#
# Checks site mode's memory cuts against the official engine named in engine.lock, after
# stage-engine.sh:
#   - every pref in 0-webapps.js is a name the engine knows (its XUL, greprefs.js or its defaults
#     files), so a renamed pref cannot silently do nothing;
#   - the engine's defaults folder holds only files whose names sort after 0-webapps.js:
#     Gecko reads that folder in reverse alphabetical order and the last file wins, so ours
#     is read last (mobile.js turns dom.ipc.processPrelaunch.enabled on);
#   - the Swift logic test (test-memory.sh): 0-webapps.js is SiteModeMemory's own text;
#   - the layout test (tests/layout-test.sh): check-layout.sh tells a copy that reads
#     site mode's 0-webapps.js from one that would miss it;
#   - the crash-loop breaker's logic test (test-killloop.sh);
#   - the background unloading state's logic test (test-unloadstate.sh).

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
. "$SCRIPT_DIR/engine.lock"

TIPA="${1:-$ROOT_DIR/engine/firefox/site-mode-engine/$ENGINE_ASSET}"
GRE="Payload/Reynard.app/Frameworks/GeckoView.framework/Frameworks"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
status=0
fail() {
	echo "FAIL: $*"
	status=1
}

unzip -q "$TIPA" "Payload/Reynard.app/Frameworks/XUL" "$GRE/greprefs.js" "$GRE/defaults/pref/*" -d "$WORK"

names="$(sed -nE 's/^pref\("([^"]+)", .*\);$/\1/p' "$SCRIPT_DIR/0-webapps.js")"
[ -n "$names" ] || fail "no prefs found in 0-webapps.js"
for name in $names; do
	if LC_ALL=C grep -a -F -q "\"$name\"" "$WORK/$GRE"/defaults/pref/*.js "$WORK/$GRE/greprefs.js" || LC_ALL=C grep -a -F -q "$name" "$WORK/Payload/Reynard.app/Frameworks/XUL"; then
		echo "known to the engine: $name"
	else
		fail "the engine does not know $name"
	fi
done

for file in "$WORK/$GRE"/defaults/pref/*; do
	base="$(basename "$file")"
	if [ "$(printf '%s\n%s\n' "$base" 0-webapps.js | LC_ALL=C sort | head -n 1)" != 0-webapps.js ]; then
		fail "the engine's defaults file $base sorts before 0-webapps.js: Gecko would read it after ours"
	else
		echo "read before 0-webapps.js: $base"
	fi
done

"$SCRIPT_DIR/test-memory.sh" || status=1
"$SCRIPT_DIR/tests/layout-test.sh" || status=1
"$SCRIPT_DIR/test-killloop.sh" || status=1
"$SCRIPT_DIR/test-unloadstate.sh" || status=1
exit "$status"
