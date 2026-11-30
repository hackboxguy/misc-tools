#!/bin/bash
# pi-ab-update: host-side post-image hook for A/B storage layouts.
#
# Board-agnostic. Everything product-specific arrives as environment from the
# builder (AB_PRODUCT, AB_MANIFEST_PATH, AB_APP_ACCOUNT,
# AB_APP_REVISION_KEY/AB_APP_REVISION, DATA_SKELETON_SCRIPT, AB_UPDATE_CONF).
# The engine scripts themselves are installed from this directory, so the
# adopting board ships no copy of them.
#
# Default mode retains the established three-partition appliance image.  The
# opt-in A/B mode creates the Stage 1 MBR layout without altering the source
# image until the finished replacement has been fully assembled.
set -euo pipefail

export LC_ALL=C

image_path=${IMAGE_PATH:-}
data_partition_mb=${DATA_PARTITION_MB:-}
ab_layout=${AB_LAYOUT:-0}
ab_image_size_mb=${AB_IMAGE_SIZE_MB:-0}
ab_boot_partition_mb=${AB_BOOT_PARTITION_MB:-256}
ab_root_partition_mb=${AB_ROOT_PARTITION_MB:-5120}
ab_factory_partition_mb=${AB_FACTORY_PARTITION_MB:-2048}
slot_compatible_boards=${SLOT_COMPATIBLE_BOARDS:-pi4}
ab_product=${AB_PRODUCT:-pi-ab-update}
ab_manifest_path=${AB_MANIFEST_PATH:-}
ab_app_account=${AB_APP_ACCOUNT:-}
ab_app_revision_key=${AB_APP_REVISION_KEY:-}
expected_app_revision=${AB_APP_REVISION:-}
ab_update_conf=${AB_UPDATE_CONF:-}
image_version=${IMAGE_VERSION:-}
update_signing_public_key=${UPDATE_SIGNING_PUBLIC_KEY:-}
update_release_url_template=${UPDATE_RELEASE_URL_TEMPLATE:-}
ab_manifest_extra=${AB_MANIFEST_EXTRA:-}

script_dir=$(cd "$(dirname "$0")" && pwd)
data_skeleton_script=${DATA_SKELETON_SCRIPT:-}
selector_script=${SLOT_SELECTOR_SCRIPT:-$script_dir/ab-slot-selector}
update_script=${AB_UPDATE_SCRIPT:-$script_dir/ab-system-update}
cli_script=${AB_CLI_SCRIPT:-$script_dir/ab-update}
check_script=${AB_CHECK_SCRIPT:-$script_dir/ab-update-check}
reset_script=${AB_RESET_SCRIPT:-$script_dir/ab-factory-reset}
reset_boot_script=${AB_RESET_BOOT_SCRIPT:-$script_dir/ab-factory-reset-boot}
reset_unit=${AB_RESET_UNIT:-$script_dir/ab-factory-reset.service}
commit_script=${AB_COMMIT_SCRIPT:-$script_dir/ab-update-commit}
commit_unit=${AB_COMMIT_UNIT:-$script_dir/ab-update-commit.service}
engine_lib_dir=/usr/lib/pi-ab-update

data_label=MICROPANEL_DATA
alignment_sectors=2048

usage() {
    cat >&2 <<'EOF'
Usage: ab-finalize-layout.sh
       ab-finalize-layout.sh --print-ab-layout
       ab-finalize-layout.sh --print-installed-files
EOF
    exit 2
}

positive_integer() { [[ ${1:-} =~ ^[1-9][0-9]*$ ]]; }

print_ab_layout() {
    positive_integer "$ab_image_size_mb" || {
        echo "ERROR: AB_IMAGE_SIZE_MB must be a positive integer" >&2
        exit 2
    }
    printf '%s\n' \
        'layout=ab' \
        "image_size_mib=$ab_image_size_mb" \
        "p1=MP_BOOT_A:${ab_boot_partition_mb}MiB:vfat" \
        "p2=MP_BOOT_B:${ab_boot_partition_mb}MiB:vfat-reserved" \
        'p3=extended' \
        "p5=MP_ROOT_A:${ab_root_partition_mb}MiB:ext4" \
        "p6=MP_ROOT_B:${ab_root_partition_mb}MiB:ext4-reserved" \
        "p7=MP_FACTORY:${ab_factory_partition_mb}MiB:ext4-reserved" \
        'p8=MICROPANEL_DATA:remainder:ext4' \
        'normal_selector=os_prefix=A/' \
        'tryboot_selector=os_prefix=B/'
}

# Every engine file this finalizer copies into an image. The builder hashes
# them into the apps stamp: they are image inputs exactly like the finalizer
# itself, and an engine fix that did not rebuild the image would never ship.
print_installed_files() {
    printf '%s\n' "$selector_script" "$update_script" "$cli_script" "$check_script" \
        "$reset_script" "$reset_boot_script" "$reset_unit" "$commit_script" "$commit_unit"
}

if [ "${1:-}" = "--print-ab-layout" ]; then
    [ "$#" -eq 1 ] || usage
    print_ab_layout
    exit 0
fi
if [ "${1:-}" = "--print-installed-files" ]; then
    [ "$#" -eq 1 ] || usage
    print_installed_files
    exit 0
fi
[ "$#" -eq 0 ] || usage

for tool in sfdisk fdisk losetup mkfs.ext4 mkfs.vfat e2fsck resize2fs \
            e2label blkid blockdev mount umount mountpoint cp install awk sed \
            truncate stat sync dd dumpe2fs df; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ERROR: required host tool is missing: $tool" >&2
        exit 1
    }
done

[ "$(id -u)" -eq 0 ] || { echo "ERROR: post-image layout must run as root" >&2; exit 1; }
[ -n "$image_path" ] || { echo "ERROR: IMAGE_PATH is required" >&2; exit 1; }
[ -f "$image_path" ] || { echo "ERROR: image does not exist: $image_path" >&2; exit 1; }
case "$ab_layout" in 0|1) ;; *) echo "ERROR: AB_LAYOUT must be 0 or 1" >&2; exit 1 ;; esac
if [ "$ab_layout" = 0 ]; then
    [ -n "$data_partition_mb" ] || { echo "ERROR: DATA_PARTITION_MB is required for the single-slot layout" >&2; exit 1; }
    [[ "$data_partition_mb" =~ ^[1-9][0-9]*$ ]] || {
        echo "ERROR: DATA_PARTITION_MB must be a positive integer" >&2
        exit 1
    }
fi

for value in "$ab_boot_partition_mb" "$ab_root_partition_mb" "$ab_factory_partition_mb"; do
    positive_integer "$value" || { echo "ERROR: A/B partition sizes must be positive integers" >&2; exit 1; }
done

source_loop=""
target_loop=""
source_boot_mount=""
root_mount=""
data_mount=""
boot_mount=""
ab_image_path=""
copy_source_mount=""
copy_target_mount=""

unmount_if_mounted() {
    local dir=$1
    [ -n "$dir" ] && mountpoint -q "$dir" && umount "$dir"
}

cleanup() {
    local status=$?
    unmount_if_mounted "$copy_target_mount" || true
    unmount_if_mounted "$copy_source_mount" || true
    unmount_if_mounted "$data_mount" || true
    unmount_if_mounted "$root_mount" || true
    unmount_if_mounted "$boot_mount" || true
    unmount_if_mounted "$source_boot_mount" || true
    if [ -n "$target_loop" ]; then losetup -d "$target_loop" 2>/dev/null || true; fi
    if [ -n "$source_loop" ]; then losetup -d "$source_loop" 2>/dev/null || true; fi
    if [ -n "$data_mount" ]; then rmdir "$data_mount" 2>/dev/null || true; fi
    if [ -n "$copy_target_mount" ]; then rmdir "$copy_target_mount" 2>/dev/null || true; fi
    if [ -n "$copy_source_mount" ]; then rmdir "$copy_source_mount" 2>/dev/null || true; fi
    if [ -n "$root_mount" ]; then rmdir "$root_mount" 2>/dev/null || true; fi
    if [ -n "$boot_mount" ]; then rmdir "$boot_mount" 2>/dev/null || true; fi
    if [ -n "$source_boot_mount" ]; then rmdir "$source_boot_mount" 2>/dev/null || true; fi
    [ -n "$ab_image_path" ] && [ -e "$ab_image_path" ] && rm -f "$ab_image_path"
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

wait_for_partitions() { # $1=loop device, remaining args are partition numbers
    local loop=$1; shift
    local number ready=0 retries=0
    while [ "$retries" -lt 20 ]; do
        ready=1
        for number in "$@"; do
            [ -b "${loop}p${number}" ] || { ready=0; break; }
        done
        [ "$ready" = 1 ] && return 0
        sleep 1
        retries=$((retries + 1))
    done
    echo "ERROR: loop partitions did not appear for $loop" >&2
    return 1
}

image_partition_lines() {
    sfdisk --dump "$1" | awk '/:[[:space:]]*start=/{print}'
}

account_ids() { # $1=root mount; prints UID:GID
    awk -F: -v account="$ab_app_account" '$1 == account {print $3 ":" $4; exit}' "$1/etc/passwd"
}

install_data_skeleton_tool() { # $1=root mount
    install -Dm0755 "$data_skeleton_script" "$1/usr/local/sbin/ab-data-skeleton"
}

# The engine ships with the image, so an adopting board carries no copy of the
# updater, the selector, the commit service or their unit.
install_update_engine() { # $1=root mount
    local root=$1 unit=lib/systemd/system/ab-update-commit.service health_units reset_before
    install -Dm0755 "$update_script" "$root/usr/local/sbin/ab-system-update"
    # /usr/local/bin, not sbin: this is the front end, not an engine. Debian
    # keeps sbin out of a non-root PATH, so in sbin its unprivileged queries
    # were unreachable without typing the full path - which defeats the point
    # of having a front end at all. The engines it calls stay in sbin.
    install -Dm0755 "$cli_script" "$root/usr/local/bin/ab-update"
    install -Dm0755 "$check_script" "$root/usr/local/sbin/ab-update-check"
    install -Dm0755 "$commit_script" "$root/usr/local/sbin/ab-update-commit"
    install -Dm0644 "$commit_unit" "$root/$unit"
    # `systemctl enable` needs a running system; the WantedBy symlink is what
    # it would create, and doing it explicitly keeps the image deterministic.
    install -d -m0755 "$root/etc/systemd/system/multi-user.target.wants"
    ln -sf "/$unit" \
        "$root/etc/systemd/system/multi-user.target.wants/ab-update-commit.service"
    install -Dm0755 "$reset_script" "$root/usr/local/sbin/ab-factory-reset"
    install -Dm0755 "$reset_boot_script" "$root/usr/local/sbin/ab-factory-reset-boot"
    install -Dm0644 "$reset_unit" "$root/lib/systemd/system/ab-factory-reset.service"
    install -d -m0755 "$root/etc/systemd/system/sysinit.target.wants"
    ln -sf /lib/systemd/system/ab-factory-reset.service \
        "$root/etc/systemd/system/sysinit.target.wants/ab-factory-reset.service"
    [ -n "$ab_update_conf" ] && [ -f "$ab_update_conf" ] || {
        echo "ERROR: AB_UPDATE_CONF must name the board's ab-update.conf" >&2
        exit 1
    }
    install -D -m0644 -o root -g root "$ab_update_conf" \
        "$root$engine_lib_dir/ab-update.conf"
    # Pull the units the commit service judges into the transaction - Wants=
    # only, never After=. A health unit ordered After=multi-user.target (a
    # plain application service is) plus this service's WantedBy=multi-user
    # target makes After= a cycle, and systemd breaks it by deleting the
    # commit job: nothing ever commits or records a fallback (found on a
    # bookworm adopter, 2026-09-28). The service waits up to
    # AB_COMMIT_WAIT_SECONDS for the units itself, so ordering buys nothing.
    health_units=$(awk -F= '$1 == "AB_HEALTH_UNITS" { print $2; exit }' \
        "$ab_update_conf" 2>/dev/null || true)
    if [ -n "$health_units" ]; then
        install -d -m0755 "$root/etc/systemd/system/ab-update-commit.service.d"
        printf '[Unit]\nWants=%s\n' "$health_units" \
            > "$root/etc/systemd/system/ab-update-commit.service.d/10-health-units.conf"
    fi
    # The reset must finish before anything reads the durable state it is about
    # to erase. Which units those are is the board's business, so the ordering
    # is generated the same way.
    reset_before=$(awk -F= '$1 == "AB_RESET_BEFORE" { print $2; exit }' \
        "$ab_update_conf" 2>/dev/null || true)
    if [ -n "$reset_before" ]; then
        install -d -m0755 "$root/etc/systemd/system/ab-factory-reset.service.d"
        printf '[Unit]\nBefore=%s\n' "$reset_before" \
            > "$root/etc/systemd/system/ab-factory-reset.service.d/10-before-consumers.conf"
    fi
}

seed_data_skeleton() { # $1=root mount; $2=data mount
    local account
    account=$(account_ids "$1")
    [[ "$account" =~ ^[0-9]+:[0-9]+$ ]] || {
        echo "ERROR: $ab_app_account sysuser was not created in the image" >&2
        exit 1
    }
    # AB_SEED_ROOT is the authored root, mounted: a skeleton that seeds
    # pristine state into /data reads it from here on first flash, and from
    # the lower root (/media/root-ro) when the factory reset re-runs it.
    AB_SEED_ROOT="$1" "$data_skeleton_script" --root "$2" \
        --uid "${account%%:*}" --gid "${account##*:}"
}

seed_network_connections() { # $1=root mount; $2=data mount
    local network_connections="$1/etc/NetworkManager/system-connections"
    if [ -d "$network_connections" ]; then
        cp -a "$network_connections/." "$2/NetworkManager/system-connections/"
    fi
    # `cp -a DIR/. DEST/` can apply the authored root directory's mode to
    # DEST. Reassert NetworkManager's keyfile-directory requirement after the
    # copy, not merely when the data skeleton is first created.
    install -d -m0700 -o root -g root "$2/NetworkManager/system-connections"
}

# The bind mount is ordered *after* the factory reset as well as before
# NetworkManager. A reset wipes the directory this mount attaches to and the
# skeleton creates a new one; a mount established before that runs is left
# holding the deleted inode, and NetworkManager can no longer save a profile.
# The reset re-establishes orphaned mounts itself, so this ordering is the
# belt rather than the braces - but it is the half that keeps the mount from
# ever being wrong in the first place.
replace_data_fstab_single() { # $1=root mount; $2=data PARTUUID
    local data_partuuid=$2 fstab="$1/etc/fstab" temporary
    temporary="$fstab.ab-update"
    # Comments are kept whatever words they contain; only mount lines go.
    awk '/^[[:space:]]*#/ { print; next }
         $2 == "/data" || $2 == "/etc/NetworkManager/system-connections" { next }
         { print }' "$fstab" > "$temporary"
    {
        printf '\n# Persistent state (must not block boot if damaged).\n'
        printf 'PARTUUID=%s /data ext4 defaults,nofail,x-systemd.device-timeout=30s 0 2\n' \
            "$data_partuuid"
        printf '%s\n' '/data/NetworkManager/system-connections /etc/NetworkManager/system-connections none bind,nofail,x-systemd.requires=data.mount,x-systemd.after=ab-factory-reset.service,x-systemd.before=NetworkManager.service 0 0'
    } >> "$temporary"
    mv "$temporary" "$fstab"
}

replace_ab_fstab() { # $1=root mount
    local fstab="$1/etc/fstab" temporary
    temporary="$fstab.ab-update"
    # Comments are kept whatever words they contain; only mount lines go.
    awk '/^[[:space:]]*#/ { print; next }
         $2 == "/" || $2 == "/boot/firmware" || $2 == "/data" || $2 == "/etc/NetworkManager/system-connections" { next }
         { print }' "$fstab" > "$temporary"
    # device-timeout: nofail keeps a damaged partition from stopping the boot, and the timeout
    # bounds how long a unit that needs the mount waits for its device. 5 s was too short: on
    # two boots of a Pi 4 (2026-11) udev was busy for ~5 s and the by-label devices appeared
    # ~30 ms after the timeout, so /boot/firmware and /data were not mounted and the display
    # type read as unknown. 30 s costs nothing on a good boot (nothing waits on these with
    # nofail except the units ordered after them).
    printf '\n# A/B layout. Labels keep each slot independent of partition numbering.\n' >> "$temporary"
    printf '%s\n' \
        'LABEL=MP_BOOT_A /boot/firmware vfat defaults,ro,nofail,x-systemd.device-timeout=30s 0 2' \
        'LABEL=MICROPANEL_DATA /data ext4 defaults,nofail,x-systemd.device-timeout=30s 0 2' \
        '/data/NetworkManager/system-connections /etc/NetworkManager/system-connections none bind,nofail,x-systemd.requires=data.mount,x-systemd.after=ab-factory-reset.service,x-systemd.before=NetworkManager.service 0 0' \
        >> "$temporary"
    mv "$temporary" "$fstab"
}

set_cmdline_root_label() { # $1=cmdline path; $2=filesystem label
    local cmdline=$1 label=$2 before after
    [ -f "$cmdline" ] || { echo "ERROR: missing cmdline: $cmdline" >&2; exit 1; }
    before=$(cat "$cmdline")
    after=$(printf '%s\n' "$before" | sed -E "s#(^|[[:space:]])root=[^[:space:]]+#\\1root=LABEL=${label}#")
    if [ "$after" = "$before" ] && ! grep -Eq '(^|[[:space:]])root=' "$cmdline"; then
        after="${before} root=LABEL=${label}"
    fi
    printf '%s\n' "$after" > "$cmdline"
}

# Pi OS's first-boot init= grows the root partition to the end of the card. In
# this layout the root is a fixed slot with B, the factory reserve and /data
# behind it, so that resize must never run. A base built with root expansion
# leaves the token in cmdline.txt, and the apps stage is not relied on to have
# removed it; every cmdline this layout writes goes through here.
strip_first_boot_init() { # $1=cmdline path
    sed -i -E \
        -e 's#(^|[[:space:]])init=/usr/lib/(raspberrypi-sys-mods/firstboot|raspi-config/init_resize\.sh)([[:space:]]|$)#\1#g' \
        -e 's/[[:space:]]+$//' "$1"
}

write_watchdog_config() { # $1=root mount
    install -d "$1/etc/systemd/system.conf.d"
    cat > "$1/etc/systemd/system.conf.d/90-pi-ab-update-watchdog.conf" <<'EOF'
[Manager]
# Stage 0 verified that PID 1 owns the BCM2835 watchdog and resets a wedged
# tryboot candidate after this interval.  Do not add a test/fault service.
#
# Why 60 s and not the original 20 s (2026-09-29, bookworm adopter bench, E4):
# - What this bounds is PID 1 falling silent. A hung kernel is not this
#   value's business: the BCM2835 counter tops out near 16 s, and the kernel's
#   watchdog core pings it from its own worker while this longer timeout runs,
#   so a wedged kernel still resets in about 16 s.
# - A candidate that hangs is reset either way and falls back to the committed
#   slot; 40 s more before that happens costs an appliance nothing.
# - A false reset costs a lot. The update streams gigabytes to the same SD
#   card PID 1 pages its code from; the bench board reset mid-write with the
#   rest of the system still running (rsts 0x20), PID 1 in the middle of a
#   service restart. That abandons the write and looks like a fault. 60 s
#   leaves room for a saturated card; 20 s did not.
# Do not remove it: without it a hung candidate PID 1 never falls back.
RuntimeWatchdogSec=60s
EOF
}

append_ab_manifest() { # $1=root mount
    local manifest="$1$ab_manifest_path"
    local temporary
    [ -f "$manifest" ] || {
        echo "ERROR: required image manifest is missing: $manifest" >&2
        exit 1
    }
    # Stage 2b needs the running release version on the device: it is what the
    # updater compares a bundle manifest against for its manifest-first
    # already-up-to-date abort.
    [[ "$image_version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || {
        echo "ERROR: IMAGE_VERSION must be a safe release token for an A/B image" >&2
        exit 1
    }
    temporary="$manifest.ab-update"
    grep -vE '^(IMAGE_LAYOUT|SLOT_COMPATIBLE_BOARDS|IMAGE_VERSION)=' "$manifest" > "$temporary" || true
    printf 'IMAGE_LAYOUT=ab\nSLOT_COMPATIBLE_BOARDS=%s\nIMAGE_VERSION=%s\n' \
        "$slot_compatible_boards" "$image_version" >> "$temporary"
    # The revisions of the application sources the build cloned (the builder
    # resolves them; one NAME_REVISION=<sha> per line). A key the image already
    # records is kept: a hook that records its own clone's HEAD is exact, while
    # this is the branch head when the apps stage started. Never duplicated.
    local extra_line
    while IFS= read -r extra_line; do
        [ -n "$extra_line" ] || continue
        [[ $extra_line =~ ^[A-Z][A-Z0-9_]*_REVISION=[0-9a-f]{40}$ ]] || {
            echo "ERROR: malformed AB_MANIFEST_EXTRA line: $extra_line" >&2
            exit 1
        }
        grep -q "^${extra_line%%=*}=" "$temporary" || printf '%s\n' "$extra_line" >> "$temporary"
    done <<< "$ab_manifest_extra"
    mv "$temporary" "$manifest"
}

# Stage 2b OTA-forward groundwork. Neither file is read by the current updater;
# both exist now so Stage 4 turns verification and OTA on without a new image
# contract or a migration release.
install_update_source_config() { # $1=root mount
    local root=$1 variant manifest asset_manifest asset_bundle variant_key
    manifest="$root$ab_manifest_path"
    variant_key=$(awk -F= '$1 == "AB_VARIANT_KEY" { print $2; exit }' "$ab_update_conf" 2>/dev/null || true)
    variant_key=${variant_key:-PANEL_VARIANT}
    variant=$(awk -F= -v key="$variant_key" '$1 == key { print $2; exit }' "$manifest" 2>/dev/null || true)
    [ -n "$variant" ] || { echo "ERROR: image manifest has no $variant_key" >&2; exit 1; }
    [ -f "$update_signing_public_key" ] || {
        echo "ERROR: release signing public key is unavailable: ${update_signing_public_key:-<unset>}" >&2
        exit 1
    }
    # Pinned in the image, root-owned, never client-supplied. Stage 4 verifies
    # every manifest against this key before offering or applying an update.
    install -D -m0644 -o root -g root "$update_signing_public_key" \
        "$root$engine_lib_dir/update-signing-key.pub"
    asset_manifest="${ab_product}-${variant}.manifest"
    asset_signature="${ab_product}-${variant}.manifest.sig"
    asset_bundle="${ab_product}-${variant}.mpupdate"
    install -d -m0755 "$root$engine_lib_dir"
    cat > "$root$engine_lib_dir/update-source.conf" <<EOF
# Where this device fetches releases. Root-owned: the update engine reads it,
# and a client can never supply a URL. The asset names are deliberately
# version-less because the release version lives inside the signed manifest, so
# publishing a new release needs no change here. A release is trusted because of
# that signature and not because of how it arrived, which is why a plain-http
# source is usable for a bench rehearsal - though a shipping image should not
# carry one.
MANIFEST_URL=${update_release_url_template//@ASSET@/$asset_manifest}
MANIFEST_SIG_URL=${update_release_url_template//@ASSET@/$asset_signature}
BUNDLE_URL=${update_release_url_template//@ASSET@/$asset_bundle}
EOF
    chmod 0644 "$root$engine_lib_dir/update-source.conf"
    chown root:root "$root$engine_lib_dir/update-source.conf"
}

verify_installed_app_revision() { # $1=root mount
    local manifest="$1$ab_manifest_path" actual_revision
    [ -n "$expected_app_revision" ] && [ -n "$ab_app_revision_key" ] || return 0
    actual_revision=$(awk -F= -v key="$ab_app_revision_key" '$1 == key { print $2; exit }' "$manifest" 2>/dev/null || true)
    [ "$actual_revision" = "$expected_app_revision" ] || {
        echo "ERROR: installed application revision ${actual_revision:-missing} does not match requested $expected_app_revision" >&2
        exit 1
    }
}

safe_e2fsck() { # $1=device
    local status
    set +e
    e2fsck -pf "$1"
    status=$?
    set -e
    case "$status" in
        0|1) ;;
        *) echo "ERROR: e2fsck failed for $1 (status $status)" >&2; exit 1 ;;
    esac
}

# The ext4 feature list of a filesystem, one per line, sorted, without the
# state flags that describe a mounted or dirty filesystem rather than its format.
ext4_features() { # $1=device
    dumpe2fs -h "$1" 2>/dev/null |
        sed -n 's/^Filesystem features:[[:space:]]*//p' | tr ' ' '\n' |
        grep -Ev '^(needs_recovery|orphan_present|)$' | LC_ALL=C sort
}

# Two ways into a slot, one decision. A source partition that fits the slot is
# cloned block for block and grown - the path the reference board's hardware
# acceptance was run on. A source *partition* larger than the slot (the base
# and apps stages extend the image for build headroom, so the partition can be
# far larger than what it holds) is copied file by file into a fresh
# filesystem instead, provided what it actually holds fits with a margin.
clone_and_expand_ext4() { # $1=source; $2=target; $3=label
    local source=$1 target=$2 label=$3
    local source_bytes target_bytes used_bytes margin_bytes mib=$((1024 * 1024))
    local source_features target_features inode_size block_size
    source_bytes=$(blockdev --getsize64 "$source")
    target_bytes=$(blockdev --getsize64 "$target")
    if [ "$source_bytes" -le "$target_bytes" ]; then
        echo "root copy: block clone (source partition $((source_bytes / mib)) MiB fits the $((target_bytes / mib)) MiB slot)"
        dd if="$source" of="$target" bs=4M status=none conv=fsync
        safe_e2fsck "$target"
        resize2fs "$target" >/dev/null
        e2label "$target" "$label"
        return 0
    fi

    copy_source_mount=$(mktemp -d)
    mount -o ro "$source" "$copy_source_mount"
    used_bytes=$(df -B1 --output=used "$copy_source_mount" | tail -n 1 | tr -d '[:space:]')
    [[ "$used_bytes" =~ ^[0-9]+$ ]] || { echo "ERROR: unable to measure the authored root's used space" >&2; exit 1; }
    margin_bytes=$((target_bytes / 20))
    [ "$margin_bytes" -ge $((256 * mib)) ] || margin_bytes=$((256 * mib))
    if [ $((used_bytes + margin_bytes)) -gt "$target_bytes" ]; then
        echo "ERROR: authored root uses $((used_bytes / mib)) MiB; with a $((margin_bytes / mib)) MiB margin it does not fit the $((target_bytes / mib)) MiB A/B slot" >&2
        exit 1
    fi
    echo "root copy: file copy (source partition $((source_bytes / mib)) MiB exceeds the $((target_bytes / mib)) MiB slot; $((used_bytes / mib)) MiB used)"

    # The same on-disk format as the source, not the build host's defaults: the
    # device's e2fsprogs is older, and a feature it does not know makes its
    # e2fsck refuse the slot. "none" clears mke2fs.conf's list first.
    source_features=$(ext4_features "$source")
    inode_size=$(dumpe2fs -h "$source" 2>/dev/null | sed -n 's/^Inode size:[[:space:]]*//p')
    block_size=$(dumpe2fs -h "$source" 2>/dev/null | sed -n 's/^Block size:[[:space:]]*//p')
    mkfs.ext4 -F -q -L "$label" -b "$block_size" -I "$inode_size" \
        -O "none,$(printf '%s\n' "$source_features" | paste -sd, -)" "$target"
    target_features=$(ext4_features "$target")
    [ "$target_features" = "$source_features" ] || {
        echo "ERROR: the fresh slot filesystem's features differ from the authored root's" >&2
        diff <(printf '%s\n' "$source_features") <(printf '%s\n' "$target_features") >&2 || true
        exit 1
    }

    # Everything the block clone preserved: owners, modes, timestamps, hard
    # links, symlinks, sparse files, and every xattr (ACLs and file
    # capabilities are xattrs). --preserve names xattr explicitly because
    # cp -a would not report a failure to copy one.
    copy_target_mount=$(mktemp -d)
    mount "$target" "$copy_target_mount"
    cp -dR --one-file-system --sparse=always \
        --preserve=mode,ownership,timestamps,links,xattr \
        "$copy_source_mount/." "$copy_target_mount/"
    sync
    umount "$copy_target_mount"; rmdir "$copy_target_mount"; copy_target_mount=""
    umount "$copy_source_mount"; rmdir "$copy_source_mount"; copy_source_mount=""
    safe_e2fsck "$target"
}

finalize_single_layout() {
    local partition_lines partition_count root_partition root_start root_size
    local sector_size data_bytes total_sectors root_end data_start data_size
    local data_device root_device data_partuuid

    partition_lines=$(image_partition_lines "$image_path")
    partition_count=$(printf '%s\n' "$partition_lines" | sed '/^$/d' | wc -l)
    [ "$partition_count" -eq 2 ] || {
        echo "ERROR: expected exactly boot and root partitions before adding data; found $partition_count" >&2
        exit 1
    }
    root_partition=$(printf '%s\n' "$partition_lines" | tail -n 1)
    root_start=$(printf '%s\n' "$root_partition" | sed -n 's/.*start=[[:space:]]*\([0-9][0-9]*\).*/\1/p')
    root_size=$(printf '%s\n' "$root_partition" | sed -n 's/.*size=[[:space:]]*\([0-9][0-9]*\).*/\1/p')
    [[ "$root_start" =~ ^[0-9]+$ && "$root_size" =~ ^[1-9][0-9]*$ ]] || {
        echo "ERROR: unable to parse root partition geometry" >&2
        exit 1
    }
    sector_size=$(fdisk -l "$image_path" | sed -n 's/^Sector size (logical\/physical): \([0-9][0-9]*\).*/\1/p')
    [[ "$sector_size" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: unable to determine image sector size" >&2; exit 1; }

    data_bytes=$((data_partition_mb * 1024 * 1024))
    truncate -s "+$((data_bytes + alignment_sectors * sector_size))" "$image_path"
    total_sectors=$(( $(stat -c %s "$image_path") / sector_size ))
    root_end=$((root_start + root_size))
    data_start=$(( (root_end + alignment_sectors - 1) / alignment_sectors * alignment_sectors ))
    data_size=$((total_sectors - data_start))
    if ! { [ "$data_size" -gt 0 ] && [ $((data_size * sector_size)) -ge "$data_bytes" ]; }; then
        echo "ERROR: image tail is too small for ${data_partition_mb}MiB data partition" >&2
        exit 1
    fi

    printf 'start=%s, size=%s, type=83\n' "$data_start" "$data_size" | sfdisk --append "$image_path"
    target_loop=$(losetup --find --show --partscan "$image_path")
    wait_for_partitions "$target_loop" 2 3
    data_device="${target_loop}p3"
    root_device="${target_loop}p2"

    mkfs.ext4 -F -L "$data_label" "$data_device" >/dev/null
    root_mount=$(mktemp -d)
    data_mount=$(mktemp -d)
    mount "$root_device" "$root_mount"
    mount "$data_device" "$data_mount"
    seed_data_skeleton "$root_mount" "$data_mount"
    seed_network_connections "$root_mount" "$data_mount"
    install_data_skeleton_tool "$root_mount"
    install -d -m0755 "$root_mount/data"

    data_partuuid=$(blkid -s PARTUUID -o value "$data_device")
    [ -n "$data_partuuid" ] || { echo "ERROR: unable to resolve data PARTUUID" >&2; exit 1; }
    replace_data_fstab_single "$root_mount" "$data_partuuid"
    zero_free_space "$root_mount"

    sync
    echo "Created ${data_partition_mb}MiB persistent data partition: $data_device ($data_partuuid)"
}

zero_free_space() { # $1=mounted filesystem root
    # The payload generator streams the whole slot partition through xz, so
    # every block the build freed - purged packages, apt caches, the app's own
    # build tree - is carried into the release as noise that compresses like
    # the data it used to be. Overwriting the free space with zeros before the
    # image is sealed costs one pass and removes nothing from the running
    # system; on the 00.39 rootfs it took the compressed slot from 1.40 GiB to
    # 0.52 GiB on its own, before a single package was trimmed.
    local mount=$1 filler="$1/.ab-zero-fill"
    mountpoint -q "$mount" || {
        echo "ERROR: zero_free_space needs a mounted filesystem: $mount" >&2
        exit 1
    }
    # A full filesystem is the expected end state here, so dd's ENOSPC is the
    # success condition rather than a failure.
    dd if=/dev/zero of="$filler" bs=4M status=none 2>/dev/null || true
    sync
    rm -f "$filler"
    sync
    # Hand the blocks back to the backing file so the authored .img stays
    # sparse on the build host. A punched hole still reads as zeros, so the
    # payload is unaffected either way; this only keeps the working image from
    # growing to its full partition size.
    fstrim "$mount" >/dev/null 2>&1 || true
}

copy_slot_boot_tree() { # $1=source boot mount; $2=destination boot mount; $3=slot
    local source_boot=$1 slot=$3 slot_dir="$2/$3"
    [ ! -e "$slot_dir" ] || {
        echo "ERROR: source boot tree unexpectedly already has slot directory $slot" >&2
        exit 1
    }
    install -d "$slot_dir"
    # Keep a byte-for-byte boot-tree copy for now. os_prefix consumes only
    # the kernel, initramfs, DTB/overlays and cmdline, but pruning needs an
    # explicit inventory for every Pi OS kernel packaging change. The selector
    # renders only p1/config.txt and p1/tryboot.txt, so the copied per-slot
    # config.txt is deliberately never authoritative.
    cp -a "$source_boot/." "$slot_dir/"
    set_cmdline_root_label "$slot_dir/cmdline.txt" "MP_ROOT_$slot"
    strip_first_boot_init "$slot_dir/cmdline.txt"
}

render_boot_selector() { # $1=root mount; $2=boot mount; $3=selector command; $4=slot; $5=destination
    local root=$1 boot=$2 selector_command=$3 slot=$4 destination=$5
    AB_BOOT_CONFIG_TEMPLATE="$root$engine_lib_dir/boot-selector-config.base" \
        AB_UPDATE_CONFIG="$root$engine_lib_dir/ab-update.conf" \
        "$root/usr/local/sbin/ab-slot-selector" \
        "$selector_command" "$slot" > "$boot/$destination"
}

finalize_ab_layout() {
    local partition_count source_root source_boot
    local target_size_bytes total_sectors sectors_per_mib
    local boot_size root_size factory_size p1_start p2_start extended_start
    local p5_start p6_start p7_start p8_start data_size extended_size source_sector_size

    positive_integer "$ab_image_size_mb" || {
        echo "ERROR: AB_IMAGE_SIZE_MB must be a positive integer" >&2
        exit 1
    }
    partition_count=$(image_partition_lines "$image_path" | sed '/^$/d' | wc -l)
    [ "$partition_count" -eq 2 ] || {
        echo "ERROR: A/B layout expects the authored apps image (boot and root); found $partition_count partitions" >&2
        exit 1
    }
    [ -x "$data_skeleton_script" ] || { echo "ERROR: data skeleton script is not executable: $data_skeleton_script" >&2; exit 1; }
    [ -x "$selector_script" ] || { echo "ERROR: selector script is not executable: $selector_script" >&2; exit 1; }
    source_sector_size=$(fdisk -l "$image_path" | sed -n 's/^Sector size (logical\/physical): \([0-9][0-9]*\).*/\1/p')
    [ "$source_sector_size" = 512 ] || {
        echo "ERROR: A/B MBR layout requires 512-byte sectors; source reports ${source_sector_size:-unknown}" >&2
        exit 1
    }

    target_size_bytes=$((ab_image_size_mb * 1024 * 1024))
    sectors_per_mib=$((1024 * 1024 / 512))
    total_sectors=$((target_size_bytes / 512))
    boot_size=$((ab_boot_partition_mb * sectors_per_mib))
    root_size=$((ab_root_partition_mb * sectors_per_mib))
    factory_size=$((ab_factory_partition_mb * sectors_per_mib))
    p1_start=$alignment_sectors
    p2_start=$((p1_start + boot_size))
    extended_start=$((p2_start + boot_size))
    p5_start=$((extended_start + alignment_sectors))
    # Each logical partition after p5 needs room for its own EBR. Preserve a
    # full alignment window rather than placing an EBR against filesystem data.
    p6_start=$((p5_start + root_size + alignment_sectors))
    p7_start=$((p6_start + root_size + alignment_sectors))
    p8_start=$((p7_start + factory_size + alignment_sectors))
    data_size=$((total_sectors - p8_start))
    extended_size=$((total_sectors - extended_start))
    [ "$data_size" -gt "$alignment_sectors" ] || {
        echo "ERROR: AB_IMAGE_SIZE_MB leaves no usable data partition" >&2
        exit 1
    }

    source_loop=$(losetup --find --show --partscan --read-only "$image_path")
    wait_for_partitions "$source_loop" 1 2
    source_boot="${source_loop}p1"
    source_root="${source_loop}p2"
    # An oversized source partition is not refused here: clone_and_expand_ext4
    # file-copies it when what it holds fits the slot.

    # sfdisk derives the partition-device spelling from the image filename.
    # Keep a nonnumeric suffix so its script uses image1/image5, not imagep1.
    ab_image_path="${image_path}.ab-layout.$$.img"
    [ ! -e "$ab_image_path" ] || { echo "ERROR: temporary A/B image path exists: $ab_image_path" >&2; exit 1; }
    truncate -s "$target_size_bytes" "$ab_image_path"
    sfdisk "$ab_image_path" <<EOF
label: dos
unit: sectors

${ab_image_path}1 : start=$p1_start, size=$boot_size, type=c, bootable
${ab_image_path}2 : start=$p2_start, size=$boot_size, type=c
${ab_image_path}3 : start=$extended_start, size=$extended_size, type=5
${ab_image_path}5 : start=$p5_start, size=$root_size, type=83
${ab_image_path}6 : start=$p6_start, size=$root_size, type=83
${ab_image_path}7 : start=$p7_start, size=$factory_size, type=83
${ab_image_path}8 : start=$p8_start, size=$data_size, type=83
EOF

    target_loop=$(losetup --find --show --partscan "$ab_image_path")
    wait_for_partitions "$target_loop" 1 2 5 6 7 8
    mkfs.vfat -F32 -n MP_BOOT_A "${target_loop}p1" >/dev/null
    mkfs.vfat -F32 -n MP_BOOT_B "${target_loop}p2" >/dev/null
    clone_and_expand_ext4 "$source_root" "${target_loop}p5" MP_ROOT_A
    mkfs.ext4 -F -L MP_ROOT_B "${target_loop}p6" >/dev/null
    mkfs.ext4 -F -L MP_FACTORY "${target_loop}p7" >/dev/null
    mkfs.ext4 -F -L "$data_label" "${target_loop}p8" >/dev/null

    source_boot_mount=$(mktemp -d)
    root_mount=$(mktemp -d)
    data_mount=$(mktemp -d)
    boot_mount=$(mktemp -d)
    mount -o ro "$source_boot" "$source_boot_mount"
    mount "${target_loop}p5" "$root_mount"
    mount "${target_loop}p8" "$data_mount"
    mount "${target_loop}p1" "$boot_mount"

    # A/ and B/ are the complete, independently updated boot trees used by
    # both normal and tryboot selectors. The flat p1 copies are retained only
    # as source material/recovery files; they are not a committed boot path.
    cp -a "$source_boot_mount/." "$boot_mount/"
    if ! { [ ! -e "$boot_mount/A" ] && [ ! -e "$boot_mount/B" ]; }; then
        echo "ERROR: source boot filesystem already contains A/ or B/" >&2
        exit 1
    fi
    set_cmdline_root_label "$boot_mount/cmdline.txt" MP_ROOT_A
    strip_first_boot_init "$boot_mount/cmdline.txt"
    copy_slot_boot_tree "$source_boot_mount" "$boot_mount" A
    copy_slot_boot_tree "$source_boot_mount" "$boot_mount" B
    grep -Eq '^[[:space:]]*os_prefix=' "$boot_mount/config.txt" && {
        echo "ERROR: source config.txt already selects an os_prefix" >&2
        exit 1
    }
    grep -Eq '^[[:space:]]*\[tryboot\]' "$boot_mount/config.txt" && {
        echo "ERROR: source config.txt already contains a tryboot section" >&2
        exit 1
    }
    install -D -m0644 "$boot_mount/config.txt" \
        "$root_mount$engine_lib_dir/boot-selector-config.base"
    install -Dm0755 "$selector_script" "$root_mount/usr/local/sbin/ab-slot-selector"
    install_update_engine "$root_mount"
    render_boot_selector "$root_mount" "$boot_mount" render-normal A config.txt
    render_boot_selector "$root_mount" "$boot_mount" render-candidate B tryboot.txt

    # The apps image has no /data partition yet. Seed the exact same durable
    # first-boot contract as the single-slot finalizer, including any shipped
    # NetworkManager keyfiles; a bare empty ext4 filesystem is not sufficient.
    seed_data_skeleton "$root_mount" "$data_mount"
    seed_network_connections "$root_mount" "$data_mount"
    install_data_skeleton_tool "$root_mount"
    install -d -m0755 "$root_mount/data"
    replace_ab_fstab "$root_mount"
    write_watchdog_config "$root_mount"
    append_ab_manifest "$root_mount"
    install_update_source_config "$root_mount"
    verify_installed_app_revision "$root_mount"
    zero_free_space "$root_mount"

    sync
    unmount_if_mounted "$data_mount"
    unmount_if_mounted "$root_mount"
    unmount_if_mounted "$boot_mount"
    unmount_if_mounted "$source_boot_mount"
    losetup -d "$target_loop"; target_loop=""
    losetup -d "$source_loop"; source_loop=""
    rmdir "$data_mount" "$root_mount" "$boot_mount" "$source_boot_mount" 2>/dev/null || true
    data_mount=""; root_mount=""; boot_mount=""; source_boot_mount=""
    mv -f "$ab_image_path" "$image_path"
    ab_image_path=""
    echo "Created A/B image layout: ${ab_boot_partition_mb}MiB boot slots, ${ab_root_partition_mb}MiB roots, ${ab_factory_partition_mb}MiB factory reserve, data remainder"
}

if [ "$ab_layout" = 1 ]; then
    finalize_ab_layout
else
    [ -x "$data_skeleton_script" ] || { echo "ERROR: data skeleton script is not executable: $data_skeleton_script" >&2; exit 1; }
    finalize_single_layout
fi
