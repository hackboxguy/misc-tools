# micropanel persistence contract (A/B images)

This applies to the opt-in A/B image (`--layout=ab`) only. The default
single-slot 8 GB image has a writable root and none of this.

An A/B micropanel is an overlay-root appliance: the root filesystem
(`MP_ROOT_A`/`MP_ROOT_B`, mounted read-only under a tmpfs overlay by
`overlayroot=tmpfs:recurse=0`) and the boot filesystem (`MP_BOOT_A`, mounted
`ro`) are disposable, and every update replaces the inactive slot wholesale.
`/data` (label `MICROPANEL_DATA`, p8) is the only durable local write target.
This document is the inventory of every stateful path the image knows about.

Mechanisms, in one place:

- **Data skeleton** `packages/micropanel-data-skeleton.sh` creates the `/data`
  layout below. The image finalizer runs it on first flash; the factory reset
  runs the same script (`/usr/local/sbin/ab-data-skeleton`) after the wipe;
  and `micropanel-data-skeleton.service` runs it at every boot (after
  `data.mount` and `ab-factory-reset.service`, before every bind below and the
  restore units; only when `/data` is mounted), so a reset device, a freshly
  flashed one and one updated in place cannot drift: an A/B update brings the
  `/data` paths its image adds. The script is additive - it creates what is
  missing and never touches a path that exists (its content, owner or mode);
  the only re-chown is the disp-settings restore's, below. Seeds come from the
  image: `$AB_SEED_ROOT` (the authored root) at finalize time,
  `/media/root-ro` (the read-only lower root) at reset time, and only into an
  empty destination.
- **Bind mounts** are listed in `packages/micropanel-appliance-hook.d/fstab.binds`
  and appended to `/etc/fstab` by the appliance hook. Each is
  `nofail`, requires `data.mount`, runs after `ab-factory-reset.service` and
  `micropanel-data-skeleton.service` (its source exists) and before its
  consumer; every consumer is in `ab-update.conf`
  `AB_RESET_BEFORE`. If `/data` fails to mount the paths fall back to the
  (empty, volatile) lower-root directories - the device boots, forgetfully.
- **Restore units** copy durable identity, and a durable setting a system
  service owns (the WiFi switch), into the volatile root early in boot.
- **User settings** follow one rule (owner, 2026-10-07): anything a user sets
  on the panel stays set across reboots, power cycles and updates, and only a
  factory reset forgets it. The owning component writes the choice to a small
  file on `/data` the moment it changes (one value per file, whole or not at
  all) and applies it at the right moment; no file means the image's default.
  The inventory is the section "User settings and where they live" below.

## Durable state on `/data`

| `/data` path | Owner / mode | Reaches the system as | Writer and purpose | Seed / reset |
| --- | --- | --- | --- | --- |
| `micropanel/` | pi, `0755` | micropanel's `persistent_data.file_path` is `/data/micropanel/settings.json`; `/home/pi/micropanel/settings.json` is a symlink to it for readers | micropanel daemon: brightness and other settings. It saves by writing `settings.json.tmp` beside the file and renaming, so the configured path itself must be on `/data` (a symlink would be replaced by the rename; a file bind mount refuses it) | Seeded from `share/micropanel/settings.json.default` if the image ships one (today it does not; micropanel starts from defaults) |
| `micropanel-system/` | root, `0700` | - | Update state (`AB_STATE_DIR`: `update-state`, the factory-reset marker) and `machine-id` | Wiped by a reset (a reset device looks freshly flashed) |
| `micropanel-system/machine-id` | root; file `0444` | copied to `/etc/machine-id` and `/var/lib/dbus/machine-id` by `micropanel-machine-id.service` (sysinit, before D-Bus and journal flush; restarts journald) | One identity per flashed device, captured from systemd's random first-boot ID | New identity after a reset |
| `micropanel-system/ssh-host-keys/` | root, `0700` | copied into `/etc/ssh` by `micropanel-ssh-host-keys.service` before `ssh.service` | Host keys, created once; `regenerate_ssh_host_keys` and `sshd-keygen` are masked | New keys after a reset |
| `micropanel-system/var-lib-micropanel/` | root, `0755` | bind → `/var/lib/micropanel` (before `dip-switch-resolution.service` and `NetworkManager.service`) | `dip-reboot-pending`: the DIP-switch service's reboot-loop guard. It must survive the reboot it triggers, or a persistent mismatch reboots forever. `dhcp-reservations` (`0644`, dnsmasq reads it as nobody): the Network app's reserved addresses (`net-ctl.sh dhcp-reserve`), `MAC,ip` lines for every serving port, named by the image's `/etc/NetworkManager/dnsmasq-shared.d/91-micropanel-reservations.conf` (`dhcp-hostsfile=`) and re-read by a port's dnsmasq on SIGHUP | `dhcp-reservations` created empty; a reset empties both (no reservations) |
| `disp-settings/` | pi, `0755` (the restore unit chowns it every boot) | bind → `/var/lib/disp-settings` (before `disp-settings-dual-display-restore.service`) | `dual-display-mode.json`, restored at boot | Empty |
| `micropanel-system/var-lib-micropanel/display-hub-web/` | pi, `0700` | `/var/lib/micropanel/display-hub-web` (inside the bind above; created by `display-hub-web.service`'s `StateDirectory=`, which `RequiresMountsFor=/var/lib/micropanel`) | display-hub-web (runs as pi): `display-hub-web.conf`, the web UI's password hash (PBKDF2), written atomically (temp file and rename, `0600`) by the System page's password change | Absent: the default password. A reset wipes it with `micropanel-system/`; an image update keeps it |
| `kodi/` | pi, `0755` | bind → `/home/pi/.kodi` (before `micropanel.service`) | kodi user data: database, add-ons, settings, thumbnails and caches | Seeded from the image's authored `/home/pi/.kodi` (the add-ons hook builds it), owned by pi; re-seeded by a reset |
| `disptool-results/` | pi, `0755` | bind → `/home/pi/micropanel/share/disptool/display-test-framework/results` (before `micropanel.service`) | disptool test framework measurement runs | Empty |
| `test-reports/` | pi, `0755` | bind → `/home/pi/test-reports` (before `qt-demo-launcher.service`) | the launcher's display-analysis reports (Analyze Color Gamut, Local Dimming APL): report PNGs, per suite and combined, and each run's measurement data. File names start with the display IOC's short chip serial | Empty |
| `display-profiles/` | pi, `0755` | bind → `/home/pi/display-profiles` (before `qt-demo-launcher.service`) | the launcher's HDR Display Profile flow (Calibration Tools → HDR Display Profile): `<serial>_profile-<date>-<time>.png` cards and their `-data` folders (the profile JSON, the measurement session) | Empty |
| `micropanel-system/debug/` | root, `0700` | - | Bench forensics (`micropanel-debug-journal.service`; in release images too, and inert there unless the `micropanel.debug-journal=1` cmdline token or a `debug/enabled` marker is present): per boot `boot-<NNNN>-<boot-id>` (NNNN a counter kept in the directory - no RTC) with a `.start` snapshot, a `.late` timing at 90 s, unbuffered `.dmesg` and `.journal` mirrors and a 5 s `.sample` line (load, dirty/writeback memory, SD requests in flight, update progress; PSI only with `psi=1` on the cmdline); 20 MiB each, newest 5 boots. ext4's 5 s commit bounds what a reset loses | Created on first use; a reset wipes it |
| `system-manager/` and `system-manager/logs/` | pi, `0755` | - | System Manager (br-wrapper): the logs of its sections, the `last-install` record, `acknowledged-fallback` | Empty; a reset empties them (logs are not device state) |
| `als-dimmer/` | root, `0755` | every installed als-dimmer config's `control.state_file` is `/data/als-dimmer/<name>` (the appliance hook rewrites the shipped `/tmp` and `/home/pi` paths; the file name is kept, e.g. `state.json`, `als-dimmer-pwm-state.json`) | als-dimmer daemon (root): operating mode (AUTO/MANUAL), manual brightness, offset, the S4 privacy-light level, the FPGA privacy-film switch. Saved on every change from the client/UI and at shutdown | Empty: a new or reset device starts in AUTO (ambient-light) mode |
| `network/` | root, `0755` | read by `micropanel-wifi-radio-restore.service` (before NetworkManager) | `wifi-radio.state` (`on`/`off`): the Network app's WiFi switch, written by `net-ctl.sh wifi-radio` (root). A kept `off` becomes `WirelessEnabled=false` in NetworkManager's state file before it starts | Empty: WiFi on (the image's default) |
| `system-settings/` | pi, `0755` | bind → `/home/pi/system-settings` (before `als-dimmer.service`) | The Calibration Tools' results (disp-tester's children, as pi): `white-point-calibration.json` (White Point Matching), which als-dimmer writes into the FPGA's white-point registers at every start, and the wp-cal profiles | Empty: no white point replayed |
| `als-dimmer-calibrations/` | root, `0755` | bind → `/home/pi/als-dimmer/etc/als-dimmer/calibrations` (before `als-dimmer.service`) | als-dimmer's brightness-to-nits tables (`*.csv`); Brightness Calibration's sweep replaces the panel's table (as root) and restarts als-dimmer | Seeded from the image file by file: every table the device lacks is copied in (an update brings new tables), a table the device has - a sweep's measurement - is never overwritten. A reset re-seeds them all |
| `als-dimmer-calibrations/measured/` | root, `0755` | inside the bind above | Measured tables (display-hub-web calibration-plan.md decision C6): the web page's calibration sweep writes `measured/<table name>`, and als-dimmer loads it instead of the reference table of the same name. Deleting it reverts to the reference table | Never seeded. **Kept by a factory reset** (`AB_RESET_KEEP` in ab-update.conf): it describes this panel, not the user's choices |
| `cluster/` | pi, `0755` | read directly: `can-proxyd.env` by `can-proxy-links.service` and `can-proxyd.service`, `car-can-emulator.env` by `car-can-emulator.service` (each through a `50-data-env.conf` drop-in, `EnvironmentFile=-/data/cluster/…` after the image's file, `After=`/`Wants=data.mount`), `qt-cluster-demo.env` by the launcher's `cluster-v2.sh` (after the image's file) | The operator, over SSH: Cluster Demo V2's overrides - the proxy's plugin and vehicle interface (a real car), the emulator's car, the cluster's `CLUSTER_ARGS`/`EXTRA_ARGS`. Only the keys that differ; the later file wins. Board switch `CLUSTER_DATA_ENV=1`. Also `dms-video-view.state` (`on`/`off`/`none`: the DMS panel on, without its camera box, or off): the cluster's DMS button, written by the app (`--dms-video-view-state=`) and read back by `cluster-v2.sh` at the next start; `map-backdrop.state` (`on`/`off`), the MAP button's, the same way (`--map-backdrop-state=`); `telltale-min-dark-level.state` and `info-bar.state`, the T and B buttons', likewise; `classic-telltale-min-dark-level.state` and `classic-info-bar.state`, the original Cluster Demo's T and B (its `cluster-launcher.sh`); `fpga-ldpc-state.json`, the last LD/PC choice, written by every app with LD/PC buttons (both clusters, Display Settings, the gallery, the pattern generator; one shared `FpgaController`) and written into the FPGA by each when it starts - the FPGA forgets LD/PC at power loss | Empty: the image's defaults (bench emulator). A reset empties it |
| `qvue-warp/` | pi, `0755` | read directly by `qvue-warpd` (br-wrapper; runs as pi) | 3x QVue realtime warp: `warp.conf` (the warp on/off setting, written by `qvue-warpctl on/off/toggle`, the Stream Deck Warp key or the launcher's port 8081 `warp` command; a layer over the image's `share/qvue-warp/warp.conf`) and `trim.json` (the fine tuning, written by `save`; the factory calibration in the image is never changed). Both written atomically (temp file and rename). `qvue-warpd.service` also creates the directory (`ExecStartPre`) when missing | Empty: the image's defaults (warp on), no trim. A reset empties it |
| `rigd/` | rigd (uid 880), `0700` | bind → `/var/lib/rigd` (before `rigd.service`, which `RequiresMountsFor=/var/lib/rigd` and makes rigd its owner through `StateDirectory=`) | rigd, the bench agent (runs as rigd): `rig.yaml`, the bench's rig file, written by its operator; console history, notebook, leases and jobs, paired sockets (their keys in a `0600` file) and the audit log of every change. The uid is fixed because this outlives the image | Empty: rigd reports "no rig configured" and opens nothing. A reset empties it, the pairing keys included: afterwards the rig file must be put back and the sockets paired again |
| `NetworkManager/system-connections/` | root, `0700` | bind → `/etc/NetworkManager/system-connections` (the engine's own line) | NetworkManager keyfiles: the Network menu's DHCP/static profiles, WiFi | The image's shipped profiles; re-seeded by a reset (`AB_RESET_SEED`) |

`host-key` and DIP-guard directories live under the root-only
`micropanel-system/`, not under the pi-owned `micropanel/`, so the pi account
cannot rename them away.

## User settings and where they live

Everything a user can change from the panel, in the apps the launcher starts
(inventory 2026-10-07). "Kept" is the A/B image; "No file" is what a new or
factory-reset device does.

| Setting | Set where | Kept in | Applied | No file |
| --- | --- | --- | --- | --- |
| WiFi switch | Network app (`net-ctl.sh wifi-radio`) | `/data/network/wifi-radio.state` | `micropanel-wifi-radio-restore.service`, before NetworkManager | WiFi on |
| Saved WiFi networks, auto-connect per network | Network app | NetworkManager keyfiles (`/data/NetworkManager` bind) | NetworkManager | the image's profiles |
| Wired port mode, addresses, DHCP server | Network app, OLED menu | NetworkManager keyfiles (bind) | NetworkManager | DHCP client |
| DHCP reservations | Network app | `/var/lib/micropanel/dhcp-reservations` (bind) | the port's dnsmasq | none |
| WiFi country | the image (`wifi-radio --on` sets DE if none) | image | cfg80211 option | DE |
| Brightness, adaptive (auto/manual) | Display Settings, als-dimmer | `/data/als-dimmer/<state file>` | als-dimmer at start | auto |
| Privacy light level (S4 display, 0-100 %) | Display Settings (Privacy light slider), als-dimmer | `privacy_level` in `/data/als-dimmer/<state file>` | als-dimmer, when it finds the light (IOC `0x66` `0x0202`), and every 5 s after (the IOC forgets it at reset) | 0 % |
| Privacy film on/off (FPGA images that drive it: 12.3" NQ5 v0x8B+, 14.6" EJ scan v0x8C+, 14.6" direct v0x8D+; OTA slot) | Display Settings (Privacy tile), als-dimmer | `privacy_mode` in `/data/als-dimmer/<state file>` | als-dimmer, when it finds a supported image (FPGA `0x1E` page-0 `0x34` bit 0), and every 5 s after (the FPGA powers up OFF) | off |
| Dual-display brightness mode | Display Settings | `/var/lib/disp-settings` (bind) | `disp-settings-dual-display-restore.service` | off |
| LD / PC (local dimming, pixel compensation) | both clusters, Display Settings, gallery (Photo Gallery, Test Pictures, Reports), Pattern Generator | `/data/cluster/fpga-ldpc-state.json` (one file, one `FpgaController` in every app; `/tmp` where `/data/cluster` is absent: the stand-alone board) | by each app when it finds the FPGA (start, or the FPGA back after it stopped answering); the FPGA forgets at power loss. On the new FPGA (`0x1E`) the saved choice is written at start and the registers' readback is shown afterwards | the FPGA's power-on default (both on); nothing written |
| DMS panel (on / camera off / off) | Cluster V2 | `/data/cluster/dms-video-view.state` | `cluster-v2.sh` → `--dms-video-view=` | on |
| Map on/off | Cluster V2 | `/data/cluster/map-backdrop.state` | `cluster-v2.sh` → `--map-backdrop=` | the env's choice (on) |
| T (telltale ghost) | Cluster V2 | `/data/cluster/telltale-min-dark-level.state` | `cluster-v2.sh` → `--telltale-min-dark-level=` | off (proxy source) |
| B (info bar) | Cluster V2 | `/data/cluster/info-bar.state` | `cluster-v2.sh` → `--info-bar=` | on |
| T, B | original Cluster Demo | `/data/cluster/classic-*.state` | `cluster-launcher.sh` → the same options | on, on |
| Theme | Cluster V2 tiles | the tile itself | - | - |
| Proxy, emulator, cluster overrides | SSH | `/data/cluster/*.env` | the units, `cluster-v2.sh` | the image's |
| White point calibration | Calibration Tools: White Point Matching | `/home/pi/system-settings/white-point-calibration.json` (`/data/system-settings` bind) | als-dimmer writes it into the FPGA at start | none replayed |
| Brightness calibration table | Calibration Tools: Brightness Calibration | `/home/pi/als-dimmer/etc/als-dimmer/calibrations/` (`/data/als-dimmer-calibrations` bind, seeded from the image) | als-dimmer at start | the image's reference tables |
| Kodi settings, library, add-ons | Media Player | `/home/pi/.kodi` (`/data/kodi` bind) | Kodi | the image's profile |
| USB Media playlist, autostart | USB Media | the USB stick (`micropanel-playlist.json`) | at play / boot from the stick | - |
| 3x QVue warp on/off, fine tuning (trim) | Stream Deck (Warp, Warp Tune page), `qvue-warpctl`, launcher port 8081 `warp` | `/data/qvue-warp/warp.conf`, `/data/qvue-warp/trim.json` | `qvue-warpd` at start | warp on, no trim |
| System Manager: an acknowledged fallback | System Manager | `/data/system-manager/` | the app | not acknowledged |

Not kept, on purpose: the Network app's ping/iperf options (a test's
parameters), the pattern generator's current pattern and its
"Full-/Current-Brightness" option (each run of a test starts from its
defaults), the gallery's slideshow pause, zoom and current picture, USB
Media's "cancel autostart" (this boot only, by its wording), and Display
Settings' vision-booster tile (not available in the UI).
Measurement data (`test-reports`, `display-profiles`, `disptool-results`, the profiling
recordings in `/home/pi/test-data`) is not a setting.

## Device-owned boot configuration

| Path | Owner | Writer | Survives |
| --- | --- | --- | --- |
| `MP_BOOT_A:/micropanel-display.txt` | root (vfat) | `pi-config-txt.sh --type=` (DIP-switch service, OLED HDMI Timing, streamdeck-ctrl, anything passing `--input=/boot/firmware/config.txt`) | reboots, updates, commits; **not** a reflash |
| `MP_BOOT_A:/micropanel-display.txt.bak` | root | the same, one rolling copy | as above |
| `video=HDMI-A-1:…` in `MP_BOOT_A:/{,A/,B/}cmdline.txt` | root | the same (`pi-config-txt.sh --type=`), and `--apply-derived` every boot; `ab-system-update` carries it into the candidate slot | reboots, updates, commits; **not** a reflash |

The display type (type marker, timings, touch overlay) is the one piece of
state on the boot partition. `config.txt` there is the slot selector's
(release-owned, rewritten on every arm and commit) and includes
`micropanel-display.txt`; `/etc/default/micropanel`
(`MICROPANEL_BOOT_CONFIG=/boot/firmware/micropanel-display.txt`) is what makes
`pi-config-txt.sh` read and write that file instead of `config.txt`. The boot
partition is mounted `ro`; `pi-config-txt.sh` remounts it for the write.

One display setting cannot live in `micropanel-display.txt`: the depth of the
kernel's fbdev (`/dev/fb0`, which the Qt apps draw on through linuxfb) is a
kernel command-line option. For the 3x QVue, `pi-config-txt.sh` puts
`video=HDMI-A-1:4500x298-32@60` (a 32 bpp fb0 instead of RGB565) into every
`cmdline.txt` on the boot partition, and every other type takes it out.
A slot's `cmdline.txt` is otherwise release-owned, so the update path keeps it
device-owned: `ab-make-payload.sh` strips every `video=` from the release
template, and `ab-system-update` copies the running slot's `video=` tokens into
the candidate's. `--apply-derived` restores a missing token at boot (for the next
boot; it never reboots, a trial boot must not be rebooted).

`micropanel-display-derive.service` regenerates, every boot and before the
DIP-switch service, micropanel, als-dimmer and the launcher start, what the
type implies in the volatile root - `/etc/modprobe.d/hh983.conf`,
`/etc/modules-load.d/custom-drivers.conf`,
`/etc/modprobe.d/blacklist-himax-mmi.conf`, the als-dimmer config link - and
(re)loads the display drivers to match. A factory reset does not touch the
display file (it is not on `/data`).

## Intentionally volatile

- The root overlay: everything under `/` not listed above, including `/etc`
  (other than the NetworkManager bind), `/var`, `/home/pi` (other than the
  binds and the settings path). `/etc/machine-id`, `/var/lib/dbus/machine-id`
  and `/etc/ssh` host keys are restored copies of `/data` state.
- `/etc/modprobe.d/hh983.conf`, `/etc/modules-load.d/custom-drivers.conf`,
  `/etc/modprobe.d/blacklist-himax-mmi.conf`: derived from the display type;
  regenerated every boot by `micropanel-display-derive.service`.
- `/tmp/micropanel.log` (the System → Transfer Logs feature copies it to USB),
  FPGA/RH850/Vivado flash logs, hdmi-patch state, ping output, `/run/als-dimmer`
  and the als-dimmer socket: per-boot diagnostics and scratch.
- NetworkManager's `WirelessEnabled` (`/var/lib/NetworkManager/NetworkManager.state`),
  the saved rfkill state (`/var/lib/systemd/rfkill/`) and the cfg80211 regdom
  option (`/etc/modprobe.d/cfg80211-regdom.conf`) come from the image
  (`packages/micropanel-network-hook.sh`: WiFi on, country DE) at every boot.
  The user's switch is not lost with them: the Network app's choice is kept in
  `/data/network/wifi-radio.state` and a kept `off` is put back into
  `NetworkManager.state` before NetworkManager starts
  (`micropanel-wifi-radio-restore.service`). A switch made with `nmcli radio
  wifi off` directly (not through `net-ctl.sh`) still lasts only until the next
  boot. The WiFi *profiles* (saved networks and their keys) persist through the
  NetworkManager bind above, so a saved network rejoins at boot.
- Cluster Demo V2: the trees `/home/pi/qt-cluster-demo` (the installed app:
  `bin/`, `share/qt-cluster-demo/`, `systemd/`), `/home/pi/car-can-proxy` and
  `/home/pi/car-can-emulator` (pruned to their runtime files) and their
  environment files - `qt-cluster-demo/systemd/qt-cluster-demo.env` (the
  cluster's arguments: proxy on vcan0, FocusDrive DMS over SOME/IP on eth0),
  `car-can-proxy/systemd/can-proxyd.env` (bench: plugin emu-hybrid on vcan1) and
  `car-can-emulator/systemd/car-can-emulator.env` (`--car=hybrid` on vcan1 with
  the demo drive cycle) - are image content, written by the hooks at build
  time. An edit there lasts until the next boot; a lasting change goes into
  `/data/cluster/` (see the durable table).
- System journal, apt state, NetworkManager DHCP leases, dnsmasq leases, and the
  time-sync cache. The Pi has no RTC: a factory-reset device boots in the past
  until NTP syncs.
- Swap: none. `dphys-swapfile` is disabled (a swap file on an overlay root is
  RAM), `/var/swap` removed.

## Update health (ab-update.conf)

A candidate slot commits only when every health unit stays active with no
restarts for the settle window. Which units those are depends on the video
source (`/var/lib/micropanel/video-source`, kept by br-wrapper's
`fpd-bridge-mode.sh`; it is on `/data`, so a candidate boots in the mode the
install started in), so an update goes through in either mode (owner,
2026-11-29):

| Video source | Health units | Also required (`AB_HEALTH_HOOK`) |
| --- | --- | --- |
| pi (also: file missing, empty, garbled) | `qt-demo-launcher.service` - as before | nothing |
| pi, headless switch on | `display-hub.service`, `display-hub-web.service` (the launcher is skipped) | nothing |
| external | `display-hub.service`, `display-hub-web.service`, `fpd-hid-bridge.service` (the launcher is stopped by design there) | the USB gadget bound to the UDC (`/sys/kernel/config/usb_gadget/fpdhid/UDC` not empty) |

**The headless switch** is for a board that drives no panel, such as a bench
or rig Pi with nothing on HDMI. There Qt finds no screen and the launcher
aborts, systemd restarts it every 10 s, and no update could ever commit.
`sudo micropanel-headless on` writes `/var/lib/micropanel/headless` (on
`/data`: kept by updates, cleared by a factory reset) and stops the launcher;
`off` removes it and starts the launcher again; `get` prints the state. With
it on, the launcher's `ExecCondition=/usr/local/sbin/micropanel-headless
is-attended` (drop-in `30-micropanel-headless.conf`) skips the unit - inactive,
not failed, never restarted - and a candidate is held to the second row above.
Only the exact word `on` counts, and only in pi mode. The switch is set by
hand and never detected: a panel board whose HDMI link broke must still fail
an update instead of committing an image that shows nothing.

An image older than the switch ignores the file, so on such a board the
running version still refuses or loses the launcher rule; the candidate judges
itself with its own rule. To bring a board without a panel onto the first
image that has the switch: write the file by hand (`echo on` into
`/var/lib/micropanel/headless`, as root), then install from the command line
(`ab-update install --file=`), because the old web page still asks the old
rule and keeps its install button disabled.

`AB_HEALTH_UNITS_CMD=/usr/local/sbin/micropanel-health-units` prints the list,
reading the file with `fpd-bridge-mode.sh get`'s exact rule (whitespace removed,
only `external` is external; `tests/test_health_units.sh` runs both over the
same fixtures). `AB_HEALTH_HOOK=/usr/local/sbin/micropanel-health-hook` is the
UDC check. Both are installed root-owned 0755 by the appliance hook; the engine
runs the command once per candidate boot with a 5 s timeout and, if it cannot
trust or use it, holds the candidate to `AB_HEALTH_UNITS` (the launcher) and
logs why. `ab-update --health-units` prints the list a candidate would be held
to now; the web UI's update page asks it, as the web user. The launcher's own
image preflight (system-manager-app) reads `AB_HEALTH_UNITS` directly and
exists only in pi mode, where that is the rule.

**`micropanel.service` inactive is the expected state on a head-unit board.**
A board with no SSD1306 on i2c-3 (and no USB dongle) runs on the 983HH adapter
as an automotive head unit, not as the hand-held flashing tool, and there the
OLED menu is not wanted (owner, 2026-09-29). The unit's `ExecCondition=`
(`micropanel-oled-present.sh`, micropanel repo) probes 0x3c once per boot;
with nothing there systemd skips the unit - `inactive (dead)`, "Skipped due to
'exec-condition'", not failed, never restarted - until the next boot probes
again. With the panel present `Restart=on-failure` still covers a crash.
Before this (images up to 2.03) the unit restarted every 5 s for as long as
the board ran (5491 restarts overnight on the bench rig). Because it is
inactive on a head unit, it cannot be a health unit; if the flashing-tool role
ever needs its own health check, that mode gets its own `ab-update.conf`
through a build variant.

## Services changed by the appliance conversion

| Unit | Change | Why |
| --- | --- | --- |
| `micropanel-machine-id.service` | created, enabled (sysinit) | restore durable identity |
| `micropanel-ssh-host-keys.service` | created, enabled (wanted by `ssh.service`) | restore durable host keys |
| `micropanel-wifi-radio-restore.service` | installed from br-wrapper's template and enabled (wanted by and ordered before `NetworkManager.service`) by the network hook | the Network app's WiFi switch across boots (`/data/network`); skipped without a kept state |
| `micropanel-display-derive.service` | created, enabled | module configuration of the display type, every boot; the static `custom-drivers.conf` is removed and `/etc/modprobe.d/micropanel-no-autoload.conf` blacklists the drivers' alias autoload, so they load once, with the right options |
| `resize2fs_once` (SysV) | removed | Pi OS's one-shot root resize; on an overlay root it failed on every boot |
| `regenerate_ssh_host_keys.service`, `sshd-keygen.service` | disabled, masked | would regenerate keys every boot |
| `dphys-swapfile.service` | disabled | no swap on an overlay root |
| `rpi-eeprom-update.service` | disabled | EEPROM updates are outside the A/B chain |
| `sdm-firstboot.service` | disabled, `ConditionKernelCommandLine=micropanel.sdm-firstboot=1` guard | would rerun (in RAM) every boot |
| `systemd-networkd-wait-online.service` | masked | NetworkManager owns networking |
| `systemd-remount-fs.service`, `systemd-growfs-root.service` | skipped when `overlayroot=` is on the cmdline | an overlay root is neither remountable nor growable |
| `ab-update-commit.service`, `ab-factory-reset.service` | installed by the A/B finalizer | the engine |

Changed for every layout by `packages/micropanel-network-hook.sh` (the
Network app's needs, br-wrapper `docs/network-manager-app-plan.md` 5.4):
`dnsmasq.service` is disabled and masked - it holds port 53 and NetworkManager's
shared mode (the app's DHCP-server mode) cannot start its own dnsmasq beside
it; the OLED menu's DHCP-server mode unmasks it when used. The hook also
installs `/etc/NetworkManager/dnsmasq-shared.d/90-micropanel-no-gateway.conf`
(a serving port announces no router and no DNS server) and
`91-micropanel-reservations.conf` (the reservation file above), and switches
WiFi on at boot (see "Intentionally volatile"). Both drop-ins are image
content; the reservations themselves are on `/data`.

Enabled for every layout by the Cluster Demo V2 hooks
(`../qt-cluster-demo/packages/`, see `hooks.txt`): `can-proxy-links.service`
(creates vcan0 and vcan1, loads `vcan` and `can_isotp`), `can-proxyd.service`
and `car-can-emulator.service` - always-on services that touch only the vcan
interfaces (until an override on `/data/cluster` points the proxy at a real
CAN port). They read `/data/cluster`, so they are in `AB_RESET_BEFORE`; they
are not update-health units (see "Update health"). `qt-cluster-demo.service` is **not** enabled and
`cluster-video.service` is not linked (`CLUSTER_SERVICE=0`): the launcher's
Cluster Demo V2 page starts the cluster and gets the display back when it exits.

Measured on the 01.33 image: cloud-init is not installed (the hook would
silence its key output if it were); `userconfig.service` exists but is not
enabled.
