#!/bin/bash
set -e

echo "======================================"
echo "  display-hub Setup Hook"
echo "======================================"
echo ""

# display-hub: the one user-space owner of the display-side I2C devices (FPGA 0x1D/0x1E, IOC
# 0x66 behind the 983 on /dev/i2c-1). Clients such as als-dimmer reach them through its Unix
# socket, /run/display-hub/display-hub.sock (display-hub docs/protocol.md).
#
# Environment variables available:
# - MOUNT_POINT, PI_PASSWORD, IMAGE_WORK_DIR (always)
# - HOOK_GIT_REPO, HOOK_GIT_TAG, HOOK_INSTALL_DEST: from the hook-list line
# - ALS_DIMMER_HUB_MODE: board.conf (or the build-image.sh caller's environment)
#     0 or empty (default): the hub is installed and enabled, als-dimmer stays on direct I2C.
#       The hub then serves no one and touches the bus only for requests (it never polls), so
#       it changes nothing on the display side. The hub-mode drop-in ships under
#       <prefix>/share/display-hub; `display-hub-mode.sh enable` turns hub mode on at run time
#       (in the overlay of an A/B image: until the next boot).
#     1: also install that drop-in as /etc/systemd/system/als-dimmer.service.d/20-display-hub.conf,
#       so every boot starts als-dimmer in hub mode. Needs an als-dimmer that has the hub
#       transport (its display-hub branch, commit B or later): the hook refuses otherwise,
#       because an older als-dimmer ignores the switch and would silently run direct.
#
# The repo is private. A clone inside the chroot would ask for a GitHub login, so board.conf's
# SOURCES clones it on the build host (with the invoking user's stored credentials) and the
# hook list passes it as a local source (HOOK_LOCAL_SOURCE).
#
# Usage in hooks.txt (after the als-dimmer line, which installs what HUB_MODE=1 checks):
#   packages/display-hub-hook.sh|file://${REPOBINS}/display-hub|local|/home/pi/display-hub|

# groupadd and usermod live in /usr/sbin, which the chroot's PATH does not carry.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Source and prefix from the hook-list line (the apps stamp tracks the local source directory).
# Without a local source the hook clones DH_REPO @ DH_REF; that needs a public repo or stored
# credentials, and fails instead of asking (GIT_TERMINAL_PROMPT=0).
DH_SRC="${HOOK_LOCAL_SOURCE:-}"
DH_REPO="${HOOK_GIT_REPO:-https://github.com/hackboxguy/display-hub.git}"
DH_REF="${HOOK_GIT_TAG:-main}"
case "$DH_REPO" in file://*) [ -n "$DH_SRC" ] || DH_SRC="${DH_REPO#file://}" ;; esac
DH_PREFIX="${HOOK_INSTALL_DEST:-/home/pi/display-hub}"
HUB_MODE="${ALS_DIMMER_HUB_MODE:-0}"
ALS_PREFIX=/home/pi/als-dimmer
DROPIN_DIR=/etc/systemd/system/als-dimmer.service.d
DROPIN="$DROPIN_DIR/20-display-hub.conf"

case "$HUB_MODE" in
    0|1) ;;
    *) echo "ERROR: ALS_DIMMER_HUB_MODE must be 0 or 1, got '$HUB_MODE'"; exit 1 ;;
esac

echo "Running inside chroot environment"
if [ -n "$DH_SRC" ]; then echo "  Source:   $DH_SRC (local)"; else echo "  Repo:     $DH_REPO @ $DH_REF"; fi
echo "  Prefix:   $DH_PREFIX"
echo "  als-dimmer hub mode at boot: $HUB_MODE"
echo ""

# Build dependencies (no-op if installed; purged by the main script afterwards). nlohmann-json:
# the image's nlohmann-json3-dev (runtime-deps*.txt) when present, else display-hub's vendored
# copy of the same header (DISPLAY_HUB_SYSTEM_JSON picks). No libsystemd: the hub sends its own
# READY=1.
echo "[1/5] Installing build dependencies..."
apt-get update -qq
apt-get install -y cmake g++ make git

if [ -n "$DH_SRC" ]; then
    echo "[2/5] Using the local display-hub source ($DH_SRC)..."
    [ -f "$DH_SRC/CMakeLists.txt" ] \
        || { echo "ERROR: no display-hub source in '$DH_SRC' (display-hub in board.conf SOURCES?)"; exit 1; }
    cd "$DH_SRC"
    rm -rf build
else
    echo "[2/5] Cloning display-hub ($DH_REPO @ $DH_REF)..."
    DH_SRC=/tmp/display-hub
    rm -rf "$DH_SRC"
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$DH_REF" "$DH_REPO" "$DH_SRC" \
        || { echo "ERROR: cannot clone $DH_REPO without a login (private repo: pass it as a local source)"; exit 1; }
    cd "$DH_SRC"
fi
echo "  revision: $(git -c safe.directory='*' rev-parse HEAD 2>/dev/null || echo unknown)"

# The options the rig's gate ran with (RelWithDebInfo, tests off). The unit's ExecStart and
# --config come from the prefix (systemd/display-hub.service.in).
echo "[3/5] Configuring CMake..."
cmake -S . -B build \
      -DCMAKE_INSTALL_PREFIX="$DH_PREFIX" \
      -DCMAKE_BUILD_TYPE=RelWithDebInfo \
      -DDISPLAY_HUB_BUILD_TESTS=OFF \
      > /dev/null

echo "[4/5] Building display-hub..."
cmake --build build -j"$(nproc)" > /dev/null

# Installs bin/display-hub, display-hub-ctl, display-hub-mode.sh, etc/display-hub/display-hub.json,
# lib/systemd/system/display-hub.service and share/display-hub/als-dimmer-20-display-hub.conf.
echo "[5/5] Installing display-hub to $DH_PREFIX..."
cmake --install build > /dev/null
# The socket is root:display-hub 0660 (configs/display-hub.json socket.group): pi-run clients
# (display-hub-web) reach it through the group; root clients (als-dimmer, fpd-hid-bridge) as
# before. Without the group the hub keeps root:root and logs it.
getent group display-hub >/dev/null || groupadd --system display-hub
usermod -aG display-hub pi
systemctl enable "$DH_PREFIX"/lib/systemd/system/display-hub.service

if [ "$HUB_MODE" = 1 ]; then
    echo "[5b/5] Enabling als-dimmer's hub mode at boot..."
    if [ ! -x "$ALS_PREFIX/bin/als-dimmer" ]; then
        echo "ERROR: ALS_DIMMER_HUB_MODE=1 but $ALS_PREFIX/bin/als-dimmer is not installed"
        echo "  (the als-dimmer line must come before this one in the hook list)"
        exit 1
    fi
    if ! grep -aq 'ALS_DIMMER_DISPLAY_HUB' "$ALS_PREFIX/bin/als-dimmer"; then
        echo "ERROR: ALS_DIMMER_HUB_MODE=1 but this als-dimmer has no hub transport"
        echo "  (it would ignore ALS_DIMMER_DISPLAY_HUB=1 and run direct I2C). Build als-dimmer"
        echo "  from a ref with the display-hub transport, or set ALS_DIMMER_HUB_MODE=0."
        exit 1
    fi
    # A real file next to als-dimmer-hook.sh's 10-select-config.conf, not a link into the
    # prefix: it gives als-dimmer Wants=/After=display-hub and ALS_DIMMER_DISPLAY_HUB=1.
    install -d -m 0755 "$DROPIN_DIR"
    install -m 0644 "$DH_PREFIX/share/display-hub/als-dimmer-20-display-hub.conf" "$DROPIN"
    echo "  installed $DROPIN"
else
    rm -f "$DROPIN"
fi

echo "Cleaning up build artifacts..."
cd /
rm -rf "$DH_SRC"

# NOTE: Build dependencies will be purged by main script

echo ""
echo "======================================"
echo "  display-hub Setup Complete"
echo "======================================"
echo "Installation path: $DH_PREFIX"
echo "Service: display-hub.service (enabled)"
if [ "$HUB_MODE" = 1 ]; then
    echo "als-dimmer: hub mode at boot ($DROPIN)"
else
    echo "als-dimmer: direct I2C (hub mode: $DH_PREFIX/bin/display-hub-mode.sh enable)"
fi
echo "======================================"
