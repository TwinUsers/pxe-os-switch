#!/usr/bin/env bash
# Install-complete watcher: when an armed install finishes, revert
# the PXE server to probe mode so the target does not reinstall
# itself on its next PXE boot.
#
# switch.sh --install arms this (token + state in
# /etc/pxe-os-switch/, unit pxe-probe-watcher.service). The installer
# GETs /pxe-done/<token> at the end of the install; nginx logs it to
# /var/log/nginx/pxe-done.log. OSes with a status endpoint
# (arch/alpine/nixos/netbsd) also ping /status/<mac>/done, which
# counts too while armed. Either trigger runs pxe-revert-probe.sh
# (same directory as this script), which re-runs the OS setup in
# probe mode and disarms. A wrong token is ignored.
#
# Test overrides: PXE_DONE_LOG, PXE_STATUS_LOGS (space-separated
# list), PXE_TOKEN_FILE, PXE_REVERT_SCRIPT.
set -u

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
done_log=${PXE_DONE_LOG:-/var/log/nginx/pxe-done.log}
token_file=${PXE_TOKEN_FILE:-/etc/pxe-os-switch/done-token}
revert_script=${PXE_REVERT_SCRIPT:-$script_dir/pxe-revert-probe.sh}

logs=("$done_log")
if [ -n "${PXE_STATUS_LOGS+set}" ]; then
    # Explicit list (tests): tail -F waits for files to appear.
    # shellcheck disable=SC2206
    [ -n "$PXE_STATUS_LOGS" ] && logs+=($PXE_STATUS_LOGS)
else
    for f in /var/log/nginx/arch-pxe-status.log \
             /var/log/nginx/alpine-pxe-status.log \
             /var/log/nginx/nixos-pxe-status.log \
             /var/log/nginx/netbsd-pxe-status.log; do
        [ -e "$f" ] && logs+=("$f")
    done
fi

# tail -F copes with a missing file, but create the callback log up
# front so nginx and tail agree on the same inode from the start.
touch "$done_log" 2>/dev/null || true
echo "pxe-probe-watcher: watching ${logs[*]} (token file $token_file)"

coproc TAIL { tail -n 0 -F "${logs[@]}"; }
while IFS= read -r line <&"${TAIL[0]}"; do
    # Only an armed install counts; re-read the token per line so a
    # disarm/re-arm is honoured without restarting the watcher.
    [ -f "$token_file" ] || continue
    token=$(tr -d '[:space:]' < "$token_file")
    [ -n "$token" ] || continue
    trigger=
    case "$line" in
        *"/pxe-done/$token"*) trigger="callback /pxe-done/<token>" ;;
        *)
            if printf '%s\n' "$line" | grep -qE '/status/[0-9a-fA-F:]{17}/done([/?" ]|$)'; then
                trigger="status done ping"
            fi
            ;;
    esac
    [ -n "$trigger" ] || continue
    echo "pxe-probe-watcher: install complete ($trigger); reverting PXE to probe in 2s"
    kill "$TAIL_PID" 2>/dev/null || true
    sleep 2
    "$revert_script"
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "pxe-probe-watcher: pxe-revert-probe.sh failed (rc=$rc); still armed, see its log above" >&2
    fi
    exit $rc
done
echo "pxe-probe-watcher: log tail ended unexpectedly" >&2
exit 1
