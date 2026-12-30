#!/usr/bin/env bash
# Debian PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (kernel/initrd/preseed over HTTP). ARCH and ALLOW_INSTALL come from
# the environment (parent switch script).
#   ARCH=i386  -> Debian 12 bookworm (last i386 release)
#   ARCH=amd64 -> Debian 13 trixie
#   ALLOW_INSTALL=0 probe (interactive installer, disk untouched)
#   ALLOW_INSTALL=1 unattended install, ERASES /dev/sda on the target
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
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
# autoconfig either way; gateway/DNS are switch.sh's router values.
# Static mode also makes the installer itself use that address (netcfg
# disable_autoconfig) to fetch packages - fine on the same LAN.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_NETMASK" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || { echo "ERROR: static --ip needs TARGET_NETMASK, GATEWAY_IP and DNS_IP (run via switch.sh --ip)" >&2; exit 1; }
    SSH_ADDR=$TARGET_IP_STATIC
else
    SSH_ADDR="<DHCP address>"
fi
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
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

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

case "$ARCH" in i386|amd64) ;; *) die "ARCH must be i386 or amd64 (got: $ARCH)" ;; esac
# RELEASE env: suite name (bookworm) or number (12). Default per arch.
case "${RELEASE:-}" in
    "")        [ "$ARCH" = i386 ] && SUITE=bookworm || SUITE=trixie ;;
    11|bullseye) SUITE=bullseye ;;
    12|bookworm) SUITE=bookworm ;;
    13|trixie)   SUITE=trixie ;;
    *) die "RELEASE must be 11/bullseye, 12/bookworm or 13/trixie (got: $RELEASE)" ;;
esac
if [ "$ARCH" = i386 ] && [ "$SUITE" = trixie ]; then
    die "Debian 13 trixie has no i386 installer; use --release 12"
fi
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
# Firmware -> preseed block (GRUB either way: grub-efi on UEFI/GPT,
# grub-pc on BIOS/msdos). auto = installer detects firmware (no extra
# answers, historical behaviour).
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
EFF_FIRMWARE=$FIRMWARE
if [ "$ARCH" = i386 ]; then
    [ "$FIRMWARE" = uefi ] && die "debian i386 is BIOS only here (UEFI chainload is x86_64 iPXE); FIRMWARE=uefi not supported"
    EFF_FIRMWARE=bios
fi
case "$EFF_FIRMWARE" in
    uefi) FIRMWARE_PRESEED="# UEFI + GPT (forced): guided recipe creates the ESP, grub-efi.
d-i partman-efi/non_efi_system boolean true
d-i partman-partitioning/default_label string gpt" ;;
    bios) FIRMWARE_PRESEED="# BIOS + MBR (forced): grub-pc.
d-i partman-partitioning/default_label string msdos" ;;
    *) FIRMWARE_PRESEED="# Firmware: auto (installer detects boot mode)." ;;
esac
echo "Firmware: $FIRMWARE (effective $EFF_FIRMWARE)"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates python3

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT"
# iPXE binaries: BIOS (undionly) and x86_64 UEFI if present.
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -f "$TFTP_ROOT/undionly.kpxe" ] || curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
[ -f "$TFTP_ROOT/ipxe.efi" ] || curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi || true

log "Downloading Debian $SUITE $ARCH netboot installer"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fL --retry 3 -o "$tmp/netboot.tar.gz" \
    "https://deb.debian.org/debian/dists/$SUITE/main/installer-$ARCH/current/images/netboot/netboot.tar.gz"
tar xzf "$tmp/netboot.tar.gz" -C "$tmp" \
    "debian-installer/$ARCH/linux" "debian-installer/$ARCH/initrd.gz"
install -m 0644 "$tmp/debian-installer/$ARCH/linux" "$HTTP_ROOT/linux"
install -m 0644 "$tmp/debian-installer/$ARCH/initrd.gz" "$HTTP_ROOT/initrd.gz"

if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="auto=true priority=critical preseed/url=http://$PXE_IP:$HTTP_PORT/preseed.cfg netcfg/choose_interface=auto hostname=$HOSTNAME domain=lan --- quiet"
else
    KERNEL_ARGS="preseed/url=http://$PXE_IP:$HTTP_PORT/preseed-probe.cfg hostname=$HOSTNAME domain=lan --- quiet"
fi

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
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__ARCH__|$(sed_escape "$ARCH")|g" \
        -e "s|__SUITE__|$(sed_escape "$SUITE")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__KERNEL_ARGS__|$(sed_escape "$KERNEL_ARGS")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed -e 's| *__STATIC_LINE__||g' -e '/__DHCP_LINE__/d'; else sed -e 's| *__DHCP_LINE__||g' -e '/__STATIC_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, preseeds and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/preseed.cfg.in" "$HTTP_ROOT/preseed.cfg"
FIRMWARE_PRESEED=$FIRMWARE_PRESEED python3 - "$HTTP_ROOT/preseed.cfg" <<'PYEOF'
import os, sys
path = sys.argv[1]
s = open(path).read()
assert "__FIRMWARE_PRESEED__" in s
open(path, "w").write(s.replace("__FIRMWARE_PRESEED__", os.environ["FIRMWARE_PRESEED"]))
PYEOF
render "$script_dir/templates/preseed-probe.cfg.in" "$HTTP_ROOT/preseed-probe.cfg"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/debian-pxe.conf ] && cp -a /etc/dnsmasq.d/debian-pxe.conf "/etc/dnsmasq.d/debian-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-debian-pxe.conf.in" /etc/dnsmasq.d/debian-pxe.conf
# Force PXE boot mode to match the forced install mode (explicit only;
# auto serves both, as before). Wrong-mode PXE gets no bootfile.
if [ "$FIRMWARE" != auto ]; then
    if [ "$EFF_FIRMWARE" = bios ]; then
        sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/debian-pxe.conf
    elif [ "$EFF_FIRMWARE" = uefi ]; then
        sed -i -e '/tag:bios/d' /etc/dnsmasq.d/debian-pxe.conf
    fi
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-debian-pxe.conf.in" /etc/nginx/sites-available/debian-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/debian-pxe /etc/nginx/sites-enabled/debian-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-debian-pxe.conf.in" /etc/nginx/conf.d/debian-pxe.conf
fi

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

Debian PXE server is up: $SUITE $ARCH, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/debian-pxe-access.log

PXE-boot the target. iPXE loads the installer kernel+initrd over HTTP.
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "UNATTENDED INSTALL: /dev/sda on the target will be ERASED."
else
    echo "Probe mode: interactive installer, no partitioning answers. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$SSH_ADDR (static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} + IPv6 autoconfig; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@$SSH_ADDR (check router leases; sudo for root)."
fi
