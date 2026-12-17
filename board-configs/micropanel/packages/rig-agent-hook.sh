#!/bin/bash
set -e

echo "======================================"
echo "  rig-agent (rigd) Setup Hook"
echo "======================================"
echo ""

# rigd: the bench agent (pi-rig-agent) - owns the debug tools attached to this Pi and lets people
# and AI agents use them through a lease, with every change audited. On an image without a rig
# file it starts, reports "no rig configured" and opens no device; it touches the WiFi only if
# the rig file asks for it.
#
# Everything about rigd itself is in pi-rig-agent's share/install-image.sh (its user with the
# fixed uid/gid 880, the venv from pinned and hashed packages, the unit, udev and polkit rules,
# rigctl). This hook checks the source, runs that installer, lets the app account use rigctl
# and enables the unit. It starts nothing and needs no hardware.
#
# Environment variables available:
# - MOUNT_POINT, IMAGE_WORK_DIR (always; this hook uses neither)
# - HOOK_GIT_REPO, HOOK_GIT_TAG, HOOK_INSTALL_DEST, HOOK_LOCAL_SOURCE: from the hook-list line
#
# The repo is private: board.conf's SOURCES clones it on the build host and the hook list passes
# it as a local source (HOOK_LOCAL_SOURCE), as for display-hub.
#
# Usage in hooks.txt and hooks-ab.txt (the same line, before the appliance hook):
#   packages/rig-agent-hook.sh|file://${REPOBINS}/pi-rig-agent|local|/opt/rig-agent|

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RA_SRC="${HOOK_LOCAL_SOURCE:-}"
case "${HOOK_GIT_REPO:-}" in file://*) [ -n "$RA_SRC" ] || RA_SRC="${HOOK_GIT_REPO#file://}" ;; esac
RA_PREFIX="${HOOK_INSTALL_DEST:-/opt/rig-agent}"
APP_ACCOUNT=pi

[ -n "$RA_SRC" ] && [ -x "$RA_SRC/share/install-image.sh" ] \
    || { echo "ERROR: no pi-rig-agent source in '$RA_SRC' (pi-rig-agent in board.conf SOURCES?)"; exit 1; }
case "$RA_PREFIX" in
    /opt/*) ;;
    *) echo "ERROR: rigd's prefix must be under /opt (its own user cannot reach /home/pi), got '$RA_PREFIX'"; exit 1 ;;
esac

echo "Running inside chroot environment"
echo "  Source: $RA_SRC (local)"
echo "  Prefix: $RA_PREFIX"
echo ""

# The image may be passed on: refuse a source that carries a bench's private files. Rig files describe
# one bench (addresses, serial numbers) and live on /data/rigd, never in the image; archives are
# never needed.
echo "[1/4] Checking the source for private files..."
private=$(cd "$RA_SRC" && find . -path ./.git -prune -o \( \
    -path '*/assets/*' -o -name assets -o -name '*.tar.gz' -o -name '*.tgz' \
    -o \( -name 'rig.yaml' -not -path './examples/*' \) \) -print | head -5)
if [ -n "$private" ]; then
    echo "ERROR: the pi-rig-agent source holds files that must not reach an image:"
    printf '  %s\n' $private
    exit 1
fi

echo "[2/4] Installing what the installer needs (no-op if present)..."
apt-get update -qq
apt-get install -y python3-venv

echo "[3/4] Installing rigd to $RA_PREFIX..."
bash "$RA_SRC/share/install-image.sh" --prefix "$RA_PREFIX"

# The app account runs rigctl: the socket is group rigd, mode 0660. polkit matches the user rigd
# only, so this gives the account no NetworkManager rights.
echo "[4/4] Group rigd for $APP_ACCOUNT, data directory, unit..."
usermod -aG rigd "$APP_ACCOUNT"
# The mount point for the /data/rigd bind (A/B) and rigd's data on the single-slot image.
install -d -m 0700 -o rigd -g rigd /var/lib/rigd
systemctl enable rigd.service

echo ""
echo "======================================"
echo "  rig-agent Setup Complete"
echo "======================================"
echo "Installation path: $RA_PREFIX ($(cat "$RA_PREFIX/share/rigd/revision"))"
echo "Service: rigd.service (enabled; no rig file: 'no rig configured')"
echo "Rig file: /var/lib/rigd/rig.yaml"
echo "======================================"
