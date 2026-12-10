#!/usr/bin/env bash
set -Eeuo pipefail
echo 'The old online restore helper has been retired.'
echo 'In-place restoration is now performed from the Limine boot menu, before the root filesystem is mounted.'
echo
echo 'Refreshing Limine entries...'
exec /usr/local/sbin/update-limine-snapshots
