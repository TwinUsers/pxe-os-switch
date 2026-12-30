#!/usr/bin/env bash
# NetBSD PXE install server on Debian/Ubuntu: dnsmasq (DHCP for the target
# only + TFTP pxeboot/INSTALL kernel) and nginx (sets + install script).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}
PXE_SUBNET_ENV=${PXE_SUBNET:-}; TARGET_IP_ENV=${TARGET_IP:-}; TARGET_DISK_ENV=${TARGET_DISK:-}
ALLOW_INSTALL_ENV=${ALLOW_INSTALL:-}; HOSTNAME_ENV=${HOSTNAME:-}
# switch.sh options (empty = default, applied below). Saved before
# config.env so env TIMEZONE wins over config.env's, like HOSTNAME_ENV.
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}
KEYMAP_ENV=${KEYMAP:-}; LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}
SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
# Env wins; HOSTNAME_ENV avoids bash's auto-set $HOSTNAME (server name).
[ -n "$ALLOW_INSTALL_ENV" ] && ALLOW_INSTALL=$ALLOW_INSTALL_ENV
HOSTNAME=$HOSTNAME_ENV
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# Detected LAN prefix from switch.sh overrides config.env's /24.
PXE_NETMASK=${PXE_NETMASK_ENV:-$PXE_NETMASK}
PXE_PREFIXLEN=${PXE_PREFIXLEN_ENV:-${PXE_PREFIXLEN:-}}
PXE_SUBNET=${PXE_SUBNET_ENV:-${PXE_SUBNET:-}}
# Install-time DHCP lease for the target (derived in derive_target_ip
# below: network+201; TARGET_IP env overrides).
TARGET_IP=${TARGET_IP_ENV:-${TARGET_IP:-}}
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
# Probe redaction: the real hash is served only in install mode. In
# probe mode i.sh carries '!' (locked password), so fetching it cannot
# leak the hash; running it by hand then would create a locked user -
# use switch.sh --install for a real install.
case "$ALLOW_INSTALL" in 0|1) ;; *) echo "ERROR: ALLOW_INSTALL must be 0 or 1" >&2; exit 1;; esac
[ "$ALLOW_INSTALL" = 1 ] || ADMIN_PASSWORD_HASH='!'
# --disk (TARGET_DISK): native name (wd0/sd0/ld0); empty = i.sh
# auto-detects the first of sd0/wd0/ld0.
TARGET_DISK=${TARGET_DISK_ENV:-${TARGET_DISK:-}}
if [ -n "$TARGET_DISK" ]; then
    echo "$TARGET_DISK" | grep -qE '^[a-z]+[0-9]+$' || { echo "ERROR: TARGET_DISK must be a native disk name like wd0 or sd0 (got: $TARGET_DISK)" >&2; exit 1; }
fi
# --ssh-key / --ssh-password-auth from switch.sh (optional).
SSH_PUBKEY=${SSH_PUBKEY:-}
SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH:-yes}
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "ERROR: SSH_PASSWORD_AUTH must be yes or no" >&2; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = no ] && [ -z "$SSH_PUBKEY" ]; then
    echo "ERROR: SSH_PASSWORD_AUTH=no requires SSH_PUBKEY (use switch.sh --ssh-key FILE)" >&2; exit 1
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then SSH_ALLOW_PW=true; else SSH_ALLOW_PW=false; fi

# --- switch.sh options: packages/timezone/keymap/locale/domain/swap/fs ---
# FFS only: refuse any filesystem choice (switch.sh refuses too; this
# guards standalone runs).
[ -z "$FILESYSTEM_ENV" ] || { echo "ERROR: FILESYSTEM=$FILESYSTEM_ENV not supported for netbsd (FFS only)" >&2; exit 1; }
[ -n "$TIMEZONE_ENV" ] && TIMEZONE=$TIMEZONE_ENV
TIMEZONE=${TIMEZONE:-Europe/London}
KEYMAP=$KEYMAP_ENV
LOCALE=$LOCALE_ENV
DOMAIN=$DOMAIN_ENV
DOMAIN_DNS=${DOMAIN:-lan}
# wscons encoding names: gb is 'uk'; us/de/fr/... pass through raw.
case "$KEYMAP" in '') KEYMAP_ENCODING= ;; gb) KEYMAP_ENCODING=uk ;; *) KEYMAP_ENCODING=$KEYMAP ;; esac
# FQDN for myname/rc.conf (dnsmasq keeps the bare hostname). A hostname
# that already contains a dot is used as-is.
case "${HOSTNAME:-}" in
    '') FQDN= ;;
    *.*) FQDN=$HOSTNAME ;;
    *) if [ -n "$DOMAIN" ]; then FQDN=$HOSTNAME.$DOMAIN; else FQDN=$HOSTNAME; fi ;;
esac
# Extra pkgsrc packages: comma list -> space list for pkg_add.
EXTRA_PACKAGES=$(printf '%s' "$EXTRA_PACKAGES_ENV" | tr ',' ' ')
# Swap: empty = scaled in i.sh; none = 0 sectors; MiB -> sectors (512B).
case "$SWAP_SIZE_ENV" in
    '') SWAP_SECTORS_OVERRIDE= ;;
    none) SWAP_SECTORS_OVERRIDE=0 ;;
    *[!0-9]*) echo "ERROR: SWAP_SIZE must be empty, 'none' or MiB integer (got: $SWAP_SIZE_ENV)" >&2; exit 1 ;;
    *) [ "$SWAP_SIZE_ENV" -gt 0 ] || { echo "ERROR: SWAP_SIZE must be > 0 MiB or 'none'" >&2; exit 1; }
       SWAP_SECTORS_OVERRIDE=$((SWAP_SIZE_ENV * 2048)) ;;
esac
# Validate render-bound values (they land in sed/shell contexts).
for v in "$TIMEZONE" "$KEYMAP_ENCODING" "$LOCALE" "$DOMAIN" "$EXTRA_PACKAGES"; do
    [ -n "$v" ] || continue
    printf '%s' "$v" | grep -qE '^[A-Za-z0-9_./@+ -]+$' || { echo "ERROR: invalid option value: $v" >&2; exit 1; }
done
case "$DOMAIN" in ''|.*|*.|*..*) [ -z "$DOMAIN" ] || { echo "ERROR: DOMAIN must be a DNS domain like lan or home.arpa (got: $DOMAIN)" >&2; exit 1; } ;; esac

# RELEASE env (e.g. 10.1) overrides NETBSD_VERSION from config.env.
[ -n "${RELEASE:-}" ] && NETBSD_VERSION=$RELEASE
case "$NETBSD_VERSION" in [0-9]*.[0-9]*) ;; *) echo "ERROR: RELEASE must look like 11.1 (got: $NETBSD_VERSION)" >&2; exit 1;; esac
die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
# LAN prefix helpers: PXE_PREFIXLEN/PXE_NETMASK/PXE_SUBNET from switch.sh
# (detected from the server interface) override config.env's /24 default.
valid_ipv4() {
    echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    local IFS=. o
    # shellcheck disable=SC2086
    for o in $1; do [ "$o" -le 255 ] || return 1; done
}
ip_int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
int_ip() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }
prefix_to_netmask() {
    if [ "$1" -eq 0 ]; then echo 0.0.0.0;
    else int_ip $(( (4294967295 << (32 - $1)) & 4294967295 )); fi
}
netmask_to_prefix() {
    local m inv p=0
    m=$(ip_int "$1"); inv=$(( (~m) & 4294967295 ))
    [ $(( inv & (inv + 1) )) -eq 0 ] || return 1
    while [ "$m" -ne 0 ]; do p=$((p + (m & 1))); m=$((m >> 1)); done
    echo "$p"
}
derive_lan() {
    valid_ipv4 "$PXE_IP" || die "PXE_IP is not a valid IPv4 address: $PXE_IP"
    if [ -n "$PXE_PREFIXLEN" ]; then
        case "$PXE_PREFIXLEN" in *[!0-9]*|'') die "PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)" ;; esac
        PXE_PREFIXLEN=$((10#$PXE_PREFIXLEN))
        [ "$PXE_PREFIXLEN" -le 32 ] || die "PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)"
        PXE_NETMASK=$(prefix_to_netmask "$PXE_PREFIXLEN")
    else
        valid_ipv4 "$PXE_NETMASK" || die "PXE_NETMASK is not a valid IPv4 netmask: $PXE_NETMASK"
        PXE_PREFIXLEN=$(netmask_to_prefix "$PXE_NETMASK") || die "PXE_NETMASK is not a contiguous netmask: $PXE_NETMASK"
    fi
    if [ -n "$PXE_SUBNET" ]; then
        valid_ipv4 "$PXE_SUBNET" || die "PXE_SUBNET is not a valid IPv4 address: $PXE_SUBNET"
    else
        PXE_SUBNET=$PXE_IP
    fi
    PXE_SUBNET=$(int_ip $(( $(ip_int "$PXE_SUBNET") & $(ip_int "$PXE_NETMASK") )))
}
# Install-time lease: network+201 when the prefix allows it (<= /24);
# TARGET_IP env overrides. Collisions with server/gateway/network/
# broadcast are fatal rather than handing out a broken lease.
derive_target_ip() {
    local network broadcast candidate
    network=$(ip_int "$PXE_SUBNET")
    broadcast=$(( network | ((~$(ip_int "$PXE_NETMASK")) & 4294967295) ))
    if [ -z "$TARGET_IP" ]; then
        if [ "$PXE_PREFIXLEN" -gt 24 ]; then
            die "LAN prefix /$PXE_PREFIXLEN is too small to derive the install-time lease (network+201); set TARGET_IP=<free address in $PXE_SUBNET/$PXE_PREFIXLEN> in the environment and re-run"
        fi
        TARGET_IP=$(int_ip $((network + 201)))
    fi
    valid_ipv4 "$TARGET_IP" || die "TARGET_IP is not a valid IPv4 address: $TARGET_IP"
    candidate=$(ip_int "$TARGET_IP")
    if [ "$candidate" -le "$network" ] || [ "$candidate" -ge "$broadcast" ]; then
        die "install-time target IP $TARGET_IP is outside $PXE_SUBNET/$PXE_PREFIXLEN or its network/broadcast address; set TARGET_IP=<free address> in the environment and re-run"
    fi
    if [ "$TARGET_IP" = "$PXE_IP" ] || { [ -n "$GATEWAY_IP" ] && [ "$TARGET_IP" = "$GATEWAY_IP" ]; }; then
        die "install-time target IP $TARGET_IP collides with server/gateway; set TARGET_IP=<free address> in the environment and re-run"
    fi
}
# Served-file permissions: hash-bearing files 0640 root:nginx-user and
# the HTTP docroot 0750 (after chmod -R a+rX for kernels/sets/TFTP,
# which dnsmasq's dropped-privilege TFTP needs world-readable).
NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done; chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"; }
# Keep only the newest 3 timestamped backups of a config file.
prune_baks() { ls -t "$1".bak.* 2>/dev/null | tail -n +4 | while IFS= read -r old; do rm -f "$old"; done || true; }

# Arch: i386 or amd64 (both BIOS PXE via pxeboot_ia32.bin, which NetBSD
# ships in both release trees; amd64 INSTALL kernel/sets from amd64/).
ARCH=${ARCH:-i386}
case "$ARCH" in i386|amd64) ;; *) die "ARCH must be i386 or amd64 (got: $ARCH)" ;; esac
# pkgsrc binary-package tree uses uname -p naming: amd64 -> x86_64.
case "$ARCH" in amd64) PKG_ARCH=x86_64 ;; *) PKG_ARCH=$ARCH ;; esac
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
derive_lan
derive_target_ip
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
# Sets are SHA512-verified against the release's binary/sets/SHA512
# (mandatory: a missing sums file or entry is fatal, not skipped).
curl -fL --retry 3 -o "$HTTP_ROOT/sets/SHA512" "$base/binary/sets/SHA512"
verify_sha512() { # $1=file $2=sums-file $3=name-in-sums
    local expected actual
    expected=$(awk -v f="$3" '$2 == "(" f ")" {print $4}' "$2")
    [ -n "$expected" ] || die "no SHA512 entry for $3 in $2"
    actual=$(sha512sum "$1" | awk '{print $1}')
    [ "$actual" = "$expected" ] || die "SHA512 mismatch for $3"
    echo "SHA512 ok: $3"
}
for set in $NETBSD_SETS; do
    curl -fL --retry 3 -o "$HTTP_ROOT/sets/$set.tgz" "$base/binary/sets/$set.tgz"
    verify_sha512 "$HTTP_ROOT/sets/$set.tgz" "$HTTP_ROOT/sets/SHA512" "$set.tgz"
done
# Boot files: verify against their directories' SHA512 when the
# release publishes one; otherwise they are TLS-only (cdn.netbsd.org).
for spec in "installation/misc pxeboot_ia32.bin" "binary/kernel netbsd-INSTALL.gz"; do
    set -- $spec
    sums=$(mktemp)
    if curl -fsSL --retry 3 -o "$sums" "$base/$1/SHA512" 2>/dev/null && [ -s "$sums" ]; then
        verify_sha512 "$TFTP_ROOT/$2" "$sums" "$2"
    else
        echo "NOTE: no $1/SHA512 published for $NETBSD_VERSION/$ARCH; $2 verified by TLS only"
    fi
    rm -f "$sums"
done
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"


sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Block values contain literal \n for GNU sed; escape only & and |.
# Install-complete callback URL from switch.sh --install (empty =
# probe/keep-installing; __PXE_DONE_LINE__ lines are then deleted).
PXE_DONE_URL=${PXE_DONE_URL:-}
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_DONE_URL__|$(sed_escape "$PXE_DONE_URL")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__TARGET_MAC__|$(sed_escape "$TARGET_MAC")|g" \
        -e "s|__TARGET_IP__|$(sed_escape "$TARGET_IP")|g" \
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
        -e "s|__GATEWAY_IP__|$(sed_escape "$GATEWAY_IP")|g" \
        -e "s|__DNS_IP__|$(sed_escape "$DNS_IP")|g" \
        -e "s|__TARGET_IP_STATIC__|$(sed_escape "$TARGET_IP_STATIC")|g" \
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__DHCPD_FLAGS__|$(sed_escape "$DHCPD_FLAGS")|g" \
        -e "s|__NET_COMMENT__|$(sed_escape "$NET_COMMENT")|g" \
        -e "s|__HOSTNAME_FIELD__|$([ -n "${HOSTNAME:-}" ] && echo ",$HOSTNAME")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "${HOSTNAME:-}")|g" \
        -e "s|__FQDN__|$(sed_escape "$FQDN")|g" \
        -e "s|__DOMAIN_DNS__|$(sed_escape "$DOMAIN_DNS")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__KEYMAP_ENCODING__|$(sed_escape "$KEYMAP_ENCODING")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__EXTRA_PACKAGES__|$(sed_escape "$EXTRA_PACKAGES")|g" \
        -e "s|__SWAP_SECTORS_OVERRIDE__|$(sed_escape "$SWAP_SECTORS_OVERRIDE")|g" \
        -e "s|__PKG_ARCH__|$(sed_escape "$PKG_ARCH")|g" \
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
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed 's| *__STATIC_LINE__||g'; else sed '/__STATIC_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed '/__DHCP_LINE__/d'; else sed 's| *__DHCP_LINE__||g'; fi; } \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering configs and install script"
render "$script_dir/templates/i.sh.in" "$HTTP_ROOT/i.sh"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
secure_served "$HTTP_ROOT/i.sh"
mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/netbsd-pxe.conf ] && cp -a /etc/dnsmasq.d/netbsd-pxe.conf "/etc/dnsmasq.d/netbsd-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
prune_baks /etc/dnsmasq.d/netbsd-pxe.conf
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
With ALLOW_INSTALL=0 that only pings the server (probe, disk untouched;
i.sh then carries a redacted '!' password hash - running it by hand in
probe mode would create a locked user, so use switch.sh --install).
Re-run via switch.sh --install (or ALLOW_INSTALL=1) and repeat to install.
Install disk: ${TARGET_DISK:-first of sd0/wd0/ld0 (auto-detected)}; lease $TARGET_IP on $PXE_SUBNET/$PXE_PREFIXLEN.
EOF
