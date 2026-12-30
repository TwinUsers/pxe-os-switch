#!/usr/bin/env bash
# OpenBSD PXE install server on Debian/Ubuntu: dnsmasq (DHCP for the
# target only + TFTP pxeboot/bsd.rd) and nginx on port 80 (install.conf
# + sets). autoinstall(8) fetches http://<next-server>/install.conf, so
# HTTP must be port 80. Probe: DHCP filename "pxeboot", no install.conf
# served -> interactive installer, disk untouched. Install: filename
# "auto_install" (symlink to pxeboot) -> unattended autoinstall.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ADMIN_USER_ENV=${ADMIN_USER:-}
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
# shellcheck disable=SC1091
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
TARGET_IP=${TARGET_IP:-$(echo "$PXE_SUBNET" | sed 's/\.0$/.201/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
# --ip static IPv4 from switch.sh (empty = DHCP, as before). IPv6 stays
# autoconf either way; gateway/DNS are switch.sh's router values.
# autoinstall(8) matches a non-ambiguous part of the question, so the
# template's Netmask/Default IPv4 route/DNS nameservers lines (static
# only, via __STATIC_LINE__) answer "Netmask for <iface>?" etc.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_NETMASK" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || { echo "ERROR: static --ip needs TARGET_NETMASK, GATEWAY_IP and DNS_IP (run via switch.sh --ip)" >&2; exit 1; }
    IPV4_ANSWER=$TARGET_IP_STATIC
else
    IPV4_ANSWER=dhcp
fi
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (switch.sh --user)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_BCRYPT:-}" ] || { echo "ERROR: PASSWORD_HASH_BCRYPT required (switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_BCRYPT
# --ssh-key / --ssh-password-auth from switch.sh (optional).
SSH_PUBKEY=${SSH_PUBKEY:-}
SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH:-yes}
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "ERROR: SSH_PASSWORD_AUTH must be yes or no" >&2; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = no ] && [ -z "$SSH_PUBKEY" ]; then
    echo "ERROR: SSH_PASSWORD_AUTH=no requires SSH_PUBKEY (use switch.sh --ssh-key FILE)" >&2; exit 1
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then SSH_ALLOW_PW=true; else SSH_ALLOW_PW=false; fi
[ -n "${RELEASE:-}" ] && OPENBSD_VERSION=$RELEASE
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
ARCH=${ARCH:-amd64}
case "$ARCH" in i386|amd64) ;; *) die "ARCH must be i386 or amd64 (got: $ARCH)" ;; esac
case "${FIRMWARE:-auto}" in
    auto|bios) ;;
    uefi) die "openbsd is BIOS only in this kit (pxeboot); UEFI autoinstall via BOOTX64.EFI unverified - boot target in BIOS/CSM mode" ;;
    *) die "FIRMWARE must be auto, bios or uefi" ;;
esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
[ "$(id -u)" -eq 0 ] || die "run with sudo"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
TARGET_MAC=${TARGET_MAC:-}
[ -n "$TARGET_MAC" ] || die "TARGET_MAC not set: pass --mac to switch.sh (dnsmasq serves DHCP only to that MAC)"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq and nginx"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx curl ca-certificates

ver_token=$(echo "$OPENBSD_VERSION" | tr -d .)
sets_dir="$HTTP_ROOT/pub/OpenBSD/$OPENBSD_VERSION/$ARCH"
mkdir -p "$TFTP_ROOT/etc" "$sets_dir"
base="https://cdn.openbsd.org/pub/OpenBSD/$OPENBSD_VERSION/$ARCH"
log "Downloading OpenBSD $OPENBSD_VERSION $ARCH pxeboot, bsd.rd and sets"
curl -fL --retry 3 -o "$TFTP_ROOT/pxeboot" "$base/pxeboot"
curl -fL --retry 3 -o "$TFTP_ROOT/bsd.rd" "$base/bsd.rd"
ln -sf pxeboot "$TFTP_ROOT/auto_install"
printf 'boot tftp:bsd.rd\n' > "$TFTP_ROOT/etc/boot.conf"
curl -fL --retry 3 -o "$sets_dir/SHA256.sig" "$base/SHA256.sig"
curl -fL --retry 3 -o "$sets_dir/bsd" "$base/bsd"
curl -fL --retry 3 -o "$sets_dir/bsd.mp" "$base/bsd.mp"
set_files="site${ver_token}.tgz"
for set in $OPENBSD_SETS; do
    curl -fL --retry 3 -o "$sets_dir/${set}${ver_token}.tgz" "$base/${set}${ver_token}.tgz"
    set_files="${set}${ver_token}.tgz $set_files"
done
# Verify sets against SHA256.sig hashes (signify check happens on target).
for f in bsd bsd.mp; do
    expected=$(grep -o "SHA256 ($f) = [0-9a-f]*" "$sets_dir/SHA256.sig" | awk '{print $4}')
    [ -z "$expected" ] || [ "$(sha256sum "$sets_dir/$f" | awk '{print $1}')" = "$expected" ] || die "SHA256 mismatch for $f"
done
if [ "$ALLOW_INSTALL" = 1 ]; then bootfile=auto_install; else bootfile=pxeboot; fi
# site set: install.site (doas + UK keyboard), built locally.
site_stage=$(mktemp -d); trap 'rm -rf "$site_stage"' EXIT
sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__TARGET_MAC__|$(sed_escape "$TARGET_MAC")|g" \
        -e "s|__TARGET_IP__|$(sed_escape "$TARGET_IP")|g" \
        -e "s|__GATEWAY_IP__|$(sed_escape "$GATEWAY_IP")|g" \
        -e "s|__DNS_IP__|$(sed_escape "$DNS_IP")|g" \
        -e "s|__IPV4_ANSWER__|$(sed_escape "$IPV4_ANSWER")|g" \
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__OPENBSD_VERSION__|$(sed_escape "$OPENBSD_VERSION")|g" \
        -e "s|__OPENBSD_ARCH__|$(sed_escape "$ARCH")|g" \
        -e "s|__SET_FILES__|$(sed_escape "$set_files")|g" \
        -e "s|__BOOTFILE__|$(sed_escape "$bootfile")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed 's| *__STATIC_LINE__||g'; else sed '/__STATIC_LINE__/d'; fi; } > "$2"
}
render "$script_dir/templates/install.site.in" "$site_stage/install.site"
chmod 0755 "$site_stage/install.site"
tar -czf "$sets_dir/site${ver_token}.tgz" -C "$site_stage" install.site

log "Rendering configs (bootfile=$bootfile)"
if [ "$ALLOW_INSTALL" = 1 ]; then
    render "$script_dir/templates/install.conf.in" "$HTTP_ROOT/install.conf"
    chmod 0644 "$HTTP_ROOT/install.conf"
else
    rm -f "$HTTP_ROOT/install.conf"
fi
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/openbsd-pxe.conf ] && cp -a /etc/dnsmasq.d/openbsd-pxe.conf "/etc/dnsmasq.d/openbsd-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-openbsd-pxe.conf.in" /etc/dnsmasq.d/openbsd-pxe.conf
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-openbsd-pxe.conf.in" /etc/nginx/sites-available/openbsd-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/openbsd-pxe /etc/nginx/sites-enabled/openbsd-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-openbsd-pxe.conf.in" /etc/nginx/conf.d/openbsd-pxe.conf
fi
dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx
cat <<EOF

OpenBSD $OPENBSD_VERSION $ARCH PXE server is up (ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER).
PXE-boot the target (BIOS mode). Probe: interactive installer, disk
untouched. Install: autoinstall erases the first disk, installs sets
from this server, reboots. Watch: journalctl -u dnsmasq -f and
/var/log/nginx/access.log. After install switch back to probe, or a
PXE-first target will reinstall itself.
EOF
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "Installed system: static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} gw $GATEWAY_IP dns $DNS_IP + IPv6 autoconf; ssh $ADMIN_USER@$TARGET_IP_STATIC"
fi
