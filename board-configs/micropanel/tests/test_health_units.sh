#!/bin/bash
# The update's per-video-source health rule (ab-update.conf AB_HEALTH_UNITS_CMD,
# AB_HEALTH_HOOK): micropanel-health-units and micropanel-health-hook, alone
# and through the engine's own resolver.
#
#   test_health_units.sh [path/to/fpd-bridge-mode.sh]
#
# With fpd-bridge-mode.sh (br-wrapper package/fpd-hid-bridge/src) every mode
# fixture is also read by its `get`, and the two must agree: the update must
# judge the mode the bridge acts on. Without it that comparison is skipped
# (said so), the rest runs.
set -euo pipefail

board=$(cd "$(dirname "$0")/.." && pwd)
engine=$(cd "$board/../../packages/pi-ab-update" && pwd)
units_cmd=$board/packages/micropanel-appliance-hook.d/micropanel-health-units
hook=$board/packages/micropanel-appliance-hook.d/micropanel-health-hook
mode_sh=${1:+$(realpath "$1")}
fx=$(mktemp -d)
trap 'rm -rf "$fx"' EXIT HUP INT TERM
chmod 0700 "$fx"
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1" >&2; fails=$((fails + 1)); }

PI=qt-demo-launcher.service
EXT='display-hub.service display-hub-web.service fpd-hid-bridge.service'
[ -x "$units_cmd" ] && [ -x "$hook" ] && pass 'both commands are executable in the tree' || fail 'a command is not executable'
sh -n "$units_cmd" && sh -n "$hook" || fail 'syntax'

# --- the mode: exactly fpd-bridge-mode.sh's rule --------------------------------
f=$fx/video-source
fixture() { # $1=name; sets up $f
    rm -rf "$f" "$fx/target"
    case "$1" in
        missing) ;;
        empty) : > "$f" ;;
        external) printf 'external\n' > "$f" ;;
        external-bare) printf 'external' > "$f" ;;
        external-spaced) printf '  external \n\n' > "$f" ;;
        External) printf 'External\n' > "$f" ;;
        externalx) printf 'externalx\n' > "$f" ;;
        two-words) printf 'external pi\n' > "$f" ;;
        pi) printf 'pi\n' > "$f" ;;
        binary) printf '\377\000ext\001ernal' > "$f" ;;
        directory) mkdir "$f" ;;
        symlink-external) printf 'external\n' > "$fx/target"; ln -s "$fx/target" "$f" ;;
        unreadable) printf 'external\n' > "$f"; chmod 000 "$f" ;;
    esac
}
expected_mode() {
    case "$1" in
        external|external-bare|external-spaced|symlink-external) echo external ;;
        unreadable) [ "$(id -u)" = 0 ] && echo external || echo pi ;;
        *) echo pi ;;
    esac
}
[ -n "$mode_sh" ] || printf '  SKIP the fpd-bridge-mode.sh comparison (no path given)\n'
for name in missing empty external external-bare external-spaced External externalx two-words pi binary directory symlink-external unreadable; do
    fixture "$name"
    want=$(expected_mode "$name")
    got=$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd" --mode)
    list=$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd")
    if [ "$want" = external ]; then wl=$EXT; else wl=$PI; fi
    [ "$got" = "$want" ] && [ "$list" = "$wl" ] && pass "mode '$name': $got -> $list" || fail "mode '$name': $got / $list (expected $want)"
    if [ -n "$mode_sh" ]; then
        ref=$(FPD_VIDEO_SOURCE_FILE=$f sh "$mode_sh" get 2>/dev/null)
        [ "$ref" = "$got" ] && pass "mode '$name': fpd-bridge-mode.sh get agrees ($ref)" || fail "mode '$name': fpd-bridge-mode.sh get says $ref, the health rule $got"
    fi
    chmod -R u+rwX "$fx" 2>/dev/null || true
done
[ "$(sh "$units_cmd" --all)" = "$PI $EXT" ] && pass '--all: both lists' || fail "--all: $(sh "$units_cmd" --all)"
if sh "$units_cmd" --bogus >/dev/null 2>&1; then fail 'an unknown option was accepted'; else pass 'an unknown option: exit 2'; fi

# --- the hook: the gadget bound in external mode, nothing extra in pi mode ------
g=$fx/gadget
mkdir -p "$g"
hookrun() { FPD_VIDEO_SOURCE_FILE=$f MICROPANEL_GADGET_DIR=$g sh "$hook"; }
fixture external; echo fe980000.usb > "$g/UDC"
hookrun && pass 'hook, external, UDC bound: healthy' || fail 'hook, external, UDC bound'
printf '\n' > "$g/UDC"
if hookrun; then fail 'hook, external, UDC empty: healthy'; else pass 'hook, external, UDC unbound: not healthy'; fi
rm -f "$g/UDC"
if hookrun; then fail 'hook, external, no gadget: healthy'; else pass 'hook, external, no gadget: not healthy'; fi
for name in pi missing binary; do
    fixture "$name"
    hookrun && pass "hook, mode '$name' (pi), no gadget: healthy (pi asserts nothing extra)" || fail "hook, pi mode '$name'"
done

# --- through the engine: what the commit service and the web UI are told --------
# The engine trusts only files no one but root (here: this uid) can change.
bin=$fx/bin
mkdir -m 0755 "$bin"
install -m 0755 "$units_cmd" "$bin/micropanel-health-units"
conf_line() { sed -n "s/^$1=//p" "$board/ab-update.conf"; }
fallback=$(conf_line AB_HEALTH_UNITS)
[ "$fallback" = "$PI" ] && pass 'ab-update.conf: AB_HEALTH_UNITS is still the launcher (pi mode, fallback)' || fail "AB_HEALTH_UNITS=$fallback"
[ "$(conf_line AB_HEALTH_UNITS_CMD)" = /usr/local/sbin/micropanel-health-units ] && pass 'ab-update.conf: AB_HEALTH_UNITS_CMD' || fail 'AB_HEALTH_UNITS_CMD'
[ "$(conf_line AB_HEALTH_HOOK)" = /usr/local/sbin/micropanel-health-hook ] && pass 'ab-update.conf: AB_HEALTH_HOOK' || fail 'AB_HEALTH_HOOK'
grep -Fq 'install -Dm0755 -o root -g root "$support/micropanel-health-units" /usr/local/sbin/micropanel-health-units' \
    "$board/packages/micropanel-appliance-hook.sh" && \
grep -Fq 'install -Dm0755 -o root -g root "$support/micropanel-health-hook" /usr/local/sbin/micropanel-health-hook' \
    "$board/packages/micropanel-appliance-hook.sh" && pass 'the appliance hook installs both, root 0755' || fail 'appliance hook install lines'
engine_says() {
    FPD_VIDEO_SOURCE_FILE=$f AB_UPDATE_CONFIG=/nonexistent AB_HEALTH_UNITS="$fallback" \
        AB_HEALTH_UNITS_CMD="$bin/micropanel-health-units" AB_TRUSTED_UID="$(id -u)" \
        bash "$engine/ab-update-commit" --print-health-units 2>/dev/null
}
fixture external; [ "$(engine_says)" = "$EXT" ] && pass 'engine, external: the bridge set' || fail "engine, external: $(engine_says)"
fixture pi; [ "$(engine_says)" = "$PI" ] && pass 'engine, pi: the launcher' || fail "engine, pi: $(engine_says)"
fixture binary; [ "$(engine_says)" = "$PI" ] && pass 'engine, garbled mode file: the launcher' || fail "engine, garbled: $(engine_says)"
fixture external
got=$(FPD_VIDEO_SOURCE_FILE=$f AB_UPDATE_CONFIG=/nonexistent AB_COMMIT_SCRIPT="$engine/ab-update-commit" \
      AB_HEALTH_UNITS="$fallback" AB_HEALTH_UNITS_CMD="$bin/micropanel-health-units" AB_TRUSTED_UID="$(id -u)" \
      bash "$engine/ab-update" --health-units 2>/dev/null) || true
[ "$got" = "$EXT" ] && pass 'ab-update --health-units, external: the bridge set' || fail "ab-update --health-units: '$got'"

[ "$fails" -eq 0 ] || { printf 'micropanel health units: %s FAILED\n' "$fails" >&2; exit 1; }
echo 'micropanel health units: ok'
