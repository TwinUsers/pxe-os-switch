#!/usr/bin/env bash
# Debian PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (kernel/initrd/preseed over HTTP). ARCH and ALLOW_INSTALL come from
# the environment (parent switch script).
#   ARCH=i386  -> Debian 12 bookworm (last i386 release)
#   ARCH=amd64 -> Debian 13 trixie
#   ALLOW_INSTALL=0 probe (interactive installer, disk untouched;
#     served preseed.cfg carries '!' instead of the password hash)
#   ALLOW_INSTALL=1 unattended install, ERASES the target disk
#     (TARGET_DISK from switch.sh --disk, default sda)
#   KVM_TEMPLATE=1 (switch.sh debian-kvm): same install plus KVM host
#     packages (qemu-system-x86, libvirt, virtinst, ...), admin user
#     in libvirt+kvm groups, libvirtd enabled, default NAT network
#     autostart. amd64 only; target needs VT-x/AMD-V in firmware.
#   LAMP_TEMPLATE=1 (switch.sh debian-lamp): same install plus
#     apache2, mariadb-server, php, php-mysql, libapache2-mod-php;
#     apache2+mariadb enabled, web root /var/www/html. Both arches
#     (amd64 Debian 13/PHP 8.4, i386 Debian 12/PHP 8.2).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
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
if [ "$KVM_TEMPLATE" = 1 ] && [ -z "$HOSTNAME_ENV" ]; then HOSTNAME=debian-kvm; fi
if [ "$LAMP_TEMPLATE" = 1 ] && [ -z "$HOSTNAME_ENV" ]; then HOSTNAME=debian-lamp; fi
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
# --disk target (disk name without /dev/); default sda as before.
if [ -n "$TARGET_DISK" ]; then
    case "$TARGET_DISK" in *[!a-z0-9]*|[0-9]*) echo "ERROR: TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" >&2; exit 1;; esac
fi
TARGET_DISK=${TARGET_DISK:-sda}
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
# Probe redaction at the hash source: unless this is a real install,
# every rendered config carries '!' (locked) instead of the real hash,
# so fetching preseed.cfg in probe mode does not leak it.
[ "$ALLOW_INSTALL" = 1 ] || ADMIN_PASSWORD_HASH='!'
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
if [ "$KVM_TEMPLATE" = 1 ] && [ "$ARCH" != amd64 ]; then
    die "debian-kvm is amd64 only (KVM host needs a 64-bit CPU with VT-x/AMD-V); use ARCH=amd64"
fi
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
# KVM host packages (Debian 12/13 names; qemu-kvm is only a virtual
# package provided by qemu-system-x86). --packages appends on top.
KVM_PACKAGES_SPACE=
if [ "$KVM_TEMPLATE" = 1 ]; then
    KVM_PACKAGES_SPACE=' qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients bridge-utils virtinst cpu-checker'
fi
# LAMP packages (Debian 12/13 names; php/libapache2-mod-php/php-mysql
# are version-tracking metapackages: PHP 8.2 on 12, 8.4 on 13).
# --packages appends on top.
LAMP_PACKAGES_SPACE=
if [ "$LAMP_TEMPLATE" = 1 ]; then
    LAMP_PACKAGES_SPACE=' apache2 mariadb-server php php-mysql libapache2-mod-php'
fi
# Root filesystem for the expert recipe (atomic default is ext4).
ROOT_FILESYSTEM=${FILESYSTEM:-ext4}
# Recipe name: atomic untouched unless SWAP_SIZE forces expert_recipe.
if [ -n "$SWAP_SIZE" ]; then RECIPE_NAME=pxe; else RECIPE_NAME=atomic; fi
# partman recipe sizes are decimal MB, not MiB, and partman rounds to
# 1MiB alignment: convert MiB -> MB rounding up so the aligned swap
# partition lands on the requested MiB (see preseed template).
SWAP_RECIPE_MB=
if [ -n "$SWAP_SIZE" ] && [ "$SWAP_SIZE" != none ]; then
    SWAP_RECIPE_MB=$(( (SWAP_SIZE * 1048576 + 999999) / 1000000 ))
fi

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
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

log "Downloading Debian $SUITE $ARCH netboot installer"
# No cache: download to a temp dir and only install into HTTP_ROOT
# after checksum verification, so a bad/truncated download never
# replaces the served kernel/initrd.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
images_url="https://deb.debian.org/debian/dists/$SUITE/main/installer-$ARCH/current/images"
curl -fL --retry 3 -o "$tmp/netboot.tar.gz.part" \
    "$images_url/netboot/netboot.tar.gz"
mv "$tmp/netboot.tar.gz.part" "$tmp/netboot.tar.gz"
# SHA256SUMS lives in the images dir (parent of netboot/); fall back to
# the netboot dir in case upstream moves it. Entries are paths like
# ./netboot/debian-installer/<arch>/linux - match by suffix.
curl -fL --retry 3 -o "$tmp/SHA256SUMS" "$images_url/SHA256SUMS" || \
    curl -fL --retry 3 -o "$tmp/SHA256SUMS" "$images_url/netboot/SHA256SUMS" || \
    die "could not fetch SHA256SUMS for Debian $SUITE $ARCH netboot"
verify_sha256() { # $1 = path suffix in SHA256SUMS, $2 = local file
    _want=$(awk -v suf="$1" '{p=$2; sub(/^\*/,"",p); sub(/^\.\//,"",p); if (p == suf || substr(p, length(p)-length(suf)) == "/" suf) {print $1; exit}}' "$tmp/SHA256SUMS")
    [ -n "$_want" ] || die "no SHA256SUMS entry for $1; refusing unverified download"
    printf '%s  %s\n' "$_want" "$2" | sha256sum -c - >/dev/null || \
        die "SHA256 mismatch for $1; refusing to serve it"
    echo "SHA256 OK: $1"
    unset _want
}
verify_sha256 "netboot.tar.gz" "$tmp/netboot.tar.gz"
tar xzf "$tmp/netboot.tar.gz" -C "$tmp" \
    "debian-installer/$ARCH/linux" "debian-installer/$ARCH/initrd.gz"
verify_sha256 "debian-installer/$ARCH/linux" "$tmp/debian-installer/$ARCH/linux"
verify_sha256 "debian-installer/$ARCH/initrd.gz" "$tmp/debian-installer/$ARCH/initrd.gz"
install -m 0644 "$tmp/debian-installer/$ARCH/linux" "$HTTP_ROOT/linux"
install -m 0644 "$tmp/debian-installer/$ARCH/initrd.gz" "$HTTP_ROOT/initrd.gz"

if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="auto=true priority=critical preseed/url=http://$PXE_IP:$HTTP_PORT/preseed.cfg netcfg/choose_interface=auto hostname=$HOSTNAME domain=$DOMAIN --- quiet"
else
    KERNEL_ARGS="preseed/url=http://$PXE_IP:$HTTP_PORT/preseed-probe.cfg hostname=$HOSTNAME domain=$DOMAIN --- quiet"
fi


sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Hash-bearing served files: nginx-only read (0640 root:NGINX_USER),
# docroot 0750 root:NGINX_USER (leaf only; parents stay traversable).
# Kernel/initrd/boot.ipxe stay 0644, TFTP stays a+rX. No done/ watcher
# or DAV writes here, so no group-write is needed.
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
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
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
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__KEYMAP__|$(sed_escape "$KEYMAP")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__EXTRA_PACKAGES_SPACE__|$(sed_escape "$EXTRA_PACKAGES_SPACE")|g" \
        -e "s|__KVM_PACKAGES_SPACE__|$(sed_escape "$KVM_PACKAGES_SPACE")|g" \
        -e "s|__LAMP_PACKAGES_SPACE__|$(sed_escape "$LAMP_PACKAGES_SPACE")|g" \
        -e "s|__FILESYSTEM__|$(sed_escape "$FILESYSTEM")|g" \
        -e "s|__ROOT_FILESYSTEM__|$(sed_escape "$ROOT_FILESYSTEM")|g" \
        -e "s|__RECIPE_NAME__|$(sed_escape "$RECIPE_NAME")|g" \
        -e "s|__SWAP_RECIPE_MB__|$(sed_escape "$SWAP_RECIPE_MB")|g" \
        "$1" | { if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi; } \
             | { if [ -n "$TARGET_IP_STATIC" ]; then sed -e 's| *__STATIC_LINE__||g' -e '/__DHCP_LINE__/d'; else sed -e 's| *__DHCP_LINE__||g' -e '/__STATIC_LINE__/d'; fi; } \
             | { if [ -n "$FILESYSTEM" ]; then sed 's| *__FS_LINE__||g'; else sed '/__FS_LINE__/d'; fi; } \
             | { if [ -n "$SWAP_SIZE" ]; then sed 's| *__RECIPE_LINE__||g'; else sed '/__RECIPE_LINE__/d'; fi; } \
             | { if [ -n "$SWAP_RECIPE_MB" ]; then sed 's| *__SWAP_PART_LINE__||g'; else sed '/__SWAP_PART_LINE__/d'; fi; } \
             | { if [ "$SWAP_SIZE" = none ]; then sed 's| *__NOSWAP_LINE__||g'; else sed '/__NOSWAP_LINE__/d'; fi; } \
             | { if [ "$EFF_FIRMWARE" != bios ]; then sed 's| *__ESP_LINE__||g'; else sed '/__ESP_LINE__/d'; fi; } \
             | { if [ "$EFF_FIRMWARE" != uefi ]; then sed 's| *__BIOSGRUB_LINE__||g'; else sed '/__BIOSGRUB_LINE__/d'; fi; } \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } \
             | { if [ "$KVM_TEMPLATE" = 1 ]; then sed 's| *__KVM_LINE__||g'; else sed '/__KVM_LINE__/d'; fi; } \
             | { if [ "$LAMP_TEMPLATE" = 1 ]; then sed 's| *__LAMP_LINE__||g'; else sed '/__LAMP_LINE__/d'; fi; } > "$2"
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
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/preseed-probe.cfg" \
           "$HTTP_ROOT/linux" "$HTTP_ROOT/initrd.gz"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# After the a+rX above: preseed.cfg is the hash-bearing file
# (preseed-probe.cfg has no hash and stays 0644).
secure_served "$HTTP_ROOT/preseed.cfg"

mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/debian-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/debian-pxe.conf "/etc/dnsmasq.d/debian-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/debian-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done
fi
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

Debian PXE server is up: $SUITE $ARCH, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER, KVM_TEMPLATE=$KVM_TEMPLATE, LAMP_TEMPLATE=$LAMP_TEMPLATE
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/debian-pxe-access.log

PXE-boot the target. iPXE loads the installer kernel+initrd over HTTP.
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "UNATTENDED INSTALL: /dev/$TARGET_DISK on the target will be ERASED."
else
    echo "Probe mode: interactive installer, no partitioning answers. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$SSH_ADDR (static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} + IPv6 autoconfig; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@$SSH_ADDR (check router leases; sudo for root)."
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
