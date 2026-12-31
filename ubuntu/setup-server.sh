#!/usr/bin/env bash
# Ubuntu PXE install server on Debian: dnsmasq proxyDHCP+TFTP (iPXE),
# nginx HTTP (kernel/initrd, iPXE script, cloud-init user-data/meta-data).
# Usage: sudo [ARCH=amd64] [ALLOW_INSTALL=0|1] ./setup-server.sh
#   ALLOW_INSTALL=0 probe (interactive; served user-data carries '!'
#     instead of the password hash)
#   ALLOW_INSTALL=1 autoinstall, ERASES the target disk (TARGET_DISK
#     from switch.sh --disk; empty = subiquity default, no match)
#   KVM_TEMPLATE=1 (switch.sh ubuntu-kvm): same install plus KVM host
#     packages (qemu-system-x86, libvirt, virtinst, ...), admin user
#     in libvirt+kvm groups, libvirtd enabled, default NAT network
#     autostart. Target needs VT-x/AMD-V in firmware.
#   LAMP_TEMPLATE=1 (switch.sh ubuntu-lamp): same install plus
#     apache2, mariadb-server, php, php-mysql, libapache2-mod-php;
#     apache2+mariadb enabled, web root /var/www/html.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Env overrides config.env for these two.
ARCH=${ARCH:-amd64}
ALLOW_INSTALL_ENV=${ALLOW_INSTALL:-}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_SUBNET_ENV=${PXE_SUBNET:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}
TARGET_DISK_ENV=${TARGET_DISK:-}
KVM_TEMPLATE=${KVM_TEMPLATE:-0}
LAMP_TEMPLATE=${LAMP_TEMPLATE:-0}
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}; KEYMAP_ENV=${KEYMAP:-}
LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}; SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
case "$KVM_TEMPLATE" in 0|1) ;; *) echo "ERROR: KVM_TEMPLATE must be 0 or 1" >&2; exit 1;; esac
case "$LAMP_TEMPLATE" in 0|1) ;; *) echo "ERROR: LAMP_TEMPLATE must be 0 or 1" >&2; exit 1;; esac
if [ "$KVM_TEMPLATE" = 1 ] && [ "$LAMP_TEMPLATE" = 1 ]; then echo "ERROR: KVM_TEMPLATE and LAMP_TEMPLATE are mutually exclusive" >&2; exit 1; fi
# Template default hostnames (explicit --hostname still wins).
if [ "$KVM_TEMPLATE" = 1 ] && [ -z "$HOSTNAME_ENV" ]; then HOSTNAME=ubuntu-kvm; fi
if [ "$LAMP_TEMPLATE" = 1 ] && [ -z "$HOSTNAME_ENV" ]; then HOSTNAME=ubuntu-lamp; fi
# Detected LAN prefix from switch.sh env wins over config.env's baked
# PXE_NETMASK=255.255.255.0 and over any /24 subnet derivation.
[ -n "$PXE_NETMASK_ENV" ] && PXE_NETMASK=$PXE_NETMASK_ENV
PXE_PREFIXLEN=${PXE_PREFIXLEN_ENV:-${PXE_PREFIXLEN:-}}
TARGET_DISK=${TARGET_DISK_ENV:-${TARGET_DISK:-}}
if [ -n "$PXE_PREFIXLEN" ]; then
    case "$PXE_PREFIXLEN" in *[!0-9]*|'') echo "ERROR: PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)" >&2; exit 1;; esac
    [ "$PXE_PREFIXLEN" -le 32 ] || { echo "ERROR: PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)" >&2; exit 1; }
    if [ -z "$PXE_NETMASK_ENV" ]; then
        # Env gave the prefix but no netmask: derive it, don't keep /24.
        if [ "$PXE_PREFIXLEN" -eq 0 ]; then _mask=0; else _mask=$(( (0xffffffff << (32 - PXE_PREFIXLEN)) & 0xffffffff )); fi
        PXE_NETMASK="$(( (_mask >> 24) & 255 )).$(( (_mask >> 16) & 255 )).$(( (_mask >> 8) & 255 )).$(( _mask & 255 ))"
        unset _mask
    fi
fi
if [ -n "$PXE_SUBNET_ENV" ]; then
    PXE_SUBNET=$PXE_SUBNET_ENV
elif [ -n "$PXE_PREFIXLEN" ] && [ -n "$PXE_IP" ]; then
    # Derive the subnet from PXE_IP/PXE_PREFIXLEN, not assuming /24.
    _o1=${PXE_IP%%.*}; _rest=${PXE_IP#*.}; _o2=${_rest%%.*}; _rest=${_rest#*.}; _o3=${_rest%%.*}; _o4=${_rest#*.}
    _ip=$(( (_o1 << 24) | (_o2 << 16) | (_o3 << 8) | _o4 ))
    if [ "$PXE_PREFIXLEN" -eq 0 ]; then _mask=0; else _mask=$(( (0xffffffff << (32 - PXE_PREFIXLEN)) & 0xffffffff )); fi
    _net=$(( _ip & _mask ))
    PXE_SUBNET="$(( (_net >> 24) & 255 )).$(( (_net >> 16) & 255 )).$(( (_net >> 8) & 255 )).$(( _net & 255 ))"
    unset _o1 _o2 _o3 _o4 _rest _ip _mask _net
else
    PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
fi
# --disk target (disk name without /dev/); empty keeps the current
# default (no storage match, subiquity picks the disk).
if [ -n "$TARGET_DISK" ]; then
    case "$TARGET_DISK" in *[!a-z0-9]*|[0-9]*) echo "ERROR: TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" >&2; exit 1;; esac
fi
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
# Probe redaction at the hash source: unless this is a real install,
# every rendered config carries '!' (locked) instead of the real hash,
# so fetching user-data in probe mode does not leak it.
[ "${ALLOW_INSTALL:-0}" = 1 ] || ADMIN_PASSWORD_HASH='!'
# --ssh-key / --ssh-password-auth from switch.sh (optional).
SSH_PUBKEY=${SSH_PUBKEY:-}
SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH:-yes}
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "ERROR: SSH_PASSWORD_AUTH must be yes or no" >&2; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = no ] && [ -z "$SSH_PUBKEY" ]; then
    echo "ERROR: SSH_PASSWORD_AUTH=no requires SSH_PUBKEY (use switch.sh --ssh-key FILE)" >&2; exit 1
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then SSH_ALLOW_PW=true; else SSH_ALLOW_PW=false; fi

# RELEASE env (e.g. 22.04) overrides UBUNTU_VERSION; ISO name derived.
case "${RELEASE:-$UBUNTU_VERSION}" in [0-9][0-9].[0-9][0-9]) ;; *) echo "ERROR: RELEASE must look like 26.04 (got: ${RELEASE:-})" >&2; exit 1;; esac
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

# --- switch.sh options (env; empty/absent = current defaults, so a
# standalone run renders exactly as before). Env wins over config.env
# (TIMEZONE); the rest have no config.env entry. Validated here too
# because these setups may run standalone.
EXTRA_PACKAGES=$EXTRA_PACKAGES_ENV
KEYMAP=${KEYMAP_ENV:-gb}
LOCALE=${LOCALE_ENV:-en_GB.UTF-8}
DOMAIN=${DOMAIN_ENV:-lan}
SWAP_SIZE=$SWAP_SIZE_ENV
FILESYSTEM=$FILESYSTEM_ENV
TIMEZONE=${TIMEZONE_ENV:-${TIMEZONE:-Europe/London}}
case "$LOCALE" in *[!A-Za-z0-9_.@-]*|.*|*..*|'') die "LOCALE must look like en_GB.UTF-8 (got: $LOCALE)" ;; esac
case "$KEYMAP" in *[!a-z0-9_-]*|'') die "KEYMAP must be an xkb layout like gb or us (got: $KEYMAP)" ;; esac
case "$DOMAIN" in *[!A-Za-z0-9.-]*|.*|*.|*..*|-*|*-|*.-*|*-.*|'') die "DOMAIN must be a DNS domain like lan or home.arpa (got: $DOMAIN)" ;; esac
case "$TIMEZONE" in *[!A-Za-z0-9_+/-]*|/*|*/|*//*|*..*|'') die "TIMEZONE must be a tzdata name like Europe/London (got: $TIMEZONE)" ;; esac
case "$FILESYSTEM" in ''|ext4|xfs|btrfs) ;; *) die "FILESYSTEM must be ext4, xfs or btrfs (got: $FILESYSTEM)" ;; esac
case "$SWAP_SIZE" in
    ''|none) ;;
    *[!0-9]*) die "SWAP_SIZE must be empty, none, or a size in MiB (got: $SWAP_SIZE)" ;;
    *) { [ "$SWAP_SIZE" -ge 1 ] && [ "$SWAP_SIZE" -le 1048576 ]; } || die "SWAP_SIZE must be 1-1048576 MiB or none (got: $SWAP_SIZE)" ;;
esac
case "$EXTRA_PACKAGES" in ,*|*,|*,,*) die "EXTRA_PACKAGES must be a comma-separated package list with no empty entries" ;; esac
EXTRA_PACKAGES_SPACE=
_rest=$EXTRA_PACKAGES
while [ -n "$_rest" ]; do
    case "$_rest" in *,*) _pkg=${_rest%%,*}; _rest=${_rest#*,} ;; *) _pkg=$_rest; _rest= ;; esac
    case "$_pkg" in ''|*[!a-z0-9+.-]*|[!a-z0-9]*) die "EXTRA_PACKAGES: bad package name '$_pkg' (comma-separated, no spaces)" ;; esac
    EXTRA_PACKAGES_SPACE="$EXTRA_PACKAGES_SPACE $_pkg"
done
unset _rest _pkg
# Filesystem: the direct layout is ext4. xfs/btrfs would need a custom
# curtin storage config, which cannot branch on boot firmware (ESP vs
# bios_grub) the way the guided layout does, and the btrfs layout is
# not in Ubuntu 26.04's subiquity; refuse rather than guess.
case "$FILESYSTEM" in
    ''|ext4) ;;
    *) die "FILESYSTEM=$FILESYSTEM not supported for ubuntu (direct layout is ext4; xfs/btrfs need a custom storage config that cannot follow boot firmware) - use ext4 or leave unset" ;;
esac
# Swap: curtin swapfile size via storage.swap (M = MiB); none = 0.
SWAP_SIZE_VALUE=
case "$SWAP_SIZE" in
    '') ;;
    none) SWAP_SIZE_VALUE=0 ;;
    *) SWAP_SIZE_VALUE="${SWAP_SIZE}M" ;;
esac
# Extra packages as YAML list items (literal \n for GNU sed; package
# names are validated above, so no sed-special characters can occur).
EXTRA_PACKAGES_YAML=
_rest=$EXTRA_PACKAGES
while [ -n "$_rest" ]; do
    case "$_rest" in *,*) _pkg=${_rest%%,*}; _rest=${_rest#*,} ;; *) _pkg=$_rest; _rest= ;; esac
    EXTRA_PACKAGES_YAML="${EXTRA_PACKAGES_YAML:+$EXTRA_PACKAGES_YAML\\n}    - $_pkg"
done
unset _rest _pkg
# Template packages as YAML list items (same literal-\n trick).
# KVM host packages (Ubuntu 26.04 names; qemu-kvm is only a virtual
# package there with no installation candidate). --packages appends.
KVM_PACKAGES_YAML=
if [ "$KVM_TEMPLATE" = 1 ]; then
    for _pkg in qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients bridge-utils virtinst cpu-checker; do
        KVM_PACKAGES_YAML="${KVM_PACKAGES_YAML:+$KVM_PACKAGES_YAML\\n}    - $_pkg"
    done
    unset _pkg
fi
# LAMP packages (Ubuntu 26.04 names; php/libapache2-mod-php/php-mysql
# are version-tracking metapackages: PHP 8.5 on 26.04).
LAMP_PACKAGES_YAML=
if [ "$LAMP_TEMPLATE" = 1 ]; then
    for _pkg in apache2 mariadb-server php php-mysql libapache2-mod-php; do
        LAMP_PACKAGES_YAML="${LAMP_PACKAGES_YAML:+$LAMP_PACKAGES_YAML\\n}    - $_pkg"
    done
    unset _pkg
fi

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
case "$ARCH" in
    amd64) ;;
    i386) die "Ubuntu dropped i386 after 18.04; no i386 netboot/autoinstall exists for 26.04. Use ARCH=amd64 (needs a 64-bit CPU - the target old 32-bit CPU cannot run this)." ;;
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
# Checksum status: the loose netboot/amd64/{linux,initrd} have no
# published SHA256SUMS entry (that dir has no sums file; the release
# dir SHA256SUMS covers the ISO and the netboot tarball, neither of
# which setup downloads - the target fetches the ISO itself). So
# kernel/initrd rely on HTTPS, downloaded to .part and moved into
# place only when complete. What setup can verify against the
# release SHA256SUMS is that ISO_URL still names a published ISO
# (catches a stale point release before the target 404s on it).
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fL --retry 3 -o "$tmp/SHA256SUMS" \
    "https://releases.ubuntu.com/${UBUNTU_VERSION}/SHA256SUMS" || \
    die "could not fetch SHA256SUMS for Ubuntu ${UBUNTU_VERSION}"
case "$ISO_URL" in
    "https://releases.ubuntu.com/${UBUNTU_VERSION}/"*)
        iso_name=${ISO_URL##*/}
        awk -v n="$iso_name" '{p=$2; sub(/^\*/,"",p); if (p == n) found=1} END {exit !found}' "$tmp/SHA256SUMS" || \
            die "ISO_URL basename $iso_name is not in https://releases.ubuntu.com/${UBUNTU_VERSION}/SHA256SUMS (stale point release? bump ISO_URL in config.env)"
        echo "SHA256SUMS lists $iso_name (ISO itself is fetched by the target, not verified here)"
        ;;
    *)
        echo "NOTE: ISO_URL is not on releases.ubuntu.com/${UBUNTU_VERSION}/; skipping SHA256SUMS listing check"
        ;;
esac
for f in linux initrd; do
    curl -fL --retry 3 -o "$HTTP_ROOT/$f.part" "$base/$f"
    mv "$HTTP_ROOT/$f.part" "$HTTP_ROOT/$f"
done
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

if [ "$ALLOW_INSTALL" = 1 ]; then AUTOINSTALL=autoinstall; else AUTOINSTALL=""; fi


sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Hash-bearing served files: nginx-only read (0640 root:NGINX_USER),
# docroot 0750 root:NGINX_USER (leaf only; parents stay traversable).
# Kernel/initrd/boot.ipxe/meta-data stay 0644, TFTP stays a+rX. No
# done/ watcher or DAV writes here, so no group-write is needed.
NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { # files with password hash: nginx-only read
    for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done
    chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"
}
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
        -e "s|__GATEWAY_IP__|$(sed_escape "$GATEWAY_IP")|g" \
        -e "s|__DNS_IP__|$(sed_escape "$DNS_IP")|g" \
        -e "s|__TARGET_IP_STATIC__|$(sed_escape "$TARGET_IP_STATIC")|g" \
        -e "s|__TARGET_PREFIXLEN__|$(sed_escape "$TARGET_PREFIXLEN")|g" \
        -e "s|__DHCP4__|$(sed_escape "$DHCP4")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__UBUNTU_VERSION__|$(sed_escape "$UBUNTU_VERSION")|g" \
        -e "s|__ISO_URL__|$(sed_escape "$ISO_URL")|g" \
        -e "s|__AUTOINSTALL__|$(sed_escape "$AUTOINSTALL")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__KEYMAP__|$(sed_escape "$KEYMAP")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__SWAP_SIZE_VALUE__|$(sed_escape "$SWAP_SIZE_VALUE")|g" \
        -e "s|__KVM_PACKAGES_YAML__|$KVM_PACKAGES_YAML|g" \
        -e "s|__LAMP_PACKAGES_YAML__|$LAMP_PACKAGES_YAML|g" \
        -e "s|__EXTRA_PACKAGES_YAML__|$EXTRA_PACKAGES_YAML|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed -e 's| *__STATIC_LINE__||g' -e '/__DHCP_LINE__/d'; else sed -e 's| *__DHCP_LINE__||g' -e '/__STATIC_LINE__/d'; fi; } \
             | { if [ -n "$DOMAIN_ENV" ]; then sed 's| *__DOMAIN_LINE__||g'; else sed '/__DOMAIN_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_DISK" ]; then sed 's| *__DISK_LINE__||g'; else sed '/__DISK_LINE__/d'; fi; } \
             | { if [ -n "$SWAP_SIZE" ]; then sed 's| *__SWAP_LINE__||g'; else sed '/__SWAP_LINE__/d'; fi; } \
             | { if [ -n "$EXTRA_PACKAGES" ]; then sed 's| *__EXTRA_PACKAGES_LINE__||g'; else sed '/__EXTRA_PACKAGES_LINE__/d'; fi; } \
             | { if [ "$KVM_TEMPLATE" = 1 ]; then sed 's| *__KVM_LINE__||g'; else sed '/__KVM_LINE__/d'; fi; } \
             | { if [ "$LAMP_TEMPLATE" = 1 ]; then sed 's| *__LAMP_LINE__||g'; else sed '/__LAMP_LINE__/d'; fi; } \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } \
             | { if [ "$KVM_TEMPLATE" = 1 ] || [ "$LAMP_TEMPLATE" = 1 ] || [ -n "$PXE_DONE_URL" ]; then sed 's| *__LATE_COMMANDS_LINE__||g'; else sed '/__LATE_COMMANDS_LINE__/d'; fi; } > "$2"
}

log "Rendering configs, iPXE script and cloud-init data"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/user-data.in" "$HTTP_ROOT/user-data"
render "$script_dir/templates/meta-data.in" "$HTTP_ROOT/meta-data"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/meta-data" "$HTTP_ROOT/linux" "$HTTP_ROOT/initrd"
# After the a+rX above: user-data is the hash-bearing file.
secure_served "$HTTP_ROOT/user-data"
mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/ubuntu-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/ubuntu-pxe.conf "/etc/dnsmasq.d/ubuntu-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/ubuntu-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done
fi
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

Ubuntu PXE server is up. ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL KVM_TEMPLATE=$KVM_TEMPLATE LAMP_TEMPLATE=$LAMP_TEMPLATE
Watch progress: journalctl -u dnsmasq -f ; tail -f /var/log/nginx/access.log

PXE-boot the amd64 target. iPXE loads the Ubuntu netboot kernel/initrd,
which fetch the server ISO from:
  $ISO_URL
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    if [ -n "$TARGET_DISK" ]; then disk_desc="/dev/$TARGET_DISK"; else disk_desc="the target disk (subiquity default, no --disk match)"; fi
    echo "AUTOINSTALL: unattended, ERASES $disk_desc, user $ADMIN_USER, $NET_DESC, then reboots."
        echo "ssh $ADMIN_USER@$SSH_ADDR$SSH_HINT"
else
    echo "Probe mode: interactive installer, disk untouched until you confirm"
    echo "in the installer. For unattended erase-install rerun with:"
    echo "  sudo ALLOW_INSTALL=1 ADMIN_USER=alice PASSWORD_HASH_SHA512=<hash> ./setup-server.sh"
fi

if [ "$KVM_TEMPLATE" = 1 ]; then
    echo "KVM host: libvirtd enabled, default NAT network autostart, $ADMIN_USER in libvirt+kvm groups."
    echo "Needs VT-x/AMD-V enabled in target firmware - verify after install: kvm-ok; virsh net-list --all"
    echo "Nested virtualization and IOMMU are NOT enabled by default (kernel cmdline / module options if you want them)."
fi
if [ "$LAMP_TEMPLATE" = 1 ]; then
    echo "LAMP: apache2+mariadb enabled, web root /var/www/html (default page), PHP via mod_php."
    echo "No firewall is configured: Apache listens on port 80; MariaDB binds localhost only by default (3306 not exposed). Run mariadb-secure-installation after first boot."
fi
