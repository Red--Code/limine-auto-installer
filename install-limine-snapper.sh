
#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# Ubuntu Limine + Snapper installer
#
# Target:
#   UEFI
#   Btrfs root: /dev/nvme0n1p2
#   Btrfs root subvolume: ID 5
#   EFI: /boot/efi
#   Snapper config: Ario_Tek1
#
# Limine kernel/initramfs paths use boot()
# GRUB is preserved.
# ============================================================

[[ $EUID -eq 0 ]] || {
    echo "ERROR: Run with sudo bash."
    exit 1
}

LOG="/var/log/limine-snapper-install.log"
exec > >(tee -a "$LOG") 2>&1

die() {
    echo "ERROR: $*" >&2
    exit 1
}

echo "=========================================="
echo " Ubuntu Limine + Snapper Installer"
echo "=========================================="

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

ROOT_DEVICE="/dev/nvme0n1p2"
ROOT_SUBVOL="5"

ESP="/boot/efi"
LIMINE_DIR="$ESP/EFI/ubuntu-limine"
SNAPPER_CONFIG="Ario_Tek1"

# ------------------------------------------------------------
# Preflight checks
# ------------------------------------------------------------

[[ -d /sys/firmware/efi ]] ||
    die "System is not booted in UEFI mode."

[[ "$(uname -m)" == "x86_64" ]] ||
    die "Only x86_64 is supported."

[[ -b "$ROOT_DEVICE" ]] ||
    die "Root device $ROOT_DEVICE does not exist."

[[ "$(findmnt -nro FSTYPE /)" == "btrfs" ]] ||
    die "Root filesystem is not Btrfs."

[[ "$(findmnt -nro SOURCE /)" == "$ROOT_DEVICE" ]] ||
    die "Root device does not match expected $ROOT_DEVICE."

[[ "$(findmnt -nro OPTIONS /)" == *"subvolid=5"* ]] ||
    die "Expected Btrfs root subvolume ID 5."

[[ -f "/etc/snapper/configs/$SNAPPER_CONFIG" ]] ||
    die "Snapper configuration $SNAPPER_CONFIG not found."

mountpoint -q "$ESP" ||
    die "$ESP is not mounted."

[[ "$(findmnt -nro FSTYPE "$ESP")" == "vfat" ]] ||
    die "EFI partition must be FAT32."

ESP_SOURCE="$(findmnt -nro SOURCE "$ESP")"

ESP_DISK="/dev/$(lsblk -no PKNAME "$ESP_SOURCE")"
ESP_PART="$(lsblk -no PARTN "$ESP_SOURCE")"

[[ -b "$ESP_DISK" && -n "$ESP_PART" ]] ||
    die "Cannot determine EFI disk and partition."

if command -v mokutil >/dev/null 2>&1 &&
   mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    die "Secure Boot is enabled. Disable it before installing Limine."
fi

echo
echo "Root device:     $ROOT_DEVICE"
echo "Root subvolume:  $ROOT_SUBVOL"
echo "EFI mountpoint:  $ESP"
echo "EFI device:      $ESP_SOURCE"
echo "EFI disk:        $ESP_DISK"
echo "EFI partition:   $ESP_PART"
echo "Snapper config:  $SNAPPER_CONFIG"
echo

read -r -p "Continue installation? [y/N] " answer
[[ "$answer" =~ ^[Yy]$ ]] || exit 0

# ------------------------------------------------------------
# Backup
# ------------------------------------------------------------

BACKUP="/root/limine-backup-$(date +%Y%m%d-%H%M%S)"

mkdir -p "$BACKUP"

cp -a "$ESP/EFI" "$BACKUP/" 2>/dev/null || true
cp -a /etc/fstab "$BACKUP/"
cp -a /etc/default/grub "$BACKUP/" 2>/dev/null || true

echo "Backup created: $BACKUP"

# ------------------------------------------------------------
# Install dependencies
# ------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive

apt-get update

apt-get install -y \
    snapper \
    btrfs-progs \
    curl \
    jq \
    efibootmgr

# ------------------------------------------------------------
# Configure existing Snapper
# ------------------------------------------------------------

echo "Using existing Snapper configuration: $SNAPPER_CONFIG"

systemctl enable --now snapper-timeline.timer
systemctl enable --now snapper-cleanup.timer

# ------------------------------------------------------------
# APT pre/post snapshots
# ------------------------------------------------------------

cat >/usr/local/sbin/snapper-apt-pre <<'EOF'
#!/usr/bin/env bash
set -e

mkdir -p /run/snapper-apt

snapper -c Ario_Tek1 create \
    --type pre \
    --print-number \
    --description "Before APT transaction" \
    > /run/snapper-apt/pre-number
EOF

cat >/usr/local/sbin/snapper-apt-post <<'EOF'
#!/usr/bin/env bash
set -e

FILE="/run/snapper-apt/pre-number"

[[ -s "$FILE" ]] || exit 0

PRE="$(cat "$FILE")"

snapper -c Ario_Tek1 create \
    --type post \
    --pre-number "$PRE" \
    --description "After APT transaction"

rm -f "$FILE"
EOF

chmod 755 \
    /usr/local/sbin/snapper-apt-pre \
    /usr/local/sbin/snapper-apt-post

cat >/etc/apt/apt.conf.d/80snapper <<'EOF'
DPkg::Pre-Invoke {
    "if [ -x /usr/local/sbin/snapper-apt-pre ]; then /usr/local/sbin/snapper-apt-pre || echo 'Snapper pre-snapshot failed'; fi";
};

DPkg::Post-Invoke {
    "if [ -x /usr/local/sbin/snapper-apt-post ]; then /usr/local/sbin/snapper-apt-post || echo 'Snapper post-snapshot failed'; fi";
};
EOF

# ------------------------------------------------------------
# Download official Limine binary release
# ------------------------------------------------------------

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading Limine..."

RELEASE_JSON="$TMP/release.json"

curl -fsSL \
    https://api.github.com/repos/Limine-Bootloader/Limine/releases/latest \
    -o "$RELEASE_JSON"

DOWNLOAD_URL="$(
    jq -r '
      [.assets[]
       | select(.name | test("^limine-binary.*\\.tar\\.gz$"))]
      | first
      | .browser_download_url // empty
    ' "$RELEASE_JSON"
)"

[[ -n "$DOWNLOAD_URL" ]] ||
    die "Could not find Limine binary release."

curl -fL "$DOWNLOAD_URL" -o "$TMP/limine.tar.gz"

tar -xzf "$TMP/limine.tar.gz" -C "$TMP"

EFI_BINARY="$(
    find "$TMP" -type f \
        -iname "BOOTX64.EFI" |
    head -n1
)"

[[ -n "$EFI_BINARY" ]] ||
    die "BOOTX64.EFI not found in release."

# ------------------------------------------------------------
# Install Limine EFI binary
# ------------------------------------------------------------

mkdir -p "$LIMINE_DIR"

cp "$EFI_BINARY" "$LIMINE_DIR/limine_x64.efi"

chmod 644 "$LIMINE_DIR/limine_x64.efi"

# ------------------------------------------------------------
# Create Limine configuration updater
# ------------------------------------------------------------

cat >/usr/local/sbin/update-limine-config <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DEVICE="/dev/nvme0n1p2"
ROOT_SUBVOL="5"

ESP="/boot/efi"
LIMINE_DIR="$ESP/EFI/ubuntu-limine"

mkdir -p "$LIMINE_DIR"

# Find the two newest installed kernels.
mapfile -t VERSIONS < <(
    find /boot -maxdepth 1 -type f \
        -name 'vmlinuz-*' \
        -printf '%f\n' |
    sed 's/^vmlinuz-//' |
    sort -Vr |
    head -n 2
)

[[ ${#VERSIONS[@]} -gt 0 ]] ||
    {
        echo "No installed kernels found."
        exit 1
    }

# Preserve useful existing kernel arguments.
CMDLINE_EXTRA=""

if [[ -r /proc/cmdline ]]; then
    read -r -a ARGS <<< "$(cat /proc/cmdline)"

    for arg in "${ARGS[@]}"; do
        case "$arg" in
            BOOT_IMAGE=*|root=*|rootflags=*)
                continue
                ;;
        esac

        CMDLINE_EXTRA+=" $arg"
    done
fi

CMDLINE="root=$ROOT_DEVICE rootflags=subvolid=$ROOT_SUBVOL${CMDLINE_EXTRA}"

CONF="$LIMINE_DIR/limine.conf"
TEMP_CONF="$LIMINE_DIR/limine.conf.tmp"

# Remove only managed kernel copies.
find "$LIMINE_DIR" -maxdepth 1 -type f \
    \( -name 'vmlinuz-*' -o -name 'initrd.img-*' \) \
    -delete

cat >"$TEMP_CONF" <<CONFIG
timeout: 5
default_entry: 1
remember_last_entry: yes

CONFIG

for VERSION in "${VERSIONS[@]}"; do

    KERNEL="/boot/vmlinuz-$VERSION"
    INITRD="/boot/initrd.img-$VERSION"

    [[ -f "$KERNEL" ]] || continue
    [[ -f "$INITRD" ]] || continue

    echo "Copying kernel $VERSION..."

    cp "$KERNEL" "$LIMINE_DIR/"
    cp "$INITRD" "$LIMINE_DIR/"

    cat >>"$TEMP_CONF" <<CONFIG
/Ubuntu Linux $VERSION
    protocol: linux
    path: boot():/EFI/ubuntu-limine/vmlinuz-$VERSION
    module_path: boot():/EFI/ubuntu-limine/initrd.img-$VERSION
    cmdline: $CMDLINE

CONFIG

done

mv "$TEMP_CONF" "$CONF"

echo "Limine configuration updated."
EOF

chmod 755 /usr/local/sbin/update-limine-config

# ------------------------------------------------------------
# Initial kernel synchronization
# ------------------------------------------------------------

/usr/local/sbin/update-limine-config

# ------------------------------------------------------------
# Kernel update hooks
# ------------------------------------------------------------

cat >/etc/kernel/postinst.d/zz-update-limine <<'EOF'
#!/usr/bin/env bash
/usr/local/sbin/update-limine-config
EOF

cat >/etc/kernel/postrm.d/zz-update-limine <<'EOF'
#!/usr/bin/env bash
/usr/local/sbin/update-limine-config
EOF

chmod 755 \
    /etc/kernel/postinst.d/zz-update-limine \
    /etc/kernel/postrm.d/zz-update-limine

# ------------------------------------------------------------
# Register UEFI entry
# Do not modify BootOrder.
# ------------------------------------------------------------

efibootmgr -C \
    -d "$ESP_DISK" \
    -p "$ESP_PART" \
    -L "Ubuntu Limine" \
    -l '\EFI\ubuntu-limine\limine_x64.efi'

# ------------------------------------------------------------
# Finish
# ------------------------------------------------------------

echo
echo "=========================================="
echo " Installation completed!"
echo "=========================================="

echo
echo "Limine EFI:"
echo "$LIMINE_DIR/limine_x64.efi"

echo
echo "Limine config:"
cat "$LIMINE_DIR/limine.conf"

echo
echo "EFI contents:"
ls -lh "$LIMINE_DIR"

echo
echo "Snapper snapshots:"
snapper -c "$SNAPPER_CONFIG" list

echo
echo "UEFI boot entries:"
efibootmgr -v

echo
echo "GRUB has NOT been removed."
echo "UEFI BootOrder has NOT been changed."
echo
echo "Reboot only after checking the generated configuration."

