#!/usr/bin/env bash
set -Eeuo pipefail
CONFIG_FILE=/etc/limine-snapper.conf
[ "$EUID" -eq 0 ] || { echo "Run with sudo: sudo limine-snapper-restore" >&2; exit 1; }
[ -r "$CONFIG_FILE" ] || { echo "Missing $CONFIG_FILE; run the updated installer first." >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG_FILE"
say(){ printf '\n[limine-snapper-restore] %s\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
[ "$(findmnt -no FSTYPE /)" = btrfs ] || die "Running root is not Btrfs."
[ -b "$ROOT_DEVICE" ] || die "ROOT_DEVICE is unavailable: $ROOT_DEVICE"
[ -d "$ESP_MOUNT" ] || die "ESP_MOUNT is unavailable."
LIMINE_CONF="$ESP_MOUNT/EFI/$EFI_DIR_NAME/limine.conf"
[ -f "$LIMINE_CONF" ] || die "Limine config not found: $LIMINE_CONF"
TOP_MNT=$(mktemp -d /run/limine-snapper-restore.XXXXXX)
cleanup(){ mountpoint -q "$TOP_MNT" && umount "$TOP_MNT" || true; rmdir "$TOP_MNT" 2>/dev/null || true; }
trap cleanup EXIT
mount -t btrfs -o subvolid=5 "$ROOT_DEVICE" "$TOP_MNT" || die "Cannot mount Btrfs top-level."
SNAP_ROOT="$TOP_MNT/.snapshots"
[ -d "$SNAP_ROOT" ] || die "Snapper repository not found at $SNAP_ROOT."
CLONE_ROOT="$TOP_MNT/$CLONE_BASE"
mkdir -p "$CLONE_ROOT"
IDS=$(find "$SNAP_ROOT" -mindepth 2 -maxdepth 2 -type d -name snapshot -printf '%h\n' | sed 's#.*/##' | grep -E '^[0-9]+$' | sort -n || true)
[ -n "$IDS" ] || die "No Snapper snapshots found."
echo "Snapshots for $SNAPPER_CONFIG:"
for id in $IDS; do
  info="$SNAP_ROOT/$id/info.xml"
  date_text=$(awk -F'[<>]' '/<date>/{print $3; exit}' "$info" 2>/dev/null || true)
  desc=$(awk -F'[<>]' '/<description>/{print $3; exit}' "$info" 2>/dev/null || true)
  printf '  Snapshot %-6s %s %s\n' "$id" "$date_text" "$desc"
done
read -r -p "Enter snapshot ID to restore (q to cancel): " selected
[[ "$selected" =~ ^[0-9]+$ ]] || die "Cancelled."
source_snapshot="$SNAP_ROOT/$selected/snapshot"
[ -d "$source_snapshot" ] || die "Snapshot $selected not found."
btrfs subvolume show "$source_snapshot" >/dev/null 2>&1 || die "Selected snapshot is not a Btrfs subvolume."
[ -f "$source_snapshot/etc/fstab" ] || die "Selected snapshot is missing etc/fstab."
stamp=$(date +%Y%m%d-%H%M%S)
new_rel="$CLONE_BASE/restore-$selected-$stamp"
backup_rel=".limine-snapshots/rollback-backups/root-before-$stamp"
new_root="$TOP_MNT/$new_rel"
backup_root="$TOP_MNT/$backup_rel"
echo
echo "New root: $new_rel"
echo "Read-only backup of current root: $backup_rel"
echo "Btrfs default subvolume and normal Limine entries will be changed."
read -r -p "Type RESTORE to continue: " confirm
[ "$confirm" = RESTORE ] || die "Cancelled; no changes made."
mkdir -p "$(dirname "$new_root")" "$(dirname "$backup_root")"
say "Backing up the currently running root as a read-only Btrfs snapshot"
btrfs subvolume snapshot -r / "$backup_root" >/dev/null
say "Creating a fresh writable clone of snapshot $selected"
btrfs subvolume snapshot "$source_snapshot" "$new_root" >/dev/null
mkdir -p "$new_root/.snapshots"
uuid=$(blkid -s UUID -o value "$ROOT_DEVICE")
[ -n "$uuid" ] || die "Could not read Btrfs UUID."
fstab="$new_root/etc/fstab"
touch "$fstab"
if ! awk '$2=="/.snapshots" {found=1} END{exit !found}' "$fstab"; then
  printf 'UUID=%s /.snapshots btrfs subvol=.snapshots,defaults 0 0\n' "$uuid" >> "$fstab"
fi
install -D -m 0600 "$CONFIG_FILE" "$new_root/etc/limine-snapper.conf"
for helper in update-limine-snapshots limine-snapper-restore; do
  [ ! -x "/usr/local/sbin/$helper" ] || install -D -m 0755 "/usr/local/sbin/$helper" "$new_root/usr/local/sbin/$helper"
done
new_id=$(btrfs inspect-internal rootid "$new_root")
[[ "$new_id" =~ ^[0-9]+$ ]] || die "Cannot determine new subvolume ID."
tmp_config=$(mktemp)
awk -v flags="subvol=$new_rel" -v path="/$new_rel" '
  /^ROOT_SUBVOL_FLAGS=/ {print "ROOT_SUBVOL_FLAGS='\''" flags "'\''"; flags_done=1; next}
  /^ROOT_SUBVOL_PATH=/ {print "ROOT_SUBVOL_PATH='\''" path "'\''"; path_done=1; next}
  {print}
  END {
    if (!flags_done) print "ROOT_SUBVOL_FLAGS='\''" flags "'\''"
    if (!path_done) print "ROOT_SUBVOL_PATH='\''" path "'\''"
  }
' "$CONFIG_FILE" > "$tmp_config"
install -m 0600 "$tmp_config" "$CONFIG_FILE"
rm -f "$tmp_config"
install -m 0600 "$CONFIG_FILE" "$new_root/etc/limine-snapper.conf"
say "Setting Btrfs default subvolume to ID $new_id"
btrfs subvolume set-default "$new_id" "$TOP_MNT"
say "Regenerating Limine entries"
[ -x /usr/local/sbin/update-limine-snapshots ] || die "Updater missing. Default changed; Limine config may need manual repair."
/usr/local/sbin/update-limine-snapshots || die "Updater failed after changing default. New root and backup were retained."
say "Rollback prepared. Reboot to start the restored system."
echo "New root: $new_rel (ID $new_id)"
echo "Previous root backup: $backup_rel"
echo "The currently running root remains mounted until reboot."
