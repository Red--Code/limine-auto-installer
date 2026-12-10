#!/bin/sh
# Runs from initramfs local-premount, before the installed root is mounted.
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac

CONF=/conf/limine-snapper-restore.conf
[ -r "$CONF" ] || exit 0
. "$CONF"

SNAP_ID=""
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        limine_snapper_restore=*) SNAP_ID=${arg#*=} ;;
    esac
done
[ -n "$SNAP_ID" ] || exit 0
case "$SNAP_ID" in *[!0-9]*|'') echo "Invalid Snapper restore ID: $SNAP_ID" >/dev/console; panic "Invalid restore ID";; esac

exec >/dev/console 2>&1
echo
echo "============================================================"
echo " LIMINE / SNAPPER IN-PLACE ROOT RESTORE"
echo "============================================================"
echo "Selected Snapper snapshot: $SNAP_ID"
echo "Target root subvolume: $ROOT_SUBVOL_PATH"
echo
echo "WARNING: This permanently DELETES the existing root subvolume."
echo "The current root will NOT be backed up or preserved."
echo "The selected Snapper snapshot will be recreated as a writable root."
echo
printf 'Type RESTORE to permanently replace the root: '
read answer
[ "$answer" = RESTORE ] || { echo "Restore cancelled; no filesystem changes made."; panic "Restore cancelled"; }

fail() { echo "RESTORE FAILED: $*" ; panic "$*"; }
[ -b "$ROOT_DEVICE" ] || fail "Root block device is unavailable: $ROOT_DEVICE"

case "$ROOT_SUBVOL_PATH" in
    /*) TARGET_REL=${ROOT_SUBVOL_PATH#/} ;;
    *) TARGET_REL=$ROOT_SUBVOL_PATH ;;
esac
case "/$TARGET_REL/" in *"/../"*|*"/./"*) fail "Unsafe root subvolume path";; esac
case "$TARGET_REL" in "$CLONE_BASE"/*) ;; *) fail "Configured root path is not inside CLONE_BASE";; esac

case "$SNAPSHOT_DIR" in
    /*) SNAP_DIR_REL=${SNAPSHOT_DIR#/} ;;
    *) SNAP_DIR_REL=$SNAPSHOT_DIR ;;
esac
case "/$SNAP_DIR_REL/" in *"/../"*|*"/./"*) fail "Unsafe Snapper directory path";; esac

TOP=/run/limine-snapper-restore
mkdir -p "$TOP"
mount -t btrfs -o subvolid=5 "$ROOT_DEVICE" "$TOP" || fail "Cannot mount Btrfs top-level"

mount_nested() {
    rel="$1"
    [ -n "$rel" ] || return 0
    path="$TOP/$rel"
    mkdir -p "$path"
    if btrfs subvolume show "$path" >/dev/null 2>&1; then
        mount -t btrfs -o "subvol=$rel" "$ROOT_DEVICE" "$path" || fail "Cannot mount nested subvolume $rel"
    fi
}
mount_nested "$SNAP_DIR_REL"
CLONE_TOP=${CLONE_BASE%%/*}
mount_nested "$CLONE_TOP"

SOURCE="$TOP/$SNAP_DIR_REL/$SNAP_ID/snapshot"
TARGET="$TOP/$TARGET_REL"
[ -d "$SOURCE" ] || fail "Snapshot $SNAP_ID does not exist"
btrfs subvolume show "$SOURCE" >/dev/null 2>&1 || fail "Selected snapshot is not a Btrfs subvolume"
[ -d "$TARGET" ] || fail "Configured root subvolume does not exist"

# Refuse to delete a mounted target or a parent containing nested subvolumes.
if grep -F " $TARGET " /proc/mounts >/dev/null 2>&1; then
    fail "Target root is mounted; refusing to delete it"
fi
CHILDREN=$(btrfs subvolume list -o "$TARGET" 2>/dev/null)
[ -z "$CHILDREN" ] || fail "Target contains nested Btrfs subvolumes; refusing unsafe deletion"

btrfs subvolume show "$TARGET" >/dev/null 2>&1 || fail "Target path is not a Btrfs subvolume"
echo
echo "Deleting existing root subvolume..."
btrfs subvolume delete "$TARGET" || fail "Could not delete the existing root subvolume"
btrfs subvolume sync "$TOP" >/dev/null 2>&1 || true

echo "Creating writable root from Snapper snapshot $SNAP_ID..."
btrfs subvolume snapshot "$SOURCE" "$TARGET" || fail "Snapshot creation failed after deleting the old root"
btrfs subvolume show "$TARGET" >/dev/null 2>&1 || fail "New root subvolume verification failed"

echo
echo "SUCCESS: root subvolume replaced at $ROOT_SUBVOL_PATH"
echo "Continuing normal boot using this same root path."
echo "============================================================"
exit 0
