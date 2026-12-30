#!/usr/bin/env bash
# Watches nginx status pings from the installer and marks machines as done,
# so a headless PXE-first machine boots its local disk after installing
# instead of reinstalling itself. Delete $HTTP_ROOT/done/<mac> to reinstall.
set -u
http_root=${1:?usage: slackware-pxe-watcher.sh HTTP_ROOT}
log_file=/var/log/nginx/slackware-pxe-status.log
mkdir -p "$http_root/done"
touch "$log_file"
echo "watching $log_file, done dir $http_root/done"
tail -F -n 0 "$log_file" | while read -r line; do
    path=$(printf '%s\n' "$line" | grep -oE '/status/[0-9a-f:]{17}/[a-z-]+' | head -n 1)
    [ -n "$path" ] || continue
    mac=$(printf '%s' "$path" | cut -d/ -f3)
    stage=$(printf '%s' "$path" | cut -d/ -f4)
    echo "installer $mac: $stage"
    if [ "$stage" = done ]; then
        touch "$http_root/done/$mac"
        echo "marked $mac done; it will boot from local disk next PXE"
    fi
done
