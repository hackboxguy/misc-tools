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
headless_cmd=$board/packages/micropanel-appliance-hook.d/micropanel-headless
headless_dropin=$board/packages/micropanel-appliance-hook.d/qt-demo-launcher-headless.conf
mode_sh=${1:+$(realpath "$1")}
fx=$(mktemp -d)
trap 'rm -rf "$fx"' EXIT HUP INT TERM
chmod 0700 "$fx"
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1" >&2; fails=$((fails + 1)); }

PI=qt-demo-launcher.service
EXT='display-hub.service display-hub-web.service fpd-hid-bridge.service'
HEADLESS='display-hub.service display-hub-web.service'
# No test may read this machine's own switch.
export MICROPANEL_HEADLESS_FILE=$fx/headless MICROPANEL_HEADLESS_NO_SYSTEMCTL=1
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

# --- the headless switch: pi mode without a panel --------------------------------
# micropanel-headless and micropanel-health-units read one file with one rule;
# only "on" is on, only in pi mode, and the switch is never detected.
h=$fx/headless
[ -x "$headless_cmd" ] && sh -n "$headless_cmd" && pass 'micropanel-headless: executable, syntax' || fail 'micropanel-headless'
hfixture() { # $1=name; sets up $h
    chmod -R u+rwX "$h" 2>/dev/null || true
    rm -rf "$h" "$fx/htarget"
    case "$1" in
        missing) ;;
        empty) : > "$h" ;;
        on) printf 'on\n' > "$h" ;;
        on-bare) printf 'on' > "$h" ;;
        on-spaced) printf '  on \n\n' > "$h" ;;
        On) printf 'On\n' > "$h" ;;
        onx) printf 'onx\n' > "$h" ;;
        one) printf '1\n' > "$h" ;;
        off) printf 'off\n' > "$h" ;;
        two-words) printf 'on off\n' > "$h" ;;
        binary) printf '\377\000o\001n' > "$h" ;;
        directory) mkdir "$h" ;;
        symlink-on) printf 'on\n' > "$fx/htarget"; ln -s "$fx/htarget" "$h" ;;
        unreadable) printf 'on\n' > "$h"; chmod 000 "$h" ;;
    esac
}
expected_switch() {
    case "$1" in
        on|on-bare|on-spaced|symlink-on) echo on ;;
        unreadable) [ "$(id -u)" = 0 ] && echo on || echo off ;;
        *) echo off ;;
    esac
}
fixture pi
for name in missing empty on on-bare on-spaced On onx one off two-words binary directory symlink-on unreadable; do
    hfixture "$name"
    want=$(expected_switch "$name")
    got=$(sh "$headless_cmd" get)
    flag=$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd" --headless)
    list=$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd")
    if [ "$want" = on ]; then wl=$HEADLESS; wf=yes; else wl=$PI; wf=no; fi
    [ "$got" = "$want" ] && [ "$flag" = "$wf" ] && [ "$list" = "$wl" ] \
        && pass "switch '$name': $got -> $list" || fail "switch '$name': $got / $flag / $list (expected $want)"
    if sh "$headless_cmd" is-attended; then att=off; else att=on; fi
    [ "$att" = "$want" ] && pass "switch '$name': is-attended agrees" || fail "switch '$name': is-attended says the switch is $att"
done
hfixture on
for name in missing empty binary; do
    fixture "$name"
    [ "$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd")" = "$HEADLESS" ] && pass "switch on, video source '$name' (pi): the headless set" || fail "switch on, video source '$name'"
done
fixture external
[ "$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd")" = "$EXT" ] && [ "$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd" --headless)" = no ] \
    && pass 'switch on, external video source: the bridge set (the switch is ignored)' || fail 'switch on, external'
[ "$(FPD_VIDEO_SOURCE_FILE=$f sh "$units_cmd" --mode)" = external ] && pass 'switch on: --mode is still the video source' || fail '--mode with the switch on'
for u in $HEADLESS; do
    case " $(sh "$units_cmd" --all) " in *" $u "*) ;; *) fail "headless unit $u is not in --all (not asserted enabled)" ;; esac
done
pass 'every headless unit is in --all (asserted enabled in the image)'
# set and clear
hfixture missing
[ "$(sh "$headless_cmd" on)" = on ] && [ "$(cat "$h")" = on ] && pass 'on: written' || fail 'on'
[ "$(sh "$headless_cmd" on)" = on ] && pass 'on twice: still on' || fail 'on twice'
[ "$(sh "$headless_cmd" off)" = off ] && [ ! -e "$h" ] && pass 'off: the file is removed' || fail 'off'
[ "$(sh "$headless_cmd" off)" = off ] && pass 'off twice: still off' || fail 'off twice'
[ -z "$(ls "$fx" | grep 'headless.tmp' || true)" ] && pass 'no temporary file left' || fail 'a temporary file is left'
if sh "$headless_cmd" bogus >/dev/null 2>&1; then fail 'micropanel-headless: an unknown word was accepted'; else pass 'micropanel-headless: an unknown word: exit 2'; fi
grep -Fqx 'ExecCondition=/usr/local/sbin/micropanel-headless is-attended' "$headless_dropin" \
    && pass "the launcher's drop-in asks is-attended" || fail 'launcher drop-in'
grep -Fq 'install -Dm0755 -o root -g root "$support/micropanel-headless" /usr/local/sbin/micropanel-headless' \
    "$board/packages/micropanel-appliance-hook.sh" && \
grep -Fq '/etc/systemd/system/qt-demo-launcher.service.d/30-micropanel-headless.conf' \
    "$board/packages/micropanel-appliance-hook.sh" && pass 'the appliance hook installs the switch and the drop-in' || fail 'appliance hook: headless install lines'
hfixture missing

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
fixture pi; hfixture on
hookrun && pass 'hook, headless, no gadget: healthy (the units alone are the rule)' || fail 'hook, headless'
hfixture missing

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
fixture pi; hfixture on; [ "$(engine_says)" = "$HEADLESS" ] && pass 'engine, pi with the headless switch on: the broker and the web UI' || fail "engine, headless: $(engine_says)"
hfixture missing
fixture binary; [ "$(engine_says)" = "$PI" ] && pass 'engine, garbled mode file: the launcher' || fail "engine, garbled: $(engine_says)"
fixture external
got=$(FPD_VIDEO_SOURCE_FILE=$f AB_UPDATE_CONFIG=/nonexistent AB_COMMIT_SCRIPT="$engine/ab-update-commit" \
      AB_HEALTH_UNITS="$fallback" AB_HEALTH_UNITS_CMD="$bin/micropanel-health-units" AB_TRUSTED_UID="$(id -u)" \
      bash "$engine/ab-update" --health-units 2>/dev/null) || true
[ "$got" = "$EXT" ] && pass 'ab-update --health-units, external: the bridge set' || fail "ab-update --health-units: '$got'"

[ "$fails" -eq 0 ] || { printf 'micropanel health units: %s FAILED\n' "$fails" >&2; exit 1; }
echo 'micropanel health units: ok'
