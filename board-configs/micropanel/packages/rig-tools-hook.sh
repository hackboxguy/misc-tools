#!/bin/bash
set -e

echo "======================================"
echo "  rig-tools Setup Hook"
echo "======================================"
echo ""

# rigd (the bench agent, see rig-agent-hook.sh) flashes boards by running the image's own flash
# tools. It runs as its own user and /home is closed to it (ProtectHome, and /home/pi is 0700),
# so the tools it needs are copied - not linked - to a root-owned folder outside /home:
#
#   /opt/rig-tools/rh850/bin/{rh850-tool,bluebox,rh850flash}
#   /opt/rig-tools/rh850/share/rh850-flash-tools/     (the profiles; rh850-tool finds them by itself)
#   /opt/rig-tools/fpga/bin/{openFPGALoader,fpga-ab-image.py}
#   /opt/rig-tools/fpga/share/openFPGALoader/         (the SPI-over-JTAG bridges)
#
# A rig file names these paths; nothing here knows a bench. The copies are the files the earlier
# hooks installed, so this hook must run after rh850-flash-tools, openFPGALoader and
# streamdeck-ctrl (the image checker). It starts nothing and needs no hardware. The cables' udev
# rules come with their own packages (rh850-flash-tools, pi-rig-agent).
#
# Usage in hooks.txt and hooks-ab.txt (the same line, after the streamdeck-ctrl hook):
#   packages/rig-tools-hook.sh
#
# RIG_TOOLS_ROOT (default empty) is prefixed to every path: the static test runs the hook on a
# scratch tree with it.

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

ROOT="${RIG_TOOLS_ROOT:-}"
MP="$ROOT/home/pi/micropanel"
SD="$ROOT/home/pi/streamdeck-ctrl/screens/display-control/scripts"
DEST="$ROOT/opt/rig-tools"

need() {  # need <file or directory>: fail with the hook that should have brought it
    [ -e "$1" ] || { echo "ERROR: $1 is missing ($2 must run before this hook)"; exit 1; }
}
need "$MP/bin/rh850-tool" rh850-flash-tools
need "$MP/bin/bluebox" rh850-flash-tools
need "$MP/bin/rh850flash" rh850-flash-tools
need "$MP/share/rh850-flash-tools/profiles" rh850-flash-tools
need "$MP/fpga/bin/openFPGALoader" openFPGALoader
need "$MP/fpga/share/openFPGALoader" openFPGALoader
need "$SD/fpga-ab-image.py" streamdeck-ctrl

echo "[1/2] Copying the flash tools to $DEST..."
rm -rf "$DEST"
install -d -m 0755 "$DEST/rh850/bin" "$DEST/rh850/share" "$DEST/fpga/bin" "$DEST/fpga/share"
install -m 0755 "$MP/bin/rh850-tool" "$MP/bin/bluebox" "$MP/bin/rh850flash" "$DEST/rh850/bin/"
cp -r "$MP/share/rh850-flash-tools" "$DEST/rh850/share/"
install -m 0755 "$MP/fpga/bin/openFPGALoader" "$SD/fpga-ab-image.py" "$DEST/fpga/bin/"
cp -r "$MP/fpga/share/openFPGALoader" "$DEST/fpga/share/"

# Root's, readable and runnable by all, writable by nobody else: rigd runs these as itself.
echo "[2/2] Ownership and modes..."
if [ "$(id -u)" = 0 ]; then chown -R 0:0 "$DEST"; fi
chmod -R u+rwX,go+rX,go-w "$DEST"

echo ""
echo "======================================"
echo "  rig-tools Setup Complete"
echo "======================================"
echo "Installation path: $DEST ($(du -sh "$DEST" | cut -f1))"
echo "======================================"
