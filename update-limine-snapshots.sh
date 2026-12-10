#!/usr/bin/env bash
set -Eeuo pipefail

CONFIG_FILE=/etc/limine-snapper.conf
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }
[[ -r "$CONFIG_FILE" ]] || { echo "Missing $CONFIG_FILE; run install-limine-snapper.sh first." >&2; exit 1; }
# This file is root-owned and mode 0600, written by the installer.
# shellcheck disable=SC1090
source "$CONFIG_FILE"

say() { printf '[limine-snapper] %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

ESP_DIR="$ESP_MOUNT/EFI/$EFI_DIR_NAME"
LIMINE_CONF="$ESP_DIR/limine.conf"
[[ -d "$ESP_DIR" && -f "$LIMINE_CONF" ]] || die "Limine EFI directory/config not found."
[[ -d "$SNAPSHOT_DIR" ]] || die "Snapper snapshot directory missing: $SNAPSHOT_DIR"
[[ -d /boot ]] || die "/boot not found."

# Mount Btrfs top-level (subvolid=5) to create clones outside the active root subvolume.
TOP_MNT=$(mktemp -d /run/limine-snapper-top.XXXXXX)
cleanup() { mountpoint -q "$TOP_MNT" && umount "$TOP_MNT" || true; rmdir "$TOP_MNT" 2>/dev/null || true; }
trap cleanup EXIT
mount -t btrfs -o subvolid=5 "$ROOT_DEVICE" "$TOP_MNT" || die "Could not mount Btrfs top-level from $ROOT_DEVICE. For multi-device Btrfs, mount it manually and adapt ROOT_DEVICE."
CLONE_ROOT="$TOP_MNT/$CLONE_BASE"
# Snapper stores its snapshots in a top-level subvolume, not inside a root clone.
SNAPSHOT_SOURCE_DIR="$TOP_MNT/${SNAPSHOT_DIR#/}"
[[ -d "$SNAPSHOT_SOURCE_DIR" ]] || die "Top-level Snapper snapshot directory missing: $SNAPSHOT_SOURCE_DIR"
mkdir -p "$CLONE_ROOT"

# Find all available kernel/initramfs pairs, newest first.
mapfile -t ACTIVE_KERNELS < <(
    for k in /boot/vmlinuz-*; do
        [[ -f "$k" ]] || continue
        v=${k##*/vmlinuz-}
        [[ -f "/boot/initrd.img-$v" ]] && printf '%s\n' "$v"
    done | sort -Vr
)
((${#ACTIVE_KERNELS[@]})) || die "No matching /boot/vmlinuz-* and /boot/initrd.img-* pairs found."

# Build a dedicated initramfs that replaces the root before initramfs mounts it.
[[ "$ROOT_SUBVOL_PATH" != "/" && -n "$ROOT_SUBVOL_PATH" ]] || die "In-place restore requires a non-top-level ROOT_SUBVOL_PATH."
restore_root_rel=${ROOT_SUBVOL_PATH#/}
case "$restore_root_rel" in "$CLONE_BASE"/*) ;; *) die "ROOT_SUBVOL_PATH must be inside CLONE_BASE for safe in-place restore."; esac
RESTORE_VERSION=${ACTIVE_KERNELS[0]}
[[ -x /usr/local/sbin/build-limine-snapper-restore-initrd ]] || die "Restore initramfs builder is missing; rerun the updated installer."
RESTORE_INITRD=$(/usr/local/sbin/build-limine-snapper-restore-initrd "$RESTORE_VERSION")
install -m 0644 "/boot/vmlinuz-$RESTORE_VERSION" "$ESP_DIR/vmlinuz-restore-$RESTORE_VERSION"
install -m 0644 "$RESTORE_INITRD" "$ESP_DIR/initrd-restore-$RESTORE_VERSION.img"

# Build standard Ubuntu entries and snapshot entries into a temporary block.
BLOCK=$(mktemp)
trap 'rm -f "$BLOCK"; cleanup' EXIT
{
    echo '# BEGIN GENERATED LIMINE UBUNTU ENTRIES'
    for version in "${ACTIVE_KERNELS[@]}"; do
        install -m 0644 "/boot/vmlinuz-$version" "$ESP_DIR/vmlinuz-$version"
        install -m 0644 "/boot/initrd.img-$version" "$ESP_DIR/initrd.img-$version"
        echo
        echo "/Ubuntu Linux $version"
        echo '    protocol: linux'
        echo "    path: boot():/EFI/$EFI_DIR_NAME/vmlinuz-$version"
        echo "    module_path: boot():/EFI/$EFI_DIR_NAME/initrd.img-$version"
        echo "    cmdline: root=$ROOT_ARGUMENT rootfstype=btrfs rootflags=$ROOT_SUBVOL_FLAGS ro quiet splash $EXTRA_CMDLINE"
    done
    echo '# END GENERATED LIMINE UBUNTU ENTRIES'
    echo
    echo '# BEGIN GENERATED SNAPPER'
    echo
    echo '/+Snapper snapshots'
    echo '    comment: Writable Btrfs clones; original Snapper snapshots are unchanged'

    shopt -s nullglob
    snapshot_paths=("$SNAPSHOT_SOURCE_DIR"/*/snapshot)
    shopt -u nullglob
    snapshot_count=0
    restore_count=0

    for source in "${snapshot_paths[@]}"; do
        [[ -d "$source" ]] || continue
        id=$(basename "$(dirname "$source")")
        [[ "$id" =~ ^[0-9]+$ ]] || continue
        clone="$CLONE_ROOT/$id"

        if ! btrfs subvolume show "$source" >/dev/null 2>&1; then
            say "Skipping $id: source is not a Btrfs subvolume"
            continue
        fi

        echo
        echo "//Restore root from Snapper snapshot $id (DESTRUCTIVE)"
        echo '    protocol: linux'
        echo "    path: boot():/EFI/$EFI_DIR_NAME/vmlinuz-restore-$RESTORE_VERSION"
        echo "    module_path: boot():/EFI/$EFI_DIR_NAME/initrd-restore-$RESTORE_VERSION.img"
        echo "    cmdline: root=$ROOT_ARGUMENT rootfstype=btrfs rootflags=subvol=$restore_root_rel ro quiet splash limine_snapper_restore=$id $EXTRA_CMDLINE"
        ((restore_count+=1))

        if [[ ! -e "$clone" ]]; then
            say "Creating writable clone for snapshot $id"
            btrfs subvolume snapshot "$source" "$clone" >/dev/null
        elif ! btrfs subvolume show "$clone" >/dev/null 2>&1; then
            say "Skipping $id: clone destination exists but is not a Btrfs subvolume"
            continue
        fi

        # Pick the newest kernel whose module tree exists in the clone.
        versions=()
        for k in "$clone"/boot/vmlinuz-* /boot/vmlinuz-*; do
            [[ -f "$k" ]] || continue
            v=${k##*/vmlinuz-}
            [[ -d "$clone/lib/modules/$v" ]] || continue
            [[ -f "$clone/boot/initrd.img-$v" || -f "/boot/initrd.img-$v" ]] || continue
            versions+=("$v")
        done
        mapfile -t versions < <(printf '%s\n' "${versions[@]}" | sed '/^$/d' | sort -Vu | sort -Vr)
        if ((${#versions[@]} == 0)); then
            say "Skipping snapshot $id: no kernel with matching /lib/modules and initramfs"
            continue
        fi
        version=${versions[0]}

        # Prefer the currently installed pair when that version is present.
        # This avoids replacing a shared EFI initramfs with a different historical
        # initramfs from another snapshot that happens to use the same kernel version.
        kernel_source="/boot/vmlinuz-$version"
        initrd_source="/boot/initrd.img-$version"
        [[ -f "$kernel_source" ]] || kernel_source="$clone/boot/vmlinuz-$version"
        [[ -f "$initrd_source" ]] || initrd_source="$clone/boot/initrd.img-$version"
        [[ -f "$kernel_source" && -f "$initrd_source" ]] || { say "Skipping $id: kernel/initramfs files unavailable"; continue; }

        # Deduplicate kernel files by version; multiple snapshots can share them.
        install -m 0644 "$kernel_source" "$ESP_DIR/vmlinuz-$version"
        install -m 0644 "$initrd_source" "$ESP_DIR/initrd.img-$version"

        clone_rel="$CLONE_BASE/$id"
        echo
        echo "//Snapshot $id (kernel $version)"
        echo '    protocol: linux'
        echo "    path: boot():/EFI/$EFI_DIR_NAME/vmlinuz-$version"
        echo "    module_path: boot():/EFI/$EFI_DIR_NAME/initrd.img-$version"
        echo "    cmdline: root=$ROOT_ARGUMENT rootfstype=btrfs rootflags=subvol=$clone_rel ro quiet splash $EXTRA_CMDLINE"
        ((snapshot_count+=1))
    done
    echo
    echo '# END GENERATED SNAPPER'
    say "Generated $snapshot_count writable snapshot entries and $restore_count destructive in-place restore entries."
} >"$BLOCK"

# Preserve all user config outside the two managed marker blocks.
NEW_CONFIG=$(mktemp "$ESP_DIR/limine.conf.XXXXXX")
awk '
    /^# BEGIN GENERATED LIMINE UBUNTU ENTRIES$/ {skip=1; next}
    /^# END GENERATED LIMINE UBUNTU ENTRIES$/ {skip=0; next}
    /^# BEGIN GENERATED SNAPPER$/ {skip=1; next}
    /^# END GENERATED SNAPPER$/ {skip=0; next}
    !skip {print}
' "$LIMINE_CONF" >"$NEW_CONFIG"
cat "$BLOCK" >>"$NEW_CONFIG"
chmod --reference="$LIMINE_CONF" "$NEW_CONFIG"
chown --reference="$LIMINE_CONF" "$NEW_CONFIG"
mv "$NEW_CONFIG" "$LIMINE_CONF"

say "Updated $LIMINE_CONF"
