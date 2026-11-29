#!/bin/bash
# Run every pi-ab-update suite. The three loopback fixtures need root and skip
# themselves without it, so this is useful both as a quick check and as the
# full pre-flash gate. The update-check suite starts a local HTTP server on
# the loopback interface; nothing here reaches the network.
set -uo pipefail

engine=$(cd "$(dirname "$0")/.." && pwd)
failures=0

run() { # $1=label, rest=command
    local label=$1; shift
    printf '\n=== %s ===\n' "$label"
    if "$@"; then
        printf '    %s: PASS\n' "$label"
    else
        printf '    %s: FAIL\n' "$label" >&2
        failures=$((failures + 1))
    fi
}

run 'static contract'        sh "$engine/tests/test_ab_layout_static.sh"
# Soft gate: shellcheck finds what bash -n cannot (a `[` with no `]` parses
# fine and fails only when run). Errors only; skipped when not installed.
if command -v shellcheck >/dev/null 2>&1; then
    run 'shellcheck (errors)' shellcheck -S error -s bash \
        "$engine"/ab-system-update "$engine"/ab-update "$engine"/ab-update-check \
        "$engine"/ab-update-commit "$engine"/ab-slot-selector "$engine"/ab-factory-reset \
        "$engine"/ab-factory-reset-boot "$engine"/ab-finalize-layout.sh \
        "$engine"/ab-make-payload.sh "$engine"/ab-verify-image.sh "$engine"/ab-release-key.sh
else
    printf '\nSKIP: shellcheck is not installed (soft gate)\n'
fi
run 'handler policy'         sh "$engine/tests/test_system_update_handler_policy.sh" "$engine/ab-system-update"
run 'bundle reader'          bash "$engine/tests/test_update_bundle_reader.sh" "$engine/ab-system-update"
run 'commit policy'          sh "$engine/tests/test_update_commit_policy.sh" "$engine/ab-update-commit" "$engine/ab-update-commit.service"
run 'commit health units'    bash "$engine/tests/test_update_commit_health_units.sh" "$engine/ab-update-commit" "$engine/ab-update"
run 'commit public status'   sh "$engine/tests/test_update_commit_public_status.sh" "$engine/ab-update-commit"
run 'update check'           bash "$engine/tests/test_ota_check.sh" "$engine/ab-update-check"
run 'update cli'             bash "$engine/tests/test_update_cli.sh" "$engine/ab-update"

if [ "$(id -u)" -eq 0 ]; then
    # Loop devices are reused back to back between the fixtures; let udev
    # finish with the previous ones first (see the layout fixture below).
    command -v udevadm >/dev/null 2>&1 && udevadm settle || true
    run 'handler loopback'   bash "$engine/tests/test_system_update_handler_integration.sh" "$engine/ab-system-update"
    # These fixtures allocate loop devices back to back. Letting udev finish
    # with the ones just released costs a moment and removes the most likely
    # explanation for the layout fixture's rare failures inside a full pass.
    # Unproven as a fix - the failure has never reproduced on demand - but it
    # is free, and the fixture now reports where it died if it recurs.
    command -v udevadm >/dev/null 2>&1 && udevadm settle || true
    run 'layout loopback'    bash "$engine/tests/test_ab_layout_integration.sh"
    command -v udevadm >/dev/null 2>&1 && udevadm settle || true
    run 'root copy'          bash "$engine/tests/test_ab_root_copy.sh"
    run 'factory reset'      bash "$engine/tests/test_factory_reset.sh" \
        "$engine/ab-factory-reset" "$engine/ab-factory-reset-boot" \
        "$engine/../../board-configs/micropanel-touch/packages/micropanel-touch-data-skeleton.sh"
    # Every adopting board's skeleton must survive the same reset.
    run 'factory reset (micropanel)' bash "$engine/tests/test_factory_reset.sh" \
        "$engine/ab-factory-reset" "$engine/ab-factory-reset-boot" \
        "$engine/../../board-configs/micropanel/packages/micropanel-data-skeleton.sh"
else
    printf '\nSKIP: the three loopback fixtures need root (re-run with sudo)\n'
fi

printf '\n'
[ "$failures" -eq 0 ] || { printf 'pi-ab-update: %s SUITE(S) FAILED\n' "$failures" >&2; exit 1; }
printf 'pi-ab-update: all suites passed\n'
