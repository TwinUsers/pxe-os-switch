#!/usr/bin/env bash
# Revert the PXE server to probe mode after an armed install
# completes. Run by pxe-probe-watcher.sh; safe to run by hand.
#
# Reads the state switch.sh --install saved in
# /etc/pxe-os-switch/state (shell-quoted KEY=VALUE, 0600: it holds
# the password hashes) and re-runs that OS's setup-server.sh with
# ALLOW_INSTALL=0 and no callback URL, so the next PXE boot is a
# harmless probe. On success the token/state are removed and the
# watcher unit is disabled. On setup failure both are kept (still
# armed) and this exits nonzero; the watcher has already exited, so
# fix the cause and re-run this script (or switch.sh) by hand.
# Missing state or token = nothing armed, exit 0 (idempotent).
#
# Test overrides: PXE_STATE_FILE, PXE_TOKEN_FILE, PXE_SYSTEMCTL.
set -u

state_file=${PXE_STATE_FILE:-/etc/pxe-os-switch/state}
token_file=${PXE_TOKEN_FILE:-/etc/pxe-os-switch/done-token}
systemctl_cmd=${PXE_SYSTEMCTL:-systemctl}

if [ ! -f "$state_file" ] || [ ! -f "$token_file" ]; then
    echo "pxe-revert-probe: no armed install (missing $state_file or $token_file); nothing to do"
    exit 0
fi

# Defaults first so a partial state file cannot trip set -u.
OS='' ARCH='' RELEASE='' ADMIN_USER='' HOSTNAME='' TARGET_MAC=''
TARGET_IP_STATIC='' TARGET_PREFIXLEN='' TARGET_NETMASK='' FIRMWARE=''
TARGET_DISK='' EXTRA_PACKAGES='' TIMEZONE='' KEYMAP='' LOCALE='' DOMAIN=''
SWAP_SIZE='' FILESYSTEM='' SSH_PUBKEY='' SSH_PASSWORD_AUTH=''
PXE_IP='' PXE_INTERFACE='' GATEWAY_IP='' PXE_PREFIXLEN='' PXE_NETMASK=''
PXE_SUBNET='' PASSWORD_HASH_SHA512='' PASSWORD_HASH_BCRYPT='' KIT_DIR='' KVM_TEMPLATE='' LAMP_TEMPLATE=''
# shellcheck disable=SC1090
. "$state_file"

# debian-kvm/debian-lamp and ubuntu-kvm/ubuntu-lamp are templates on
# the debian/ubuntu sub-kits (no own directory).
setup_os=$OS
case "$OS" in
    debian-kvm|debian-lamp) setup_os=debian;;
    ubuntu-kvm|ubuntu-lamp) setup_os=ubuntu;;
esac
if [ -z "$OS" ] || [ -z "$KIT_DIR" ] || [ ! -f "$KIT_DIR/$setup_os/setup-server.sh" ]; then
    echo "pxe-revert-probe: bad state (OS='$OS' KIT_DIR='$KIT_DIR'); keeping state/token, PXE left as-is" >&2
    exit 1
fi

echo "pxe-revert-probe: install complete; reverting $OS PXE to probe (ALLOW_INSTALL=0)"
# shellcheck disable=SC2097,SC2098 # DNS_IP is the gateway by design
if ALLOW_INSTALL=0 PXE_DONE_URL='' KVM_TEMPLATE="$KVM_TEMPLATE" LAMP_TEMPLATE="$LAMP_TEMPLATE" \
    ARCH="$ARCH" RELEASE="$RELEASE" ADMIN_USER="$ADMIN_USER" \
    HOSTNAME="$HOSTNAME" TARGET_MAC="$TARGET_MAC" \
    TARGET_IP_STATIC="$TARGET_IP_STATIC" \
    TARGET_PREFIXLEN="$TARGET_PREFIXLEN" \
    TARGET_NETMASK="$TARGET_NETMASK" FIRMWARE="$FIRMWARE" \
    TARGET_DISK="$TARGET_DISK" EXTRA_PACKAGES="$EXTRA_PACKAGES" \
    TIMEZONE="$TIMEZONE" KEYMAP="$KEYMAP" LOCALE="$LOCALE" \
    DOMAIN="$DOMAIN" SWAP_SIZE="$SWAP_SIZE" FILESYSTEM="$FILESYSTEM" \
    SSH_PUBKEY="$SSH_PUBKEY" SSH_PASSWORD_AUTH="$SSH_PASSWORD_AUTH" \
    PXE_IP="$PXE_IP" PXE_INTERFACE="$PXE_INTERFACE" \
    GATEWAY_IP="$GATEWAY_IP" DNS_IP="$GATEWAY_IP" \
    PXE_PREFIXLEN="$PXE_PREFIXLEN" PXE_NETMASK="$PXE_NETMASK" \
    PXE_SUBNET="$PXE_SUBNET" \
    PASSWORD_HASH_SHA512="$PASSWORD_HASH_SHA512" \
    PASSWORD_HASH_BCRYPT="$PASSWORD_HASH_BCRYPT" \
    bash "$KIT_DIR/$setup_os/setup-server.sh"; then
    rm -f "$token_file" "$state_file"
    echo "pxe-revert-probe: PXE reverted to probe ($OS); disarming pxe-probe-watcher"
    # Last: this stops the watcher unit this process runs under
    # (KillMode=process in the unit lets this script finish).
    "$systemctl_cmd" disable --now pxe-probe-watcher >/dev/null 2>&1 || true
    exit 0
else
    rc=$?
    echo "pxe-revert-probe: probe setup failed (rc=$rc); keeping state/token (still armed). The watcher has exited: fix the cause, then re-run $0 or switch.sh." >&2
    exit "$rc"
fi
