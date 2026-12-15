#!/bin/sh
#
# Mac test of site mode's shared engine host protocol, framing, peer verification, key mapping,
# snapshot persistence and session lifecycle:
#   browser/Reynard/Client/SiteMode/SiteModeMemory.swift
#   browser/Reynard/Client/SharedEngine/SharedEngineProtocol.swift
# built with tests/shared-engine-test.swift and run on macOS; then tests/wiring-test.sh (P10's
# re-checks and clear/exit wiring in host mode).
# Swift before 6.2 does not accept `nonisolated` on a type declaration, so it is stripped from
# the temporary copies compiled here.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
MEMORY_SOURCE="$ROOT_DIR/browser/Reynard/Client/SiteMode/SiteModeMemory.swift"
PROTOCOL_SOURCE="$ROOT_DIR/browser/Reynard/Client/SharedEngine/SharedEngineProtocol.swift"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

sed -E 's/^([[:space:]]*)nonisolated (enum|struct|final class|class) /\1\2 /' "$MEMORY_SOURCE" > "$WORK/SiteModeMemory.swift"
sed -E 's/^([[:space:]]*)nonisolated (enum|struct|final class|class) /\1\2 /' "$PROTOCOL_SOURCE" > "$WORK/SharedEngineProtocol.swift"
cp "$SCRIPT_DIR/tests/shared-engine-test.swift" "$WORK/main.swift"

swiftc -O -o "$WORK/shared-engine-test" \
	"$WORK/SiteModeMemory.swift" \
	"$WORK/SharedEngineProtocol.swift" \
	"$WORK/main.swift"

chmod +x "$WORK/shared-engine-test"
"$WORK/shared-engine-test"
"$SCRIPT_DIR/tests/wiring-test.sh"
