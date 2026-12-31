#!/usr/bin/env bash
# OpenBSD PXE install server on Debian/Ubuntu: dnsmasq (DHCP for the
# target only + TFTP pxeboot/bsd.rd) and nginx on port 80 (install.conf
# + sets). autoinstall(8) fetches http://<next-server>/install.conf, so
# HTTP must be port 80. Probe: DHCP filename "pxeboot" and install.conf served with the
# password hash redacted to '!' -> interactive installer, disk
# untouched. Install: filename
# "auto_install" (symlink to pxeboot) -> unattended autoinstall.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ADMIN_USER_ENV=${ADMIN_USER:-}
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}
PXE_SUBNET_ENV=${PXE_SUBNET:-}; TARGET_IP_ENV=${TARGET_IP:-}; TARGET_DISK_ENV=${TARGET_DISK:-}
ALLOW_INSTALL_ENV=${ALLOW_INSTALL:-}
# switch.sh options (empty = default, applied below). Saved before
# config.env so env TIMEZONE wins over config.env's, like HOSTNAME_ENV.
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}
KEYMAP_ENV=${KEYMAP:-}; LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}
SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
# shellcheck disable=SC1091
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
# Detected LAN prefix from switch.sh overrides config.env's /24.
PXE_NETMASK=${PXE_NETMASK_ENV:-$PXE_NETMASK}
PXE_PREFIXLEN=${PXE_PREFIXLEN_ENV:-${PXE_PREFIXLEN:-}}
PXE_SUBNET=${PXE_SUBNET_ENV:-${PXE_SUBNET:-}}
# Install-time lease (derived below: network+201; TARGET_IP overrides).
TARGET_IP=${TARGET_IP_ENV:-${TARGET_IP:-}}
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
# Probe redaction: the real hash is served only in install mode; in
# probe mode install.conf carries '!' (locked root/user passwords).
# Probe still boots plain pxeboot (no auto_install), so autoinstall is
# not triggered - do not pick (A)utoinstall by hand in probe mode.
ALLOW_INSTALL=${ALLOW_INSTALL_ENV:-${ALLOW_INSTALL:-0}}
[ "$ALLOW_INSTALL" = 1 ] || ADMIN_PASSWORD_HASH='!'
# --disk (TARGET_DISK): native name; default sd0 (install.conf answer).
TARGET_DISK=${TARGET_DISK_ENV:-${TARGET_DISK:-sd0}}
echo "$TARGET_DISK" | grep -qE '^[a-z]+[0-9]+$' || { echo "ERROR: TARGET_DISK must be a native disk name like sd0 or wd0 (got: $TARGET_DISK)" >&2; exit 1; }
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
[ -z "$FILESYSTEM_ENV" ] || { echo "ERROR: FILESYSTEM=$FILESYSTEM_ENV not supported for openbsd (FFS only)" >&2; exit 1; }
[ -n "$TIMEZONE_ENV" ] && TIMEZONE=$TIMEZONE_ENV
TIMEZONE=${TIMEZONE:-Europe/London}
KEYMAP=${KEYMAP_ENV:-gb}
LOCALE=$LOCALE_ENV
DOMAIN=$DOMAIN_ENV
DOMAIN_DNS=${DOMAIN:-lan}
# wscons encoding names: gb is 'uk'; us/de/fr/... pass through raw.
case "$KEYMAP" in gb) KEYMAP_ENCODING=uk ;; *) KEYMAP_ENCODING=$KEYMAP ;; esac
# FQDN for install.conf (dnsmasq keeps the bare hostname). A hostname
# that already contains a dot is used as-is.
case "${HOSTNAME:-}" in
    '') FQDN= ;;
    *.*) FQDN=$HOSTNAME ;;
    *) if [ -n "$DOMAIN" ]; then FQDN=$HOSTNAME.$DOMAIN; else FQDN=$HOSTNAME; fi ;;
esac
# Extra packages: comma list -> space list for pkg_add in install.site.
EXTRA_PACKAGES=$(printf '%s' "$EXTRA_PACKAGES_ENV" | tr ',' ' ')
# Swap: empty = installer autopartition default (no template served,
# no install.conf line); 'none' or MiB integer = served disklabel
# autopartitioning template (see write_disklabel_template below).
case "$SWAP_SIZE_ENV" in
    ''|none) ;;
    *[!0-9]*) echo "ERROR: SWAP_SIZE must be empty, 'none' or MiB integer (got: $SWAP_SIZE_ENV)" >&2; exit 1 ;;
    *) [ "$SWAP_SIZE_ENV" -gt 0 ] || { echo "ERROR: SWAP_SIZE must be > 0 MiB or 'none'" >&2; exit 1; } ;;
esac
# Validate render-bound values (they land in sed/shell contexts).
for v in "$TIMEZONE" "$KEYMAP_ENCODING" "$LOCALE" "$DOMAIN" "$EXTRA_PACKAGES"; do
    [ -n "$v" ] || continue
    printf '%s' "$v" | grep -qE '^[A-Za-z0-9_./@+ -]+$' || { echo "ERROR: invalid option value: $v" >&2; exit 1; }
done
case "$DOMAIN" in ''|.*|*.|*..*) [ -z "$DOMAIN" ] || { echo "ERROR: DOMAIN must be a DNS domain like lan or home.arpa (got: $DOMAIN)" >&2; exit 1; } ;; esac
[ -n "${RELEASE:-}" ] && OPENBSD_VERSION=$RELEASE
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
derive_lan
derive_target_ip
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || die "$PXE_IP is not assigned to $PXE_INTERFACE"
case "$OPENBSD_VERSION" in [0-9]*.[0-9]*) ;; *) die "RELEASE must look like 8.0 (got: $OPENBSD_VERSION)" ;; esac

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
# Verify every downloaded file (pxeboot, bsd.rd, kernels, sets)
# against the hashes in SHA256.sig; a missing entry is fatal. The
# locally built site set is not in SHA256.sig (unsigned), which is why
# install.conf answers "Continue without verification = yes".
verify_sha256() { # $1=file $2=name-in-SHA256.sig
    local expected actual
    expected=$(awk -v f="$2" '$1 == "SHA256" && $2 == "(" f ")" {print $4}' "$sets_dir/SHA256.sig")
    [ -n "$expected" ] || die "no SHA256 entry for $2 in SHA256.sig"
    actual=$(sha256sum "$1" | awk '{print $1}')
    [ "$actual" = "$expected" ] || die "SHA256 mismatch for $2"
    echo "SHA256 ok: $2"
}
verify_sha256 "$TFTP_ROOT/pxeboot" pxeboot
verify_sha256 "$TFTP_ROOT/bsd.rd" bsd.rd
for f in bsd bsd.mp; do verify_sha256 "$sets_dir/$f" "$f"; done
for set in $OPENBSD_SETS; do
    verify_sha256 "$sets_dir/${set}${ver_token}.tgz" "${set}${ver_token}.tgz"
done
if [ "$ALLOW_INSTALL" = 1 ]; then bootfile=auto_install; else bootfile=pxeboot; fi
# site set: install.site (doas + UK keyboard), built locally.
site_stage=$(mktemp -d); trap 'rm -rf "$site_stage"' EXIT

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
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
        -e "s|__IPV4_ANSWER__|$(sed_escape "$IPV4_ANSWER")|g" \
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__FQDN__|$(sed_escape "$FQDN")|g" \
        -e "s|__DOMAIN_DNS__|$(sed_escape "$DOMAIN_DNS")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__KEYMAP_ENCODING__|$(sed_escape "$KEYMAP_ENCODING")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__EXTRA_PACKAGES__|$(sed_escape "$EXTRA_PACKAGES")|g" \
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
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed 's| *__STATIC_LINE__||g'; else sed '/__STATIC_LINE__/d'; fi; } \
             | { if [ -n "$SWAP_SIZE_ENV" ]; then sed 's| *__SWAP_LINE__||g'; else sed '/__SWAP_LINE__/d'; fi; } \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}
render "$script_dir/templates/install.site.in" "$site_stage/install.site"
chmod 0755 "$site_stage/install.site"
tar -czf "$sets_dir/site${ver_token}.tgz" -C "$site_stage" install.site

log "Rendering configs (bootfile=$bootfile)"
# install.conf is always rendered; in probe mode its password hash is
# redacted to '!' and the bootfile is plain pxeboot, so autoinstall
# does not trigger (do not choose (A)utoinstall by hand in probe).
render "$script_dir/templates/install.conf.in" "$HTTP_ROOT/install.conf"
# SWAP_SIZE set: serve a disklabel(8) autopartitioning template and
# point install.conf at it (__SWAP_LINE__ lines). The template mirrors
# the documented >10GB default layout (ranges/percentages; src/obj
# minimums lowered so smaller disks still fit) with swap exact
# (<MiB>M) or omitted ('none'). Unset: no template, installer default.
# Caveat: supplying any template replaces the installer's size-tiered
# builtin, so other partitions follow this table, not the tier for
# the actual disk size; exact swap may round to disklabel alignment.
if [ -n "$SWAP_SIZE_ENV" ]; then
    {
        echo "/ 150M-1G 5%"
        [ "$SWAP_SIZE_ENV" = none ] || echo "swap ${SWAP_SIZE_ENV}M"
        echo "/tmp 120M-4G 8%"
        echo "/var 80M-4G 13%"
        echo "/usr 1500M-30G 10%"
        echo "/usr/X11R6 384M-1G 3%"
        echo "/usr/local 1G-20G 15%"
        echo "/usr/src 100M-3G 2%"
        echo "/usr/obj 100M-6G 4%"
        echo "/home 256M-* 40%"
    } > "$HTTP_ROOT/disklabel.template"
else
    rm -f "$HTTP_ROOT/disklabel.template"
fi
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# site tarball served nginx-only (0640) like install.conf.
secure_served "$HTTP_ROOT/install.conf" "$sets_dir/site${ver_token}.tgz"
mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/openbsd-pxe.conf ] && cp -a /etc/dnsmasq.d/openbsd-pxe.conf "/etc/dnsmasq.d/openbsd-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
prune_baks /etc/dnsmasq.d/openbsd-pxe.conf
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

OpenBSD $OPENBSD_VERSION $ARCH PXE server is up (ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER, disk=$TARGET_DISK, lease $TARGET_IP on $PXE_SUBNET/$PXE_PREFIXLEN).
PXE-boot the target (BIOS mode). Probe: interactive installer, disk
untouched (install.conf served with redacted '!' hash; do not pick
(A)utoinstall by hand). Install: autoinstall erases $TARGET_DISK, installs sets
from this server, reboots. Watch: journalctl -u dnsmasq -f and
/var/log/nginx/access.log. After install switch back to probe, or a
PXE-first target will reinstall itself.
EOF
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "Installed system: static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} gw $GATEWAY_IP dns $DNS_IP + IPv6 autoconf; ssh $ADMIN_USER@$TARGET_IP_STATIC"
fi
