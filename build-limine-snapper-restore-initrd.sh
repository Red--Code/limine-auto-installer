#!/usr/bin/env bash
set -Eeuo pipefail
CONFIG_FILE=/etc/limine-snapper.conf
[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
[[ -r "$CONFIG_FILE" ]] || { echo "Missing $CONFIG_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG_FILE"
VERSION=${1:-}
[[ -n "$VERSION" && -d "/lib/modules/$VERSION" ]] || { echo "Usage: $0 KERNEL_VERSION (matching /lib/modules entry required)" >&2; exit 1; }
command -v mkinitramfs >/dev/null || { echo "mkinitramfs is missing; install initramfs-tools." >&2; exit 1; }
command -v btrfs >/dev/null || { echo "btrfs-progs is missing." >&2; exit 1; }
OUT="/boot/initrd.img-limine-restore-$VERSION"
if [[ -f "$OUT" && "$OUT" -nt "$CONFIG_FILE" && "$OUT" -nt "$0" && "$OUT" -nt /usr/share/limine-snapper/restore-initramfs ]]; then
    echo "$OUT"
    exit 0
fi

CONF_DIR=/etc/initramfs-tools-limine-snapper
rm -rf "$CONF_DIR"
mkdir -p "$CONF_DIR"
cp -a /etc/initramfs-tools/. "$CONF_DIR/"
echo btrfs >> "$CONF_DIR/modules"
mkdir -p "$CONF_DIR/hooks" "$CONF_DIR/scripts/local-premount"
install -m 0755 /usr/share/limine-snapper/restore-initramfs "$CONF_DIR/scripts/local-premount/limine-snapper-restore"

cat >"$CONF_DIR/limine-snapper-restore.conf" <<CFG
ROOT_DEVICE=$(printf '%q' "$ROOT_DEVICE")
ROOT_SUBVOL_PATH=$(printf '%q' "$ROOT_SUBVOL_PATH")
SNAPSHOT_DIR=$(printf '%q' "$SNAPSHOT_DIR")
CLONE_BASE=$(printf '%q' "$CLONE_BASE")
CFG

cat >"$CONF_DIR/hooks/limine-snapper-restore" <<'HOOK'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac
. /usr/share/initramfs-tools/hook-functions
BTRFS_BIN=$(command -v btrfs)
[ -n "$BTRFS_BIN" ] || exit 1
copy_exec "$BTRFS_BIN" /sbin
copy_file config "$CONF_DIR/limine-snapper-restore.conf" /conf/limine-snapper-restore.conf
copy_file script "$CONF_DIR/scripts/local-premount/limine-snapper-restore" /scripts/local-premount/limine-snapper-restore
HOOK
# The hook needs the generated config directory path at build time.
sed -i "s|\$CONF_DIR|$CONF_DIR|g" "$CONF_DIR/hooks/limine-snapper-restore"
chmod 0755 "$CONF_DIR/hooks/limine-snapper-restore"

TMP="$OUT.tmp"
rm -f "$TMP"
mkinitramfs -d "$CONF_DIR" -o "$TMP" "$VERSION"
install -m 0644 "$TMP" "$OUT"
rm -f "$TMP"
echo "$OUT"
