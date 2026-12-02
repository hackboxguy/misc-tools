#!/bin/bash
# AB_HEALTH_UNITS_CMD: a board command names this boot's health units; anything
# about it that cannot be trusted, or a bad answer, falls back to
# AB_HEALTH_UNITS with the reason logged. Then whole candidate boots against a
# fixture systemctl: the command's list is the one the window holds the
# candidate to (restarts included), and the hook still applies.
#
#   test_update_commit_health_units.sh ab-update-commit [ab-update]
set -euo pipefail

commit_helper=$(realpath "$1")
cli=${2:+$(realpath "$2")}
fx=$(mktemp -d)
trap 'rm -rf "$fx"' EXIT HUP INT TERM
chmod 0700 "$fx"
me=$(id -u)
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1" >&2; fails=$((fails + 1)); }

# --- the resolver: ab-update-commit --print-health-units -----------------------
bin=$fx/bin
mkdir -m 0755 "$bin"
mkcmd() { # $1=name, $2=body; a command only "root" (this uid) can change
    printf '#!/bin/sh\n%s\n' "$2" > "$bin/$1"
    chmod 0755 "$bin/$1"
    printf '%s\n' "$bin/$1"
}
FALLBACK=qt-demo-launcher.service
resolve() { # $1=command path (or ''), rest=extra env; prints stdout, stderr to $fx/err
    local cmd=$1; shift
    env AB_UPDATE_CONFIG=/nonexistent AB_HEALTH_UNITS="$FALLBACK" AB_HEALTH_UNITS_CMD="$cmd" \
        AB_TRUSTED_UID="$me" "$@" /bin/bash "$commit_helper" --print-health-units 2>"$fx/err"
}
expect() { # $1=label, $2=expected stdout, $3=expected stderr fragment ('' = none), rest=resolve args
    local label=$1 want=$2 why=$3 got; shift 3
    got=$(resolve "$@") || { fail "$label: exit status $?"; return; }
    if [ "$got" != "$want" ]; then fail "$label: printed '$got', expected '$want'"; return; fi
    if [ -z "$why" ]; then
        [ ! -s "$fx/err" ] || { fail "$label: unexpected stderr: $(cat "$fx/err")"; return; }
    else
        grep -Fq "$why" "$fx/err" || { fail "$label: stderr lacks '$why': $(cat "$fx/err")"; return; }
        grep -Fq "using AB_HEALTH_UNITS ($FALLBACK)" "$fx/err" || { fail "$label: the fallback is not logged"; return; }
    fi
    pass "$label"
}

EXT='display-hub.service display-hub-web.service fpd-hid-bridge.service'
good=$(mkcmd good "echo '$EXT'")
expect 'no command: AB_HEALTH_UNITS' "$FALLBACK" '' ''
expect 'a trusted command: its list' "$EXT" '' "$good"
multi=$(mkcmd multi "printf 'a.service\\n  b.target\\tc@x.service\\n'")
expect 'blanks and newlines separate units' 'a.service b.target c@x.service' '' "$multi"
expect 'relative path: fallback' "$FALLBACK" 'not an absolute path' 'bin/good'
# A command owned by neither the trusted uid nor root. As a normal user that is this uid's own
# file with another uid trusted; as root (run-tests.sh runs as root for its loopback suites) root's
# files are always trusted, so the file itself goes to another uid.
foreign=$(mkcmd foreign "echo '$EXT'")
[ "$me" -ne 0 ] || chown 4242425 "$foreign"
expect 'owned by another uid: fallback' "$FALLBACK" 'not an absolute path to a file only root can change' "$foreign" AB_TRUSTED_UID=4242424
gw=$(mkcmd gw "echo '$EXT'"); chmod 0775 "$gw"
expect 'group-writable command: fallback' "$FALLBACK" 'only root can change' "$gw"
ow=$(mkcmd ow "echo '$EXT'"); chmod 0757 "$ow"
expect 'other-writable command: fallback' "$FALLBACK" 'only root can change' "$ow"
mkdir -m 0777 "$fx/open"; cp -p "$good" "$fx/open/cmd"
expect 'in a world-writable (not sticky) directory: fallback' "$FALLBACK" 'only root can change' "$fx/open/cmd"
mkdir -m 1777 "$fx/sticky"; cp -p "$good" "$fx/sticky/cmd"
expect 'in a sticky directory (as /tmp): trusted' "$EXT" '' "$fx/sticky/cmd"
ln -s "$good" "$bin/link"
expect 'a symlink: fallback' "$FALLBACK" 'only root can change' "$bin/link"
expect 'missing: fallback' "$FALLBACK" 'only root can change' "$bin/absent"
nx=$(mkcmd nx "echo '$EXT'"); chmod 0644 "$nx"
expect 'not executable: fallback' "$FALLBACK" 'not executable' "$nx"
bad_exit=$(mkcmd bad_exit "echo '$EXT'; exit 3")
expect 'non-zero exit: fallback' "$FALLBACK" 'exit status 3' "$bad_exit"
hang=$(mkcmd hang "sleep 30; echo '$EXT'")
t0=$(date +%s)
expect 'a hang: fallback after the timeout' "$FALLBACK" 'no answer within 1 s' "$hang" AB_HEALTH_UNITS_CMD_TIMEOUT=1
[ $(( $(date +%s) - t0 )) -le 4 ] && pass 'the hang cost at most the timeout (+kill grace)' || fail "the hang took $(( $(date +%s) - t0 )) s"
expect 'a bad timeout setting: fallback' "$FALLBACK" "timeout '0' is not 1-99 s" "$good" AB_HEALTH_UNITS_CMD_TIMEOUT=0
silent=$(mkcmd silent ':')
expect 'prints nothing: fallback' "$FALLBACK" 'printed no unit' "$silent"
junk=$(mkcmd junk "echo 'display-hub.service rm -rf'")
expect 'a word that is no unit: fallback' "$FALLBACK" "'rm' is not a unit name" "$junk"
dots=$(mkcmd dots "echo '../etc.service'")
expect 'a path-like name: fallback' "$FALLBACK" 'is not a unit name' "$dots"
# A glob in the answer must not expand to the files where the resolver runs.
touch "$fx/x.service"
star=$(mkcmd star "echo '*.service'")
got=$(cd "$fx" && resolve "$star") || true
[ "$got" = "$FALLBACK" ] && grep -Fq "'*.service' is not a unit name" "$fx/err" && pass 'a glob is not expanded' || fail "a glob: '$got' $(cat "$fx/err")"
many=$(mkcmd many "for i in \$(seq 1 17); do printf 'u%s.service ' \$i; done")
expect 'more than 16 units: fallback' "$FALLBACK" 'printed 17 units' "$many"
sixteen=$(mkcmd sixteen "for i in \$(seq 1 16); do printf 'u%s.service ' \$i; done")
expect '16 units: accepted' "$(for i in $(seq 1 16); do printf 'u%s.service ' "$i"; done | sed 's/ $//')" '' "$sixteen"
if env AB_UPDATE_CONFIG=/nonexistent AB_HEALTH_UNITS= AB_HEALTH_UNITS_CMD="$good" AB_TRUSTED_UID="$me" \
        /bin/bash "$commit_helper" --print-health-units >/dev/null 2>&1; then
    fail 'an empty AB_HEALTH_UNITS was accepted (it is the fallback)'
else
    pass 'an empty AB_HEALTH_UNITS is refused even with a command'
fi
# The command runs with no input and its stderr is not passed on.
noisy=$(mkcmd noisy "echo chatter >&2; read x && echo bad.service || echo '$EXT'")
expect 'the command gets no stdin; its stderr is dropped' "$EXT" '' "$noisy"

# --- whole candidate boots against a fixture systemctl -----------------------
state_dir=$fx/data/system
status_dir=$fx/run/status
units=$fx/units
mkdir -p "$state_dir" "$status_dir" "$units"
data_mount=$(findmnt -rn -T "$state_dir" -o TARGET)
cat > "$fx/systemctl" <<EOF
#!/bin/sh
# is-active --quiet UNIT | show --value --property=NRestarts UNIT
case "\$1" in
    is-active) [ -e "$units/\$3.active" ] ;;
    show) cat "$units/\$4.restarts" 2>/dev/null || echo 0 ;;
    *) exit 1 ;;
esac
EOF
cat > "$fx/selector" <<EOF
#!/bin/sh
case "\$1" in current-slot) echo B ;; normal-slot) echo A ;; commit) echo "commit \$2" >> "$fx/selector.log" ;; *) exit 1 ;; esac
EOF
printf '#!/bin/sh\necho reboot >> "%s"\n' "$fx/reboot.log" > "$fx/reboot"
printf '#!/bin/sh\n[ -n "$(cat %s 2>/dev/null)" ]\n' "$fx/udc" > "$fx/hook"
chmod 0755 "$fx/systemctl" "$fx/selector" "$fx/reboot" "$fx/hook"
printf '\001\000\000\000' > "$fx/tryboot"

candidate() { # $1=AB_HEALTH_UNITS_CMD; prints the helper's stdout
    printf '%s\n' state=candidate-armed candidate_slot=B version=2.71 variant=base > "$state_dir/update-state"
    chmod 0600 "$state_dir/update-state"
    rm -f "$fx/selector.log" "$fx/reboot.log" "$state_dir/update-refusal"
    env AB_UPDATE_CONFIG=/nonexistent AB_STATE_DIR="$state_dir" AB_RUNTIME_DIR="$status_dir" \
        AB_DATA_MOUNT="$data_mount" AB_SLOT_SELECTOR="$fx/selector" AB_TRYBOOT_MARKER="$fx/tryboot" \
        AB_REBOOT_COMMAND="$fx/reboot" AB_SYSTEMCTL="$fx/systemctl" AB_TRUSTED_UID="$me" \
        AB_HEALTH_UNITS="$FALLBACK" AB_HEALTH_UNITS_CMD="$1" AB_HEALTH_HOOK="$fx/hook" \
        AB_SETTLE_SECONDS=1 AB_COMMIT_WAIT_SECONDS=2 /bin/bash "$commit_helper" 2>"$fx/err"
}
set_units() { # active units (all with 0 restarts); the launcher is never active here
    rm -f "$units"/*
    for u in "$@"; do : > "$units/$u.active"; echo 0 > "$units/$u.restarts"; done
}

# External mode: the launcher is down (as it is there), the bridge set is up.
set_units display-hub.service display-hub-web.service fpd-hid-bridge.service
echo fe980000.usb > "$fx/udc"
out=$(candidate "$good")
if grep -Fqx "commit B" "$fx/selector.log" 2>/dev/null && grep -Fqx 'state=committed' "$state_dir/update-state" &&
   printf '%s\n' "$out" | grep -Fqx "[INFO] health units for this candidate: $EXT"; then
    pass 'external set healthy, launcher down: committed on the command'"'"'s list'
else
    fail "external set healthy: not committed: $out $(cat "$fx/err")"
fi
echo 1 > "$units/fpd-hid-bridge.service.restarts"
out=$(candidate "$good")
if printf '%s\n' "$out" | grep -Fq 'health unit fpd-hid-bridge.service has already restarted (1)' &&
   [ ! -e "$fx/selector.log" ] && [ "$(cat "$fx/reboot.log")" = reboot ]; then
    pass 'one bridge restart: refused, rebooted, no commit'
else
    fail "a bridge restart was not refused: $out"
fi
echo 0 > "$units/fpd-hid-bridge.service.restarts"
: > "$fx/udc"
out=$(candidate "$good")
if printf '%s\n' "$out" | grep -Fq "health hook $fx/hook failed" && [ ! -e "$fx/selector.log" ]; then
    pass 'UDC unbound (hook fails): refused'
else
    fail "an unbound UDC was not refused: $out"
fi
echo fe980000.usb > "$fx/udc"
rm -f "$units/display-hub-web.service.active"
out=$(candidate "$good")
if printf '%s\n' "$out" | grep -Fq 'health unit display-hub-web.service is not active' && [ ! -e "$fx/selector.log" ]; then
    pass 'a command-listed unit down: refused, naming it'
else
    fail "a down unit was not refused: $out"
fi
# A command that cannot be trusted: the fallback list (the launcher) applies,
# so the same external boot is refused on the launcher, and the reason says so.
set_units display-hub.service display-hub-web.service fpd-hid-bridge.service
out=$(candidate "$gw")
if printf '%s\n' "$out" | grep -Fq "health unit $FALLBACK is not active" &&
   printf '%s\n' "$out" | grep -Fqx "[INFO] health units for this candidate: $FALLBACK" &&
   grep -Fq 'using AB_HEALTH_UNITS' "$fx/err"; then
    pass 'untrusted command: held to AB_HEALTH_UNITS, fallback logged'
else
    fail "untrusted command: $out $(cat "$fx/err")"
fi
# Pi mode is today's rule: the launcher only.
set_units "$FALLBACK"
out=$(candidate '')
if grep -Fqx "commit B" "$fx/selector.log" 2>/dev/null; then
    pass 'no command, launcher healthy: committed as before'
else
    fail "pi mode: not committed: $out $(cat "$fx/err")"
fi

# --- the CLI asks the commit service ------------------------------------------
if [ -n "$cli" ]; then
    got=$(env AB_UPDATE_CONFIG=/nonexistent AB_COMMIT_SCRIPT="$commit_helper" AB_HEALTH_UNITS="$FALLBACK" \
          AB_HEALTH_UNITS_CMD="$good" AB_TRUSTED_UID="$me" /bin/bash "$cli" --health-units 2>/dev/null) || true
    [ "$got" = "$EXT" ] && pass 'ab-update --health-units: the command'"'"'s list' || fail "ab-update --health-units printed '$got'"
    got=$(env AB_UPDATE_CONFIG=/nonexistent AB_COMMIT_SCRIPT="$fx/absent" AB_HEALTH_UNITS="$FALLBACK" \
          /bin/bash "$cli" --health-units 2>/dev/null) || true
    [ "$got" = "$FALLBACK" ] && pass 'ab-update --health-units without the commit script: AB_HEALTH_UNITS' || fail "no commit script: '$got'"
fi

[ "$fails" -eq 0 ] || { printf 'update-commit-health-units: %s FAILED\n' "$fails" >&2; exit 1; }
printf '%s\n' 'update-commit-health-units: PASS'
