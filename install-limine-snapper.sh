#!/usr/bin/env bash
set -Eeuo pipefail

# Interactive UEFI installer for Ubuntu + Btrfs + Snapper.
# Installs Limine alongside GRUB; it does not overwrite the fallback EFI loader.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UPDATER_SOURCE="$SCRIPT_DIR/update-limine-snapshots.sh"
RESTORE_SOURCE="$SCRIPT_DIR/limine-snapper-restore.sh"
RESTORE_INITRAMFS_SOURCE="$SCRIPT_DIR/limine-snapper-restore-initramfs.sh"
RESTORE_BUILDER_SOURCE="$SCRIPT_DIR/build-limine-snapper-restore-initrd.sh"
CONFIG_FILE=/etc/limine-snapper.conf
INSTALL_DIR=/usr/local/sbin
EFI_DIR_NAME=ubuntu-limine

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
ask() { local prompt="$1" default="$2" answer; read -r -p "$prompt [$default]: " answer; printf '%s' "${answer:-$default}"; }

[[ $EUID -eq 0 ]] || die "Run with sudo: sudo $0"
[[ -f "$UPDATER_SOURCE" ]] || die "Place update-limine-snapshots.sh beside this installer."
[[ -f "$RESTORE_SOURCE" ]] || die "Place limine-snapper-restore.sh beside this installer."
[[ -f "$RESTORE_INITRAMFS_SOURCE" && -f "$RESTORE_BUILDER_SOURCE" ]] || die "Place both restore initramfs scripts beside this installer."
[[ -d /sys/firmware/efi ]] || die "This installer currently supports UEFI installations only."

MISSING=()
for cmd in findmnt lsblk blkid btrfs snapper efibootmgr curl jq tar mkinitramfs; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if ((${#MISSING[@]})); then
    say "Installing required packages: ${MISSING[*]}"
    apt-get update
    apt-get install -y btrfs-progs snapper efibootmgr curl jq initramfs-tools
fi
if ! command -v whiptail >/dev/null 2>&1 && ! command -v dialog >/dev/null 2>&1; then
    say "Installing whiptail for interactive selection menus"
    apt-get update
    apt-get install -y whiptail
fi

[[ "$(findmnt -no FSTYPE /)" == btrfs ]] || die "The currently mounted root filesystem is not Btrfs."

# Prefer graphical/text selection menus; numbered fallback works over SSH too.
menu_select() {
    local title="$1" prompt="$2" default="${3:-}"; shift 3
    local -a items=("$@")
    local choice=""
    if command -v whiptail >/dev/null 2>&1; then
        choice=$(whiptail --title "$title" --default-item "$default" --menu "$prompt" 22 100 14 "${items[@]}" 3>&1 1>&2 2>&3) || die "Selection cancelled."
    elif command -v dialog >/dev/null 2>&1; then
        choice=$(dialog --stdout --title "$title" --default-item "$default" --menu "$prompt" 22 100 14 "${items[@]}") || die "Selection cancelled."
    else
        echo "$title" >&2
        echo "$prompt" >&2
        local i
        for ((i=0; i<${#items[@]}; i+=2)); do printf '  %s) %s\n' "$items[i]" "$items[i+1]" >&2; done
        read -r -p "Select [${default:-1}]: " choice
        choice=${choice:-$default}
    fi
    printf '%s' "$choice"
}

say "Discovering storage devices and mount points"

# EFI candidates must already be mounted FAT filesystems. This avoids guessing
# mount paths or accidentally writing to an unmounted directory on the root FS.
ESP_ITEMS=()
while IFS='|' read -r dev fstype size label uuid mnt; do
    [[ "$fstype" == vfat && -n "$mnt" ]] || continue
    desc="$dev | $size | ${label:-no-label} | $mnt"
    ESP_ITEMS+=("$mnt" "$desc")
done < <(lsblk -rpno NAME,FSTYPE,SIZE,LABEL,UUID,MOUNTPOINTS | awk 'BEGIN{OFS="|"} {print $1,$2,$3,$4,$5,$6}')

# Also include common EFI mount paths if findmnt knows about them.
if ((${#ESP_ITEMS[@]} == 0)); then
    die "No mounted FAT EFI partition found. Mount your EFI System Partition, then rerun."
fi
ESP_CANDIDATE=""
for p in /boot/efi /efi /boot; do
    for ((i=0; i<${#ESP_ITEMS[@]}; i+=2)); do [[ "${ESP_ITEMS[i]}" == "$p" ]] && ESP_CANDIDATE="$p"; done
    [[ -n "$ESP_CANDIDATE" ]] && break
done
[[ -n "$ESP_CANDIDATE" ]] || ESP_CANDIDATE="${ESP_ITEMS[0]}"
ESP_MOUNT=$(menu_select "EFI System Partition" "Select the mounted EFI System Partition:" "$ESP_CANDIDATE" "${ESP_ITEMS[@]}")
[[ "$(findmnt -no FSTYPE "$ESP_MOUNT" 2>/dev/null || true)" == vfat ]] || die "$ESP_MOUNT is not a mounted FAT filesystem."

# Offer discovered Btrfs block devices, showing size/label/mountpoint.
BTRFS_ITEMS=()
while IFS='|' read -r dev size label uuid mnts; do
    [[ -n "$dev" ]] || continue
    desc="$dev | $size | ${label:-no-label} | ${mnts:-not-mounted}"
    BTRFS_ITEMS+=("$dev" "$desc")
done < <(lsblk -rpno NAME,FSTYPE,SIZE,LABEL,UUID,MOUNTPOINTS | awk '$2=="btrfs" {printf "%s|%s|%s|%s|%s\n",$1,$3,$4,$5,$6}')
((${#BTRFS_ITEMS[@]})) || die "No Btrfs block devices discovered."
ROOT_SOURCE=$(findmnt -no SOURCE / | sed 's/\[.*$//')
root_default="$ROOT_SOURCE"
found_root=0
for ((i=0; i<${#BTRFS_ITEMS[@]}; i+=2)); do [[ "${BTRFS_ITEMS[i]}" == "$ROOT_SOURCE" ]] && found_root=1; done
((found_root)) || root_default="${BTRFS_ITEMS[0]}"
ROOT_SOURCE=$(menu_select "Btrfs Root Device" "Select the Btrfs device containing the currently running Ubuntu root:" "$root_default" "${BTRFS_ITEMS[@]}")

# Select how the kernel should identify the root block device. UUID/PARTUUID
# are offered as choices, but device path is available and can be selected.
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_SOURCE" 2>/dev/null || true)
ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$ROOT_SOURCE" 2>/dev/null || true)
ROOT_ID_ITEMS=("$ROOT_SOURCE" "Device path: $ROOT_SOURCE")
[[ -n "$ROOT_UUID" ]] && ROOT_ID_ITEMS+=("UUID=$ROOT_UUID" "Filesystem UUID: $ROOT_UUID")
[[ -n "$ROOT_PARTUUID" ]] && ROOT_ID_ITEMS+=("PARTUUID=$ROOT_PARTUUID" "Partition UUID: $ROOT_PARTUUID")
ROOT_ARGUMENT=$(menu_select "Kernel Root Argument" "Choose how Limine passes the root device to Linux:" "$ROOT_SOURCE" "${ROOT_ID_ITEMS[@]}")

ROOT_FSROOT=$(findmnt -no FSROOT /)
if [[ "$ROOT_FSROOT" == / || -z "$ROOT_FSROOT" ]]; then
    ROOT_SUBVOL_FLAGS=subvolid=5
else
    ROOT_SUBVOL_FLAGS="subvol=${ROOT_FSROOT#/}"
fi
ROOT_SUBVOL_ITEMS=(
    "$ROOT_SUBVOL_FLAGS" "Currently running root: $ROOT_FSROOT"
    "subvolid=5" "Btrfs top-level (only choose if Ubuntu root is top-level)"
)
ROOT_SUBVOL_FLAGS=$(menu_select "Ubuntu Root Subvolume" "Select the subvolume used by the currently running Ubuntu installation:" "$ROOT_SUBVOL_FLAGS" "${ROOT_SUBVOL_ITEMS[@]}")

say "Snapper configuration"
# Snapper 0.10 (including Ubuntu packages) commonly stores config files
# without a .conf suffix. Use Snapper itself as the authoritative config list.
SNAP_CONFIGS=()
while IFS= read -r c; do
    [[ -n "$c" && "$c" != Config && "$c" != -* ]] || continue
    [[ -f "/etc/snapper/configs/$c" || -f "/etc/snapper/configs/$c.conf" ]] || continue
    SNAP_CONFIGS+=("$c")
done < <(snapper list-configs 2>/dev/null | awk -F'|' 'NR>2 {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1); if ($1 != "") print $1}')
((${#SNAP_CONFIGS[@]})) || die "snapper list-configs returned no usable configurations. Check /etc/snapper/configs/."

snapper_config_file() {
    local name="$1"
    if [[ -f "/etc/snapper/configs/$name" ]]; then
        printf '%s' "/etc/snapper/configs/$name"
    elif [[ -f "/etc/snapper/configs/$name.conf" ]]; then
        printf '%s' "/etc/snapper/configs/$name.conf"
    else
        return 1
    fi
}
read_config_value() {
    local file="$1" key="$2"
    awk -F= -v key="$key" '$1 == key {sub(/^[^=]*=/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); sub(/^\"/, ""); sub(/\"$/, ""); print; exit}' "$file"
}
SNAP_ITEMS=()
for c in "${SNAP_CONFIGS[@]}"; do
    cfg_file=$(snapper_config_file "$c")
    subvol=$(read_config_value "$cfg_file" SUBVOLUME)
    snapdir_setting=$(read_config_value "$cfg_file" SNAPSHOT_DIRECTORY)
    snapdir_setting=${snapdir_setting:-.snapshots}
    if [[ "$snapdir_setting" == /* ]]; then
        snapdir="$snapdir_setting"
    else
        snapdir="${subvol%/}/$snapdir_setting"
        [[ "$subvol" == / ]] && snapdir="/$snapdir_setting"
    fi
    SNAP_ITEMS+=("$c" "Config: $c | subvolume: ${subvol:-unknown} | snapshots: $snapdir")
done
SNAP_DEFAULT="${SNAP_CONFIGS[0]}"
SNAP_CONFIG=$(menu_select "Snapper Configuration" "Select the Snapper configuration to integrate with Limine:" "$SNAP_DEFAULT" "${SNAP_ITEMS[@]}")
SNAP_CFG_FILE=$(snapper_config_file "$SNAP_CONFIG") || die "Snapper config file for $SNAP_CONFIG was not found."
SNAP_SUBVOL=$(read_config_value "$SNAP_CFG_FILE" SUBVOLUME)
[[ -n "$SNAP_SUBVOL" ]] || die "Could not read SUBVOLUME from $SNAP_CFG_FILE."
SNAPSHOT_DIR_SETTING=$(read_config_value "$SNAP_CFG_FILE" SNAPSHOT_DIRECTORY)
SNAPSHOT_DIR_SETTING=${SNAPSHOT_DIR_SETTING:-.snapshots}
if [[ "$SNAPSHOT_DIR_SETTING" == /* ]]; then
    SNAPSHOT_DIR="$SNAPSHOT_DIR_SETTING"
else
    SNAPSHOT_DIR="${SNAP_SUBVOL%/}/$SNAPSHOT_DIR_SETTING"
    [[ "$SNAP_SUBVOL" == / ]] && SNAPSHOT_DIR="/$SNAPSHOT_DIR_SETTING"
fi
[[ -d "$SNAPSHOT_DIR" ]] || die "Snapper snapshot directory not found at $SNAPSHOT_DIR. Check SNAPSHOT_DIRECTORY in $SNAP_CFG_FILE."

say "Limine bootloader"
ARCH=$(uname -m)
case "$ARCH" in
    x86_64) EFI_BINARY=BOOTX64.EFI ;;
    aarch64|arm64) EFI_BINARY=BOOTAA64.EFI ;;
    *) die "Unsupported architecture: $ARCH" ;;
esac
if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    echo "WARNING: Secure Boot is enabled. The upstream Limine EFI binary is not signed for your machine."
    read -r -p "Continue anyway? You will need to disable Secure Boot or sign/enroll the binary. [y/N] " sb
    [[ "$sb" =~ ^[Yy]$ ]] || die "Cancelled because Secure Boot is enabled."
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ASSET_URL=$(curl -fsSL https://api.github.com/repos/Limine-Bootloader/Limine/releases/latest | jq -r '.assets[] | select(.name=="limine-binary.tar.xz") | .browser_download_url' | head -n1)
[[ -n "$ASSET_URL" && "$ASSET_URL" != null ]] || die "Could not locate the official Limine binary release asset."
curl -fL "$ASSET_URL" -o "$WORK/limine-binary.tar.xz"
tar -xf "$WORK/limine-binary.tar.xz" -C "$WORK"
EFI_BINARY_PATH=$(find "$WORK" -type f -name "$EFI_BINARY" -print -quit)
[[ -n "$EFI_BINARY_PATH" ]] || die "$EFI_BINARY not found in the official binary archive."

EFI_DIR="$ESP_MOUNT/EFI/$EFI_DIR_NAME"
mkdir -p "$EFI_DIR"
if [[ -f "$EFI_DIR/$EFI_BINARY" ]]; then cp -a "$EFI_DIR/$EFI_BINARY" "$EFI_DIR/$EFI_BINARY.backup.$(date +%Y%m%d-%H%M%S)"; fi
install -m 0644 "$EFI_BINARY_PATH" "$EFI_DIR/$EFI_BINARY"

# Preserve current kernel command-line options except root/rootflags and transient boot image fields.
EXTRA_CMDLINE=$(tr ' ' '\n' </proc/cmdline | { grep -Ev '^(root|rootflags|BOOT_IMAGE|initrd)=' || true; } | paste -sd' ' -)
EXTRA_CMDLINE=$(ask "Additional kernel command-line parameters" "$EXTRA_CMDLINE")
ESP_MOUNT=$(realpath "$ESP_MOUNT")
CLONE_BASE=".limine-snapshots/$SNAP_CONFIG"

install -d "$INSTALL_DIR"
install -m 0755 "$UPDATER_SOURCE" "$INSTALL_DIR/update-limine-snapshots"
install -m 0755 "$RESTORE_SOURCE" "$INSTALL_DIR/limine-snapper-restore"
install -m 0755 "$RESTORE_BUILDER_SOURCE" "$INSTALL_DIR/build-limine-snapper-restore-initrd"
install -d /usr/share/limine-snapper
install -m 0755 "$RESTORE_INITRAMFS_SOURCE" /usr/share/limine-snapper/restore-initramfs
cat >"$CONFIG_FILE" <<CFG
# Generated by install-limine-snapper.sh. Edit values here or rerun installer.
ESP_MOUNT=$(printf '%q' "$ESP_MOUNT")
EFI_DIR_NAME=$(printf '%q' "$EFI_DIR_NAME")
EFI_BINARY=$(printf '%q' "$EFI_BINARY")
ROOT_DEVICE=$(printf '%q' "$ROOT_SOURCE")
ROOT_ARGUMENT=$(printf '%q' "$ROOT_ARGUMENT")
ROOT_SUBVOL_FLAGS=$(printf '%q' "$ROOT_SUBVOL_FLAGS")
ROOT_SUBVOL_PATH=$(printf '%q' "$ROOT_FSROOT")
SNAPPER_CONFIG=$(printf '%q' "$SNAP_CONFIG")
SNAPSHOT_DIR=$(printf '%q' "$SNAPSHOT_DIR")
CLONE_BASE=$(printf '%q' "$CLONE_BASE")
EXTRA_CMDLINE=$(printf '%q' "$EXTRA_CMDLINE")
CFG
chmod 0600 "$CONFIG_FILE"

# Create a Limine config if none exists; updater owns only its marked generated block.
LIMINE_CONF="$EFI_DIR/limine.conf"
if [[ ! -f "$LIMINE_CONF" ]]; then
    cat >"$LIMINE_CONF" <<'CFG'
timeout: 5
default_entry: 1
remember_last_entry: yes
CFG
else
    cp -a "$LIMINE_CONF" "$LIMINE_CONF.backup.$(date +%Y%m%d-%H%M%S)"
fi

# Create (or reuse) the Limine UEFI entry, then place it first in BootOrder.
# Existing boot entries are retained in their original relative order.
ESP_SOURCE=$(findmnt -no SOURCE "$ESP_MOUNT" | sed 's/\[.*$//')
ESP_DISK=$(lsblk -no PKNAME "$ESP_SOURCE" | head -n1)
ESP_PART=$(lsblk -no PARTN "$ESP_SOURCE" | head -n1)
[[ -n "$ESP_DISK" && -n "$ESP_PART" ]] || die "Could not determine the parent disk/partition for $ESP_SOURCE."

EFI_LOADER_PATH="\\EFI\\$EFI_DIR_NAME\\$EFI_BINARY"
EFIBOOT_BEFORE=$(efibootmgr -v) || die "efibootmgr could not read UEFI boot entries. Are EFI variables available?"
LIMINE_ENTRY=$(printf '%s\n' "$EFIBOOT_BEFORE" | grep -Fi "$EFI_LOADER_PATH" | sed -n '1{s/^Boot\([[:xdigit:]]\{4\}\).*/\1/p;}')

if [[ -z "$LIMINE_ENTRY" ]]; then
    say "Creating Ubuntu Limine UEFI entry"
    efibootmgr --create-only --disk "/dev/$ESP_DISK" --part "$ESP_PART" --label "Ubuntu Limine" --loader "$EFI_LOADER_PATH" || die "Failed to create the Ubuntu Limine UEFI entry."
    EFIBOOT_AFTER=$(efibootmgr -v) || die "Could not read UEFI entries after creating Limine entry."
    LIMINE_ENTRY=$(printf '%s\n' "$EFIBOOT_AFTER" | grep -Fi "$EFI_LOADER_PATH" | sed -n '1{s/^Boot\([[:xdigit:]]\{4\}\).*/\1/p;}')
fi
[[ "$LIMINE_ENTRY" =~ ^[[:xdigit:]]{4}$ ]] || die "Could not identify the Ubuntu Limine UEFI boot number. Run 'sudo efibootmgr -v' and inspect the Ubuntu Limine entry."

CURRENT_BOOT_ORDER=$(printf '%s\n' "${EFIBOOT_AFTER:-$EFIBOOT_BEFORE}" | sed -n 's/^BootOrder: *//p' | head -n1 | tr '[:lower:]' '[:upper:]')
LIMINE_ENTRY=${LIMINE_ENTRY^^}
NEW_BOOT_ORDER="$LIMINE_ENTRY"
if [[ -n "$CURRENT_BOOT_ORDER" ]]; then
    IFS=',' read -r -a ORDER_ITEMS <<< "$CURRENT_BOOT_ORDER"
    for boot_id in "${ORDER_ITEMS[@]}"; do
        boot_id=${boot_id^^}
        [[ "$boot_id" =~ ^[[:xdigit:]]{4}$ ]] || continue
        [[ "$boot_id" == "$LIMINE_ENTRY" ]] && continue
        NEW_BOOT_ORDER+=",$boot_id"
    done
fi
say "Setting Ubuntu Limine first in UEFI BootOrder"
efibootmgr --bootorder "$NEW_BOOT_ORDER" || die "Failed to update UEFI BootOrder. The Limine entry exists, but firmware may reject boot-order changes."

# Periodic sync catches Snapper snapshots created by GUI tools and kernel updates.
cat >/etc/systemd/system/limine-snapper-update.service <<'UNIT'
[Unit]
Description=Update Limine entries for Ubuntu and Snapper snapshots
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/update-limine-snapshots
UNIT
cat >/etc/systemd/system/limine-snapper-update.timer <<'UNIT'
[Unit]
Description=Periodically synchronize Limine Snapper entries
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now limine-snapper-update.timer

# Also refresh after Debian/Ubuntu kernel package operations.
for hookdir in /etc/kernel/postinst.d /etc/kernel/postrm.d; do
    mkdir -p "$hookdir"
    cat >"$hookdir/zz-limine-snapper" <<'HOOK'
#!/bin/sh
/usr/local/sbin/update-limine-snapshots >/var/log/limine-snapper-update.log 2>&1 || true
HOOK
    chmod 0755 "$hookdir/zz-limine-snapper"
done

say "Generating initial Limine menu"
"$INSTALL_DIR/update-limine-snapshots"

cat <<EOF

Installation files:
  EFI loader: $EFI_DIR/$EFI_BINARY
  Limine config: $LIMINE_CONF
  Settings: $CONFIG_FILE
  Updater: $INSTALL_DIR/update-limine-snapshots
  Restore helper: $INSTALL_DIR/limine-snapper-restore
  Restore initramfs builder: $INSTALL_DIR/build-limine-snapper-restore-initrd
  Restore initramfs script: /usr/share/limine-snapper/restore-initramfs

The 'Ubuntu Limine' UEFI entry is now first in BootOrder. Existing entries, including GRUB, were preserved after it.
GRUB has not been removed. If your firmware ignores BootOrder, select Limine once from its boot menu.
Secure Boot must be disabled unless you sign/enroll the Limine EFI binary.
EOF
