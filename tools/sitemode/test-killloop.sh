#!/bin/sh
#
# Mac test of site mode's crash-loop breaker: the "Content Process Kills" part of
# browser/Reynard/Client/SiteMode/SiteMode.swift (from its MARK line to the next MARK line),
# put in an `enum SiteMode` of its own and built with tests/killloop-test.swift.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
SOURCE="$ROOT_DIR/browser/Reynard/Client/SiteMode/SiteMode.swift"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
{
	echo "import Foundation"
	echo "enum SiteMode {"
	awk '/MARK: - Content Process Kills/ { on = 1; next } on && /MARK: - / { exit } on { print }' "$SOURCE"
	echo "}"
} > "$WORK/SiteModeKills.swift"
grep -q "func reloadsAfterKill" "$WORK/SiteModeKills.swift" || { echo "test-killloop: reloadsAfterKill not found in $SOURCE"; exit 1; }
cp "$SCRIPT_DIR/tests/killloop-test.swift" "$WORK/main.swift"
swiftc -O -o "$WORK/killloop-test" "$WORK/SiteModeKills.swift" "$WORK/main.swift"
"$WORK/killloop-test"
