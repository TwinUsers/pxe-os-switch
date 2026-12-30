#!/usr/bin/env bash
# NetBSD PXE install server on Debian/Ubuntu: dnsmasq (DHCP for the target
# only + TFTP pxeboot/INSTALL kernel) and nginx (sets + install script).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
# Install-time DHCP lease for the target: .201 in the server subnet.
TARGET_IP=${TARGET_IP:-$(echo "$PXE_SUBNET" | sed 's/\.0$/.201/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
# --ip static IPv4 from switch.sh (empty = DHCP, as before). IPv6 stays
# autoconf/DHCPv6 either way; gateway/DNS are switch.sh's router values.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_NETMASK" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || { echo "ERROR: static --ip needs TARGET_NETMASK, GATEWAY_IP and DNS_IP (run via switch.sh --ip)" >&2; exit 1; }
    DHCPD_FLAGS=-6
    NET_COMMENT="IPv6 autoconfig/DHCPv6 only; static IPv4 below"
    NET_DESC="static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} + IPv6 autoconfig"
else
    DHCPD_FLAGS=
    NET_COMMENT="DHCP IPv4 + IPv6 autoconfig (SLAAC/DHCPv6), DNS from DHCP"
    NET_DESC="DHCP IPv4 + IPv6 autoconfig"
fi
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
# ADMIN_USER + PASSWORD_HASH_BCRYPT from switch.sh --user/--password.
# No defaults: refuse to run without them.
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_BCRYPT:-}" ] || { echo "ERROR: PASSWORD_HASH_BCRYPT required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_BCRYPT
# --ssh-key / --ssh-password-auth from switch.sh (optional).
SSH_PUBKEY=${SSH_PUBKEY:-}
SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH:-yes}
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "ERROR: SSH_PASSWORD_AUTH must be yes or no" >&2; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = no ] && [ -z "$SSH_PUBKEY" ]; then
    echo "ERROR: SSH_PASSWORD_AUTH=no requires SSH_PUBKEY (use switch.sh --ssh-key FILE)" >&2; exit 1
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then SSH_ALLOW_PW=true; else SSH_ALLOW_PW=false; fi

# RELEASE env (e.g. 10.1) overrides NETBSD_VERSION from config.env.
[ -n "${RELEASE:-}" ] && NETBSD_VERSION=$RELEASE
die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
# Arch: i386 or amd64 (both BIOS PXE via pxeboot_ia32.bin, which NetBSD
# ships in both release trees; amd64 INSTALL kernel/sets from amd64/).
ARCH=${ARCH:-i386}
case "$ARCH" in i386|amd64) ;; *) die "ARCH must be i386 or amd64 (got: $ARCH)" ;; esac
# Firmware: BIOS/MBR only (pxeboot_ia32 + MBR install script). NetBSD
# UEFI PXE (bootx64.efi) is unverified in this kit, so refuse it.
case "${FIRMWARE:-auto}" in
    auto|bios) ;;
    uefi) die "netbsd is BIOS/MBR only (both arches); FIRMWARE=uefi not supported - boot target in BIOS/CSM mode" ;;
    *) die "FIRMWARE must be auto, bios or uefi" ;;
esac

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
TARGET_MAC=${TARGET_MAC:-}
[ -n "$TARGET_MAC" ] || die "TARGET_MAC not set: pass --mac aa:bb:cc:dd:ee:ff to switch.sh (NetBSD dnsmasq serves DHCP only to that MAC)"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq and nginx"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx curl ca-certificates

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/sets" "$HTTP_ROOT/done"
base="https://cdn.netbsd.org/pub/NetBSD/NetBSD-${NETBSD_VERSION}/$ARCH"
log "Downloading NetBSD ${NETBSD_VERSION} $ARCH pxeboot, INSTALL kernel and sets"
curl -fL --retry 3 -o "$TFTP_ROOT/pxeboot_ia32.bin" "$base/installation/misc/pxeboot_ia32.bin"
curl -fL --retry 3 -o "$TFTP_ROOT/netbsd-INSTALL.gz" "$base/binary/kernel/netbsd-INSTALL.gz"
curl -fL --retry 3 -o "$HTTP_ROOT/sets/SHA512" "$base/binary/sets/SHA512" || true
for set in $NETBSD_SETS; do
    curl -fL --retry 3 -o "$HTTP_ROOT/sets/$set.tgz" "$base/binary/sets/$set.tgz"
    if [ -f "$HTTP_ROOT/sets/SHA512" ]; then
        expected=$(awk -v f="$set.tgz" '$2 == "(" f ")" {print $4}' "$HTTP_ROOT/sets/SHA512")
        if [ -n "$expected" ]; then
            actual=$(sha512sum "$HTTP_ROOT/sets/$set.tgz" | awk '{print $1}')
            [ "$actual" = "$expected" ] || die "SHA512 mismatch for $set.tgz"
            echo "SHA512 ok: $set.tgz"
        fi
    fi
done
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Block values contain literal \n for GNU sed; escape only & and |.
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
        -e "s|__TARGET_IP_STATIC__|$(sed_escape "$TARGET_IP_STATIC")|g" \
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__DHCPD_FLAGS__|$(sed_escape "$DHCPD_FLAGS")|g" \
        -e "s|__NET_COMMENT__|$(sed_escape "$NET_COMMENT")|g" \
        -e "s|__HOSTNAME_FIELD__|$([ -n "${HOSTNAME:-}" ] && echo ",$HOSTNAME")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "${HOSTNAME:-}")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__NETBSD_VERSION__|$(sed_escape "$NETBSD_VERSION")|g" \
        -e "s|__NETBSD_ARCH__|$(sed_escape "$ARCH")|g" \
        -e "s|__NETBSD_SETS__|$(sed_escape "$NETBSD_SETS")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed 's| *__STATIC_LINE__||g'; else sed '/__STATIC_LINE__/d'; fi; } > "$2"
}

log "Rendering configs and install script"
render "$script_dir/templates/i.sh.in" "$HTTP_ROOT/i.sh"
chmod 0644 "$HTTP_ROOT/i.sh"
mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/netbsd-pxe.conf ] && cp -a /etc/dnsmasq.d/netbsd-pxe.conf "/etc/dnsmasq.d/netbsd-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-netbsd-pxe.conf.in" /etc/dnsmasq.d/netbsd-pxe.conf
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-netbsd-pxe.conf.in" /etc/nginx/sites-available/netbsd-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/netbsd-pxe /etc/nginx/sites-enabled/netbsd-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-netbsd-pxe.conf.in" /etc/nginx/conf.d/netbsd-pxe.conf
fi

log "Installing status watcher"
install -m 0755 "$script_dir/netbsd-pxe-watcher.sh" /usr/local/bin/netbsd-pxe-watcher
cat > /etc/systemd/system/netbsd-pxe-watcher.service <<UNIT
[Unit]
Description=NetBSD PXE installer status watcher
After=nginx.service
[Service]
ExecStart=/usr/local/bin/netbsd-pxe-watcher $HTTP_ROOT
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx netbsd-pxe-watcher >/dev/null
systemctl restart dnsmasq nginx netbsd-pxe-watcher

cat <<EOF

NetBSD $ARCH PXE server is up. ALLOW_INSTALL=$ALLOW_INSTALL user=$ADMIN_USER (installed system: $NET_DESC)
Watch progress: journalctl -u dnsmasq -u netbsd-pxe-watcher -f

Blind install sequence on the target (keyboard only):
  1. Power on, wait 10s, press F1, then F12 (network boot).
  2. Wait for the INSTALL kernel + sysinst to load (~1-2 min).
  3. Press Enter (language), Enter (keyboard unchanged).
  4. Press e, Enter (Utility menu), then a, Enter (Run /bin/sh).
  5. Type exactly:
       dhcpcd <iface>;ftp http://$PXE_IP:$HTTP_PORT/i.sh;sh i.sh
     and press Enter.
With ALLOW_INSTALL=0 that only pings the server (probe, disk untouched).
Set ALLOW_INSTALL=1 in config.env, rerun this script, repeat to install.
EOF
