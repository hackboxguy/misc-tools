#!/bin/bash
# micropanel network defaults - both layouts (hooks.txt and hooks-ab.txt).
#
# What br-wrapper's network-manager-app (the launcher's Network tile) needs
# from the image, from its plan (docs/network-manager-app-plan.md, 5.4); each
# item was written into rig 1's A/B image root by hand and booted before it
# went here:
#
#  1. The system dnsmasq.service disabled and masked. It listens on port 53 on
#     every address, and NetworkManager's shared mode (the app's DHCP-server
#     mode) then fails to start its own dnsmasq ("Address already in use").
#     Nothing in the image needs it running: the OLED menu's own DHCP-server
#     mode unmasks and starts it when asked.
#  2. The no-gateway drop-in for NetworkManager's shared-mode dnsmasq: a port
#     that serves addresses announces no router and no DNS server, so clients
#     keep their own routing (ipv4.never-default alone does not do it).
#  3. WiFi on at boot, country DE (the owner's choice, 2026-10-05): NetworkManager's
#     WirelessEnabled=true, a saved rfkill state 0 for the Pi 4's WiFi radio
#     (it overrides Pi OS's rfkill_default.conf, which soft-blocks every radio
#     at boot), and the regulatory domain as a cfg80211 module option. Saved
#     WiFi networks then reconnect at boot without anyone opening the app.
#     The app reports the image default from the regdom line ("wifiboot=on"),
#     so keep that form.
#  4. The DHCP guard: br-wrapper installs its NetworkManager dispatcher script
#     (share/network-manager-app/90-net-ctl-guard, with the path of its
#     net-ctl.sh filled in); NetworkManager runs dispatcher scripts only from
#     /etc/NetworkManager/dispatcher.d, owned by root and not writable by
#     others, and pre-up ones only through pre-up.d/. A port in the app's
#     DHCP-server mode that comes up then asks the network first, and stops
#     serving if another DHCP server answers - with the app closed too.
#     br-wrapper is installed by an earlier line of the hooks list.
#  5. Reserved addresses for the clients of a serving port (the Network app's
#     Reserve, net-ctl.sh dhcp-reserve): a second drop-in names a dhcp-hostsfile,
#     /var/lib/micropanel/dhcp-reservations, which net-ctl.sh writes and the
#     port's dnsmasq re-reads on SIGHUP (a dhcp-host line in the drop-in
#     directory itself would need the port re-activated). On the A/B image
#     /var/lib/micropanel is bound from /data (fstab.binds, before
#     NetworkManager), so reservations survive reboots and updates; a factory
#     reset empties them. The file is created empty here (and on /data by the
#     data skeleton), so dnsmasq never logs that it cannot read it.
#  6. The WiFi switch kept across boots: br-wrapper installs
#     share/network-manager-app/micropanel-wifi-radio-restore.service (its
#     net-ctl.sh filled in); installed here into /etc/systemd/system and
#     enabled (wanted by NetworkManager.service, ordered before it). On the
#     A/B image, a "off" the Network app kept in /data/network/wifi-radio.state
#     becomes WirelessEnabled=false in NetworkManager's state file before
#     NetworkManager starts; no file, nothing happens (the unit's condition),
#     so section 3's "WiFi on" is the default of a new or reset device. On the
#     single-slot image there is no /data/network and the unit never runs
#     (NetworkManager keeps its own state on the writable root there).
#
# Why both layouts: on the A/B image /etc and /var are rebuilt from the image
# at every boot, so these are the device's settings for good; on the
# single-slot image they are the first-boot defaults (a later radio switch or
# an unmask persists there). The reasons hold for either.
#
# Board-specific: the rfkill state file is named after the Pi 4's WiFi device
# (platform-fe300000.mmcnr); a Pi 5 board needs its own name.
#  7. The web UI's name, http://display-diagnostics-tool.local/ (display-hub-web): avahi's
#     host name, so a PC on the same LAN segment finds the device by that name instead of
#     raspberrypi.local. A second unit on the same LAN is renamed by avahi to
#     display-diagnostics-tool-2 (and so on); on the USB-C link the plain name always
#     works, because display-hub-web answers it there itself (its mdns.py), one unit per
#     cable. IPv4 only: the web UI has no IPv6 listener, so avahi publishes no AAAA
#     records (a browser would try them first). MICROPANEL_MDNS_NAME overrides the name;
#     display-hub-web's config "names" must then name it too.
set -euo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

say() { echo "[network] $*"; }
die() { echo "[network] ERROR: $*" >&2; exit 1; }

country=${MICROPANEL_WIFI_COUNTRY:-DE}
dropin=/etc/NetworkManager/dnsmasq-shared.d/90-micropanel-no-gateway.conf
nm_state=/var/lib/NetworkManager/NetworkManager.state
rfkill_state=/var/lib/systemd/rfkill/platform-fe300000.mmcnr:wlan
regdom=/etc/modprobe.d/cfg80211-regdom.conf
guard_src=${MICROPANEL_PREFIX:-/home/pi/micropanel}/share/network-manager-app/90-net-ctl-guard
dispatcher=/etc/NetworkManager/dispatcher.d
res_dropin=/etc/NetworkManager/dnsmasq-shared.d/91-micropanel-reservations.conf
res_file=/var/lib/micropanel/dhcp-reservations
radio_unit=micropanel-wifi-radio-restore.service
radio_unit_src=${MICROPANEL_PREFIX:-/home/pi/micropanel}/share/network-manager-app/$radio_unit

mdns_name=${MICROPANEL_MDNS_NAME:-display-diagnostics-tool}
avahi_conf=/etc/avahi/avahi-daemon.conf

# --- 1. The system dnsmasq off ------------------------------------------------
systemctl disable dnsmasq.service 2>/dev/null || true
systemctl mask dnsmasq.service
[ "$(readlink /etc/systemd/system/dnsmasq.service)" = /dev/null ] || die "dnsmasq.service is not masked"
[ ! -e /etc/systemd/system/multi-user.target.wants/dnsmasq.service ] || die "dnsmasq.service is still enabled"
say "dnsmasq.service disabled and masked (it blocks NetworkManager's shared mode)"

# --- 2. Shared mode announces no gateway and no DNS -----------------------------
install -d -m0755 "$(dirname "$dropin")"
cat > "$dropin" <<'EOF'
# network-manager-app: serve addresses only - no router, no DNS server announced
dhcp-option=3
dhcp-option=6
EOF
chmod 0644 "$dropin"
for option in 'dhcp-option=3' 'dhcp-option=6'; do
    grep -qx "$option" "$dropin" || die "drop-in lacks $option: $dropin"
done
say "no-gateway drop-in installed: $dropin"

# --- 3. WiFi on at boot, country $country ------------------------------------------
install -d -m0755 "$(dirname "$nm_state")"
if [ -f "$nm_state" ]; then
    if grep -q '^WirelessEnabled=' "$nm_state"; then
        sed -i 's/^WirelessEnabled=.*/WirelessEnabled=true/' "$nm_state"
    elif grep -q '^\[main\]' "$nm_state"; then
        sed -i '/^\[main\]/a WirelessEnabled=true' "$nm_state"
    else
        printf '[main]\nWirelessEnabled=true\n' >> "$nm_state"
    fi
else
    printf '[main]\nNetworkingEnabled=true\nWirelessEnabled=true\nWWANEnabled=true\n' > "$nm_state"
fi
[ "$(grep -c '^WirelessEnabled=true$' "$nm_state")" = 1 ] || die "WirelessEnabled=true not set once in $nm_state"
install -d -m0755 "$(dirname "$rfkill_state")"
printf '0\n' > "$rfkill_state"
chmod 0644 "$rfkill_state"
install -d -m0755 "$(dirname "$regdom")"
printf '# micropanel: WiFi regulatory domain (network-manager-app plan 5.4)\noptions cfg80211 ieee80211_regdom=%s\n' \
    "$country" > "$regdom"
chmod 0644 "$regdom"
grep -qx "options cfg80211 ieee80211_regdom=$country" "$regdom" || die "regulatory domain not written: $regdom"
say "WiFi on at boot: WirelessEnabled=true, $rfkill_state = 0, cfg80211 regdom $country"

# --- 4. The DHCP guard ------------------------------------------------------------
[ -f "$guard_src" ] || die "br-wrapper's dispatcher script is missing: $guard_src (is br-wrapper installed first?)"
install -d -m0755 "$dispatcher/pre-up.d"
install -o root -g root -m0755 "$guard_src" "$dispatcher/90-net-ctl-guard"
ln -sfn ../90-net-ctl-guard "$dispatcher/pre-up.d/90-net-ctl-guard"
# shellcheck disable=SC2016 # a literal ${NET_CTL:-...} in the pattern
net_ctl=$(sed -n 's/^NET_CTL=\${NET_CTL:-\(.*\)}$/\1/p' "$dispatcher/90-net-ctl-guard")
[ -x "$net_ctl" ] || die "the dispatcher script calls $net_ctl, which is not installed"
[ "$(stat -c '%U %a' "$dispatcher/90-net-ctl-guard")" = "root 755" ] || die "the dispatcher script is not root-owned 0755"
[ "$(readlink "$dispatcher/pre-up.d/90-net-ctl-guard")" = ../90-net-ctl-guard ] || die "pre-up.d link missing"
say "DHCP guard: $dispatcher/90-net-ctl-guard (+ pre-up.d), calls $net_ctl"

# --- 5. Reserved addresses: a hostsfile dnsmasq re-reads on SIGHUP ---------------
cat > "$res_dropin" <<EOF
# network-manager-app: reserved addresses (net-ctl.sh dhcp-reserve writes the file,
# then sends SIGHUP to the serving port's dnsmasq, which re-reads it)
dhcp-hostsfile=$res_file
EOF
chmod 0644 "$res_dropin"
install -d -m0755 "$(dirname "$res_file")"
[ -e "$res_file" ] || install -m0644 /dev/null "$res_file"
grep -qx "dhcp-hostsfile=$res_file" "$res_dropin" || die "reservation drop-in is wrong: $res_dropin"
say "reservations: $res_dropin -> $res_file"

# --- 6. The WiFi switch, restored before NetworkManager ---------------------------
[ -f "$radio_unit_src" ] || die "br-wrapper's WiFi restore unit is missing: $radio_unit_src (is br-wrapper installed first?)"
install -o root -g root -m0644 "$radio_unit_src" "/etc/systemd/system/$radio_unit"
# shellcheck disable=SC2016 # the unit's own ExecStart line
radio_ctl=$(sed -n 's/^ExecStart=\(.*\) wifi-radio-restore$/\1/p' "/etc/systemd/system/$radio_unit")
[ -x "$radio_ctl" ] || die "the WiFi restore unit calls $radio_ctl, which is not installed"
systemctl enable "$radio_unit"
[ -L "/etc/systemd/system/NetworkManager.service.wants/$radio_unit" ] || die "$radio_unit is not enabled"
say "WiFi switch restore: $radio_unit (before NetworkManager), calls $radio_ctl"

# --- 7. The web UI's mDNS name ------------------------------------------------------
[[ "$mdns_name" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "MICROPANEL_MDNS_NAME is not a host name: $mdns_name"
[ -f "$avahi_conf" ] || die "avahi-daemon is not installed ($avahi_conf); it is in runtime-deps*.txt"
sed -i -E \
    -e '/^#?host-name=/d' -e '/^#?use-ipv6=/d' -e '/^#?publish-aaaa-on-ipv4=/d' \
    -e "/^\\[server\\]/a host-name=$mdns_name\\nuse-ipv6=no" \
    -e '/^\[publish\]/a publish-aaaa-on-ipv4=no' "$avahi_conf"
for line in "host-name=$mdns_name" 'use-ipv6=no' 'publish-aaaa-on-ipv4=no'; do
    [ "$(grep -cFx "$line" "$avahi_conf")" = 1 ] || die "$avahi_conf lacks '$line'"
done
say "mDNS name: $mdns_name.local (avahi host-name, IPv4 only)"
