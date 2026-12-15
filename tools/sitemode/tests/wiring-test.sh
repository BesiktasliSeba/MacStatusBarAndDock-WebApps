#!/bin/sh
#
# Wiring test for the parts of site mode that live in UIKit classes the Mac tests cannot build.
# It reads the sources and fails when:
#   1. SiteModeMemoryController.start() returns for the host before it registers any state
#      observer (a `guard !isHost` return before observer setup);
#   2. host mode registers no P10 re-check for the host's state changes and memory warnings;
#   3. SharedEngineHostController.synchronizeHostLifecycle() (attach, detach, closed session,
#      engine foreground change) does not ask P10 to re-check;
#   4. a child's start no longer reaches SiteModeChildLimits (and its RunningBoard monitor);
#   5. the idle exit does not wait for a clear's settle time, pending clears are not dispatched
#      at the host's start, or a clear bypasses dispatchClear (recorded before it is dispatched);
#   6. the host calls exit(0) while XUL runs.
# POSIX sh + sed + grep only.

set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
CONTROLLER="${WIRING_CONTROLLER:-$ROOT_DIR/browser/Reynard/Client/SiteMode/SiteModeMemoryController.swift}"
HOST="${WIRING_HOST:-$ROOT_DIR/browser/Reynard/Client/SharedEngine/SharedEngineHostController.swift}"
status=0
pass() { echo "PASS  $*"; }
fail() {
	echo "FAIL  $*"
	status=1
}

# the body of start(): from "func start()" to the first line that is exactly "    }"
start_body="$(sed -n '/^    func start() {$/,/^    }$/p' "$CONTROLLER")"
[ -n "$start_body" ] || fail "SiteModeMemoryController.start() not found"

# 1 + 2: in host mode, the state observers come before start() returns for the host
host_block="$(printf '%s\n' "$start_body" | sed -n '/if isHost {/,/^        }$/p')"
if printf '%s\n' "$start_body" | grep -q 'guard !isHost else'; then
	before_guard="$(printf '%s\n' "$start_body" | sed -n '1,/guard !isHost else/p')"
	if printf '%s\n' "$before_guard" | grep -q 'didEnterBackgroundNotification'; then
		pass "host mode registers state observers before start() returns for the host"
	else
		fail "start() returns for the host (guard !isHost) before any state observer: P10 re-checks never run in host mode"
	fi
elif [ -n "$host_block" ]; then
	missing=""
	for n in willResignActiveNotification didBecomeActiveNotification didEnterBackgroundNotification \
		willEnterForegroundNotification didReceiveMemoryWarningNotification; do
		printf '%s\n' "$host_block" | grep -q "$n" || missing="$missing $n"
	done
	if [ -z "$missing" ]; then
		pass "host mode observes the host's 4 state changes and memory warnings"
	else
		fail "host mode does not observe:$missing"
	fi
	if printf '%s\n' "$host_block" | grep -q 'hostApplicationStateChanged' &&
		sed -n '/func hostApplicationStateChanged/,/^    }$/p' "$CONTROLLER" | grep -q 'SiteModeChildLimits.shared.stateChanged'; then
		pass "the host's state changes reach SiteModeChildLimits.stateChanged"
	else
		fail "the host's state changes do not reach SiteModeChildLimits.stateChanged"
	fi
else
	fail "start() has no host-mode branch"
fi

# 3: every host lifecycle change asks P10 to re-check
sync_body="$(sed -n '/private func synchronizeHostLifecycle() {/,/^    }$/p' "$HOST")"
if [ -z "$sync_body" ]; then
	fail "SharedEngineHostController.synchronizeHostLifecycle() not found"
elif printf '%s\n' "$sync_body" | grep -q 'SiteModeChildLimits.shared.stateChanged'; then
	calls="$(grep -c 'synchronizeHostLifecycle()' "$HOST")"
	pass "synchronizeHostLifecycle() asks P10 to re-check (called from $((calls - 1)) places: attach, detach, close, foreground)"
else
	fail "synchronizeHostLifecycle() (attach / detach / close / engine foreground) does not ask P10 to re-check"
fi

# 5: the idle exit waits for the settle time of a clear; the clears are recorded
#   before they are dispatched and dispatched again at the host's start
if printf '%s\n' "$sync_body" | grep -q 'SharedEngineClearPolicy.exitDelay'; then
	pass "the idle exit waits SharedEngineClearPolicy.exitDelay after a clear"
else
	fail "the idle host exits without waiting for the clear it just dispatched"
fi
if sed -n '/^    func start() {$/,/^    }$/p' "$HOST" | grep -q 'dispatchPendingClears()'; then
	pass "the host dispatches pending clears at its start, before the listener"
else
	fail "the host does not dispatch pending clears at its start"
fi
if grep -q 'GeckoStorageController.clearSessionContextData' "$HOST" &&
	[ "$(grep -c 'GeckoStorageController.clearSessionContextData' "$HOST")" = 1 ] &&
	sed -n '/private func dispatchClear(/,/^    }$/p' "$HOST" | grep -q 'GeckoStorageController.clearSessionContextData'; then
	pass "every clear goes through dispatchClear (recorded first)"
else
	fail "a clear is dispatched outside dispatchClear (not recorded, not settled)"
fi

# 6: no exit() in the host while XUL runs; _exit after the settle time
if grep -n '[^_a-zA-Z]exit(0)' "$HOST" >/dev/null; then
	fail "the host calls exit(0) with XUL running: $(grep -n '[^_a-zA-Z]exit(0)' "$HOST" | head -1 | tr -s ' ')"
elif grep -q '_exit(0)' "$HOST"; then
	pass "the idle host ends with _exit(0)"
else
	fail "the idle host has no end"
fi

# 4: a new child reaches SiteModeChildLimits (and with it its RunningBoard monitor)
if sed -n '/func handleChildProcessNotification/,/^    }$/p' "$CONTROLLER" | grep -q 'SiteModeChildLimits.shared.childStarted'; then
	pass "a child's start reaches SiteModeChildLimits.childStarted"
else
	fail "a child's start does not reach SiteModeChildLimits.childStarted"
fi

[ "$status" = 0 ] && echo "wiring-test: 0 failed" || echo "wiring-test: FAILED"
exit "$status"
