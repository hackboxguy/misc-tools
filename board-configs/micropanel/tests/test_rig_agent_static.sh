#!/bin/bash
# rigd (pi-rig-agent) in the micropanel image: static contract. Runs standalone, needs no root:
#   bash board-configs/micropanel/tests/test_rig_agent_static.sh
# test_ab_layout_static.sh runs it too, so every A/B build's preflight checks it.
set -euo pipefail

board=$(cd "$(dirname "$0")/.." && pwd)
hook="$board/packages/rig-agent-hook.sh"
ab_conf="$board/ab-update.conf"
line='packages/rig-agent-hook.sh|file://${REPOBINS}/pi-rig-agent|local|/opt/rig-agent|'

fail() { echo "rig-agent contract: $*" >&2; exit 1; }

[ -x "$hook" ] || fail "hook missing or not executable: $hook"
bash -n "$hook"

# --- the hook lists, SOURCES, runtime packages ------------------------------------------
for list in hooks.txt hooks-ab.txt; do
    [ "$(grep -cFx "$line" "$board/$list")" = 1 ] || fail "$list must run the rig-agent hook once, as: $line"
    appliance=$(grep -n '^packages/micropanel-appliance-hook\.sh' "$board/$list" | cut -d: -f1 || true)
    here=$(grep -nFx "$line" "$board/$list" | cut -d: -f1)
    if [ -n "$appliance" ] && [ "$here" -gt "$appliance" ]; then fail "$list: rig-agent after the appliance hook"; fi
done
grep -Eqx 'pi-rig-agent\|https://github\.com/hackboxguy/pi-rig-agent\.git\|main"?' "$board/board.conf" \
    || fail 'board.conf SOURCES lacks pi-rig-agent (a private repo: it must be a local source)'
for deps in runtime-deps.txt runtime-deps-ab.txt; do
    for package in python3-venv v4l-utils adb polkitd argyll; do
        grep -Fqx "$package" "$board/$deps" || fail "$deps lacks $package (rigd)"
    done
done

# --- the hook: the repo's own installer, the unit enabled, nothing started ------------------
for needle in 'bash "$RA_SRC/share/install-image.sh" --prefix "$RA_PREFIX"' 'systemctl enable rigd.service' \
              'usermod -aG rigd "$APP_ACCOUNT"' 'install -d -m 0700 -o rigd -g rigd /var/lib/rigd'; do
    grep -Fq -- "$needle" "$hook" || fail "hook lacks: $needle"
done
if grep -Eq 'systemctl (start|restart|daemon-reload)|chown -R 1000' "$hook"; then
    fail 'the hook starts something or hands the prefix to the app account'
fi

# --- /data: the skeleton, the bind, the reset, not a health unit ------------------------------
grep -Fq 'new_dir -m0700 -o 880 -g 880 "$data_root/rigd"' "$board/packages/micropanel-data-skeleton.sh" \
    || fail 'the data skeleton does not create /data/rigd (880:880, 0700)'
grep -Eq '^/data/rigd /var/lib/rigd none bind,nofail,.*x-systemd\.before=rigd\.service ' \
    "$board/packages/micropanel-appliance-hook.d/fstab.binds" || fail 'fstab.binds lacks the /data/rigd bind'
sed -n 's/^AB_RESET_BEFORE=//p' "$ab_conf" | grep -Fqw rigd.service || fail 'rigd.service is not in AB_RESET_BEFORE'
# An unplugged bench tool or a wrong rig file must not roll an update back.
if grep -Eq '^AB_HEALTH_UNITS=.*rigd' "$ab_conf" || grep -rqw rigd "$board/packages/micropanel-appliance-hook.d/"*health*; then
    fail 'rigd must not be an update health unit'
fi
grep -Fq '| `rigd/` |' "$board/PERSISTENCE.md" || fail 'PERSISTENCE.md does not list /data/rigd'

# --- nothing about one bench: no addresses, serial numbers or secrets ---------------------
# The new hook, the lines this work added to the lists and to PERSISTENCE.md, the skeleton's
# and ab-update.conf's rigd lines.
public=$( { cat "$hook"
            grep -h -B8 -Fx "$line" "$board/hooks.txt" "$board/hooks-ab.txt"
            grep -h -F 'rigd' "$board/PERSISTENCE.md" "$board/ab-update.conf" "$board/packages/micropanel-data-skeleton.sh" \
                "$board/runtime-deps.txt" "$board/runtime-deps-ab.txt"
            grep -B2 -A2 -F 'rigd' "$board/runtime-deps.txt"; } )
check() {
    if grep -Eiq -- "$1" <<< "$public"; then fail "rigd's public text names $2: $(grep -Eio -- "$1" <<< "$public" | head -1)"; fi
}
check '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' 'an IPv4 address'
check '\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b' 'a MAC address'
check '\b[0-9a-f]{12,}\b' 'something like a serial number'
check 'password|secret' 'a secret'

# --- the hook refuses a source with private files (it stops before installing anything) ------
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
refused() {  # refused <name> <file to plant>
    local src="$work/$1"
    mkdir -p "$src/share" "$(dirname "$src/$2")"
    printf '#!/bin/sh\nexit 99\n' > "$src/share/install-image.sh"; chmod +x "$src/share/install-image.sh"
    : > "$src/$2"
    out=$(HOOK_LOCAL_SOURCE="$src" HOOK_INSTALL_DEST=/opt/rig-agent bash "$hook" 2>&1) && fail "hook accepted $2"
    grep -Fq 'must not reach an image' <<< "$out" || fail "hook refused $2 for another reason: $out"
}
refused assets assets/private.tar.gz
refused tarball docs/old.tar.gz
refused rigfile rig.yaml
refused rigfile-deep targets/x/rig.yaml
out=$(HOOK_LOCAL_SOURCE="$work/none" HOOK_INSTALL_DEST=/home/pi/rig-agent bash "$hook" 2>&1) && fail 'hook accepted no source'
mkdir -p "$work/ok/share"; printf '#!/bin/sh\nexit 99\n' > "$work/ok/share/install-image.sh"; chmod +x "$work/ok/share/install-image.sh"
out=$(HOOK_LOCAL_SOURCE="$work/ok" HOOK_INSTALL_DEST=/home/pi/rig-agent bash "$hook" 2>&1) && fail 'hook accepted /home/pi'
grep -Fq 'must be under /opt' <<< "$out" || fail "a prefix under /home/pi refused for another reason: $out"

echo "rig-agent static contract: ok"
