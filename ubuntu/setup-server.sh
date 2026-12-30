#!/usr/bin/env bash
# Ubuntu PXE install server on Debian: dnsmasq proxyDHCP+TFTP (iPXE),
# nginx HTTP (kernel/initrd, iPXE script, cloud-init user-data/meta-data).
# Usage: sudo [ARCH=amd64] [ALLOW_INSTALL=0|1] ./setup-server.sh
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Env overrides config.env for these two.
ARCH=${ARCH:-amd64}
ALLOW_INSTALL_ENV=${ALLOW_INSTALL:-}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
# --ip static IPv4 from switch.sh (empty = DHCP, as before). IPv6 stays
# DHCPv6 either way; gateway/DNS are switch.sh's router values.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_PREFIXLEN" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || { echo "ERROR: static --ip needs TARGET_PREFIXLEN, GATEWAY_IP and DNS_IP (run via switch.sh --ip)" >&2; exit 1; }
    DHCP4=false
    NET_DESC="static IPv4 $TARGET_IP_STATIC/$TARGET_PREFIXLEN + DHCPv6"
    SSH_ADDR=$TARGET_IP_STATIC
    SSH_HINT=
else
    DHCP4=true
    NET_DESC="DHCP v4+v6"
    SSH_ADDR="<DHCP address>"
    SSH_HINT=" (check router leases)"
fi
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ALLOW_INSTALL_ENV" ] && ALLOW_INSTALL=$ALLOW_INSTALL_ENV
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
# ADMIN_USER + PASSWORD_HASH_SHA512 from switch.sh --user/--password. No defaults.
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

# RELEASE env (e.g. 22.04) overrides UBUNTU_VERSION; ISO name derived.
if [ -n "${RELEASE:-}" ] && [ "$RELEASE" != "$UBUNTU_VERSION" ]; then
    UBUNTU_VERSION=$RELEASE
    ISO_URL="https://releases.ubuntu.com/${RELEASE}/ubuntu-${RELEASE}-live-server-amd64.iso"
    echo "NOTE: ISO_URL=$ISO_URL - point releases rotate; if it 404s set ISO_URL in config.env"
fi
die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
# Firmware: subiquity autoinstall cannot force it; the
# target's boot mode decides (UEFI->GPT, BIOS->MBR). Refuse non-auto.
case "${FIRMWARE:-auto}" in
    auto) ;;
    bios|uefi) die "ubuntu autoinstall cannot force FIRMWARE=$FIRMWARE; boot the target in that mode and leave it auto" ;;
    *) die "FIRMWARE must be auto, bios or uefi" ;;
esac

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
case "$ARCH" in
    amd64) ;;
    i386) die "Ubuntu dropped i386 after 18.04; no i386 netboot/autoinstall exists for 24.04. Use ARCH=amd64 (needs a 64-bit CPU - the target old 32-bit CPU cannot run this)." ;;
    *) die "unsupported ARCH=$ARCH (only amd64)" ;;
esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT"
# iPXE binaries from the Debian ipxe package.
for f in undionly.kpxe ipxe.efi; do
    src=$(find /usr/lib/ipxe /usr/share/ipxe -name "$f" 2>/dev/null | head -n 1)
    if [ -n "$src" ]; then cp "$src" "$TFTP_ROOT/$f"
    else curl -fL -o "$TFTP_ROOT/$f" "https://boot.ipxe.org/$f"; fi  # ARM server fallback
done

base="https://releases.ubuntu.com/${UBUNTU_VERSION}/netboot/amd64"
log "Downloading Ubuntu ${UBUNTU_VERSION} amd64 netboot kernel + initrd"
curl -fL --retry 3 -o "$HTTP_ROOT/linux" "$base/linux"
curl -fL --retry 3 -o "$HTTP_ROOT/initrd" "$base/initrd"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

if [ "$ALLOW_INSTALL" = 1 ]; then AUTOINSTALL=autoinstall; else AUTOINSTALL=""; fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__GATEWAY_IP__|$(sed_escape "$GATEWAY_IP")|g" \
        -e "s|__DNS_IP__|$(sed_escape "$DNS_IP")|g" \
        -e "s|__TARGET_IP_STATIC__|$(sed_escape "$TARGET_IP_STATIC")|g" \
        -e "s|__TARGET_PREFIXLEN__|$(sed_escape "$TARGET_PREFIXLEN")|g" \
        -e "s|__DHCP4__|$(sed_escape "$DHCP4")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__UBUNTU_VERSION__|$(sed_escape "$UBUNTU_VERSION")|g" \
        -e "s|__ISO_URL__|$(sed_escape "$ISO_URL")|g" \
        -e "s|__AUTOINSTALL__|$(sed_escape "$AUTOINSTALL")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed 's| *__STATIC_LINE__||g'; else sed '/__STATIC_LINE__/d'; fi; } > "$2"
}

log "Rendering configs, iPXE script and cloud-init data"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/user-data.in" "$HTTP_ROOT/user-data"
render "$script_dir/templates/meta-data.in" "$HTTP_ROOT/meta-data"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/user-data" "$HTTP_ROOT/meta-data"
mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/ubuntu-pxe.conf ] && cp -a /etc/dnsmasq.d/ubuntu-pxe.conf "/etc/dnsmasq.d/ubuntu-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-ubuntu-pxe.conf.in" /etc/dnsmasq.d/ubuntu-pxe.conf
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-ubuntu-pxe.conf.in" /etc/nginx/sites-available/ubuntu-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/ubuntu-pxe /etc/nginx/sites-enabled/ubuntu-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-ubuntu-pxe.conf.in" /etc/nginx/conf.d/ubuntu-pxe.conf
fi

systemctl daemon-reload
dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

Ubuntu PXE server is up. ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL
Watch progress: journalctl -u dnsmasq -f ; tail -f /var/log/nginx/access.log

PXE-boot the amd64 target. iPXE loads the Ubuntu netboot kernel/initrd,
which fetch the server ISO from:
  $ISO_URL
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "AUTOINSTALL: unattended, ERASES the target disk, user $ADMIN_USER, $NET_DESC, then reboots."
        echo "ssh $ADMIN_USER@$SSH_ADDR$SSH_HINT"
else
    echo "Probe mode: interactive installer, disk untouched until you confirm"
    echo "in the installer. For unattended erase-install rerun with:"
    echo "  sudo ALLOW_INSTALL=1 ADMIN_USER=alice PASSWORD_HASH_SHA512=<hash> ./setup-server.sh"
fi
