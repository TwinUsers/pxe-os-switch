#!/usr/bin/env bash
# Rocky Linux PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (Anaconda kernel/initrd + kickstart over HTTP). ARCH, RELEASE and
# ALLOW_INSTALL come from the environment (parent switch script).
#   ARCH=amd64 only (RHEL clones dropped i686)
#   RELEASE=<version> e.g. 10 or 9 (major = latest point release; default 10)
#   ALLOW_INSTALL=0 probe (interactive Anaconda, disk untouched)
#   ALLOW_INSTALL=1 unattended kickstart, ERASES the target's disk
#   TARGET_IP_STATIC=<ipv4> static IPv4 for the installed system
#     (with TARGET_NETMASK or TARGET_PREFIXLEN, GATEWAY_IP, DNS_IP);
#     empty/unset = DHCP. IPv6 stays auto either way.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-10}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
# --ip from switch.sh: static IPv4 for installed system; empty = DHCP.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_SHA512:-}" ] || { echo "ERROR: PASSWORD_HASH_SHA512 required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
# --ssh-key / --ssh-password-auth from switch.sh (optional).
SSH_PUBKEY=${SSH_PUBKEY:-}
SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH:-yes}
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "ERROR: SSH_PASSWORD_AUTH must be yes or no" >&2; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = no ] && [ -z "$SSH_PUBKEY" ]; then
    echo "ERROR: SSH_PASSWORD_AUTH=no requires SSH_PUBKEY (use switch.sh --ssh-key FILE)" >&2; exit 1
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then SSH_ALLOW_PW=true; else SSH_ALLOW_PW=false; fi

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

# Kickstart network args: DHCP by default; static IPv4 when --ip given
# (rendered into ks.cfg.in as __BOOTPROTO_ARGS__; IPv6 auto either way).
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$GATEWAY_IP" ] || die "TARGET_IP_STATIC requires GATEWAY_IP (use switch.sh --ip)"
    [ -n "$DNS_IP" ] || die "TARGET_IP_STATIC requires DNS_IP (use switch.sh --ip)"
    if [ -z "$TARGET_NETMASK" ]; then
        case "$TARGET_PREFIXLEN" in ""|*[!0-9]*) die "TARGET_IP_STATIC requires TARGET_NETMASK or TARGET_PREFIXLEN (use switch.sh --ip)" ;; esac
        [ "$TARGET_PREFIXLEN" -le 32 ] || die "TARGET_PREFIXLEN must be 0-32 (got: $TARGET_PREFIXLEN)"
        _bits=$TARGET_PREFIXLEN; TARGET_NETMASK=""
        for _i in 1 2 3 4; do
            if [ "$_bits" -ge 8 ]; then _octet=255; _bits=$((_bits - 8))
            elif [ "$_bits" -le 0 ]; then _octet=0
            else _octet=$((256 - (1 << (8 - _bits)))); _bits=0; fi
            TARGET_NETMASK="${TARGET_NETMASK:+$TARGET_NETMASK.}$_octet"
        done
    fi
    BOOTPROTO_ARGS="--bootproto=static --ip=$TARGET_IP_STATIC --netmask=$TARGET_NETMASK --gateway=$GATEWAY_IP --nameserver=$DNS_IP"
else
    BOOTPROTO_ARGS="--bootproto=dhcp"
fi

case "$ARCH" in
    amd64) ;;
    i386) die "Rocky Linux is x86_64-only (RHEL clones dropped i686); no 32-bit installer. Use ARCH=amd64 (needs a 64-bit CPU)." ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
case "$RELEASE" in [0-9]|[0-9][0-9]|[0-9].[0-9]|[0-9][0-9].[0-9]) ;; *) die "RELEASE must be a Rocky Linux version, e.g. 10, 9 or 10.3 (got: $RELEASE)" ;; esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
REPO_URL=${REPO_URL//__RELEASE__/$RELEASE}
APPSTREAM_URL=${REPO_URL/BaseOS/AppStream}
echo "Firmware: $FIRMWARE (kickstart autopart follows boot mode; forcing restricts PXE chainload)"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT" "$CACHE_DIR"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -f "$TFTP_ROOT/undionly.kpxe" ] || curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
[ -f "$TFTP_ROOT/ipxe.efi" ] || curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi || true

log "Downloading Rocky Linux $RELEASE pxeboot kernel + initrd (cached)"
for f in vmlinuz initrd.img; do
    cache="$CACHE_DIR/rocky-$RELEASE-$f"
    [ -s "$cache" ] || curl -fL --retry 3 -o "$cache" "${REPO_URL}images/pxeboot/$f"
    install -m 0644 "$cache" "$HTTP_ROOT/$f"
done

if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="inst.ks=http://$PXE_IP:$HTTP_PORT/ks.cfg inst.repo=$REPO_URL ip=dhcp quiet"
else
    # Probe: interactive Anaconda, no kickstart, disk untouched.
    KERNEL_ARGS="inst.repo=$REPO_URL ip=dhcp quiet"
fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__BOOTPROTO_ARGS__|$(sed_escape "$BOOTPROTO_ARGS")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__RELEASE__|$(sed_escape "$RELEASE")|g" \
        -e "s|__REPO_URL__|$(sed_escape "$REPO_URL")|g" \
        -e "s|__APPSTREAM_URL__|$(sed_escape "$APPSTREAM_URL")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__KERNEL_ARGS__|$(sed_escape "$KERNEL_ARGS")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi > "$2"
}

log "Rendering boot script, kickstart and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/ks.cfg.in" "$HTTP_ROOT/ks.cfg"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/rocky-pxe.conf ] && cp -a /etc/dnsmasq.d/rocky-pxe.conf "/etc/dnsmasq.d/rocky-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-rocky-pxe.conf.in" /etc/dnsmasq.d/rocky-pxe.conf
if [ "$FIRMWARE" != auto ]; then
    if [ "$FIRMWARE" = bios ]; then
        sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/rocky-pxe.conf
    elif [ "$FIRMWARE" = uefi ]; then
        sed -i -e '/tag:bios/d' /etc/dnsmasq.d/rocky-pxe.conf
    fi
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-rocky-pxe.conf.in" /etc/nginx/sites-available/rocky-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/rocky-pxe /etc/nginx/sites-enabled/rocky-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-rocky-pxe.conf.in" /etc/nginx/conf.d/rocky-pxe.conf
fi

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

Rocky Linux PXE server is up: Rocky Linux $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/rocky-pxe-access.log

PXE-boot the target. iPXE loads the Anaconda kernel+initrd over HTTP;
packages come from $REPO_URL + AppStream (target needs internet).
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "UNATTENDED INSTALL: the target's disk will be ERASED (kickstart clearpart --all)."
else
    echo "Probe mode: interactive Anaconda, no kickstart. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root, root locked)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root, root locked)."
fi
