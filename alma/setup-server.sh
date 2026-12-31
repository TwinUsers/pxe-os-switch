#!/usr/bin/env bash
# AlmaLinux PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (Anaconda kernel/initrd + kickstart over HTTP). ARCH, RELEASE and
# ALLOW_INSTALL come from the environment (parent switch script).
#   ARCH=amd64 only (RHEL clones dropped i686)
#   RELEASE=<version> e.g. 10 or 9 (major = latest point release; default 10)
#   ALLOW_INSTALL=0 probe (interactive Anaconda, disk untouched)
#   ALLOW_INSTALL=1 unattended kickstart, ERASES the target's disk
#   TARGET_DISK=<name> (sda/nvme0n1/vda, no /dev/) restricts the
#     kickstart erase/install to that disk; empty = ALL disks erased.
#   PXE_PREFIXLEN/PXE_NETMASK/PXE_SUBNET: detected LAN prefix from
#     switch.sh; env wins over config.env (no assumed /24).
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
PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}; PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_SUBNET_ENV=${PXE_SUBNET:-}
TARGET_DISK=${TARGET_DISK:-}; TARGET_DISK=${TARGET_DISK#/dev/}
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}; KEYMAP_ENV=${KEYMAP:-}
LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}; SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
# Detected LAN prefix (env from switch.sh) wins over config.env's baked
# PXE_NETMASK=255.255.255.0; subnet is never derived as an assumed /24.
PXE_PREFIXLEN=${PXE_PREFIXLEN_ENV:-${PXE_PREFIXLEN:-}}
case "$PXE_PREFIXLEN" in ""|*[!0-9]*) [ -z "$PXE_PREFIXLEN" ] || { echo "ERROR: PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)" >&2; exit 1; } ;; *) [ "$PXE_PREFIXLEN" -le 32 ] || { echo "ERROR: PXE_PREFIXLEN must be 0-32 (got: $PXE_PREFIXLEN)" >&2; exit 1; } ;; esac
if [ -n "$PXE_NETMASK_ENV" ]; then
    PXE_NETMASK=$PXE_NETMASK_ENV
elif [ -n "$PXE_PREFIXLEN_ENV" ]; then
    _bits=$PXE_PREFIXLEN; PXE_NETMASK=""
    for _i in 1 2 3 4; do
        if [ "$_bits" -ge 8 ]; then _octet=255; _bits=$((_bits - 8))
        elif [ "$_bits" -le 0 ]; then _octet=0
        else _octet=$((256 - (1 << (8 - _bits)))); _bits=0; fi
        PXE_NETMASK="${PXE_NETMASK:+$PXE_NETMASK.}$_octet"
    done
else
    PXE_NETMASK=${PXE_NETMASK:-255.255.255.0}
fi
PXE_SUBNET=${PXE_SUBNET_ENV:-${PXE_SUBNET:-}}
if [ -z "$PXE_SUBNET" ] && [ -n "$PXE_IP" ]; then
    # Fallback (no detected subnet passed): network address = PXE_IP AND
    # PXE_NETMASK, whatever the prefix length actually is.
    IFS=. read -r _a _b _c _d <<<"$PXE_IP"
    IFS=. read -r _w _x _y _z <<<"$PXE_NETMASK"
    for _o in "$_a" "$_b" "$_c" "$_d" "$_w" "$_x" "$_y" "$_z"; do
        case "$_o" in ""|*[!0-9]*) echo "ERROR: bad PXE_IP/PXE_NETMASK ($PXE_IP/$PXE_NETMASK)" >&2; exit 1 ;; esac
        [ "$_o" -le 255 ] || { echo "ERROR: bad PXE_IP/PXE_NETMASK ($PXE_IP/$PXE_NETMASK)" >&2; exit 1; }
    done
    PXE_SUBNET="$((_a & _w)).$((_b & _x)).$((_c & _y)).$((_d & _z))"
fi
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
# Probe mode: Anaconda gets no inst.ks, so the served ks.cfg must not
# carry the real hash - redact to '!' placeholder. Real hash only when
# ALLOW_INSTALL=1.
if [ "$ALLOW_INSTALL" = 1 ]; then
    ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
else
    ADMIN_PASSWORD_HASH='!'
fi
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
    i386) die "AlmaLinux is x86_64-only (RHEL clones dropped i686); no 32-bit installer. Use ARCH=amd64 (needs a 64-bit CPU)." ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
case "$RELEASE" in [0-9]|[0-9][0-9]|[0-9].[0-9]|[0-9][0-9].[0-9]) ;; *) die "RELEASE must be a AlmaLinux version, e.g. 10, 9 or 10.3 (got: $RELEASE)" ;; esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
case "$TARGET_DISK" in
    "") ;;
    [a-z]*[!a-z0-9]*) die "TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" ;;
    [a-z]*) ;;
    *) die "TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" ;;
esac
if [ -z "$TARGET_DISK" ]; then
    echo "WARNING: no --disk: kickstart erases ALL disks" >&2
    [ "$ALLOW_INSTALL" = 1 ] || echo "         (probe mode: kickstart is not used and the disk is untouched; this applies if you switch to --install without --disk)" >&2
fi
REPO_URL=${REPO_URL//__RELEASE__/$RELEASE}
APPSTREAM_URL=${REPO_URL/BaseOS/AppStream}
echo "Firmware: $FIRMWARE (kickstart autopart follows boot mode; forcing restricts PXE chainload)"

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
    case "$_pkg" in ''|*[!A-Za-z0-9._+-]*|[!A-Za-z0-9]*) die "EXTRA_PACKAGES: bad package name '$_pkg' (comma-separated, no spaces)" ;; esac
    EXTRA_PACKAGES_SPACE="$EXTRA_PACKAGES_SPACE $_pkg"
done
unset _rest _pkg
# Domain: only when DOMAIN is set explicitly does the kickstart
# hostname become an FQDN (host.domain, which also sets the search
# domain via NetworkManager); unset keeps the short hostname as before.
if [ -n "$DOMAIN_ENV" ]; then HOSTNAME_FQDN="$HOSTNAME.$DOMAIN"; else HOSTNAME_FQDN=$HOSTNAME; fi
# btrfs was removed from RHEL 8+ anaconda/kickstart; AlmaLinux 10
# re-added it (deviation from RHEL), AlmaLinux 9 does not have it.
if [ "$FILESYSTEM" = btrfs ]; then
    case "$RELEASE" in
        9|9.*) die "FILESYSTEM=btrfs not supported for AlmaLinux 9 (btrfs removed from RHEL-family anaconda; AlmaLinux 10 re-added it) - use ext4/xfs or --release 10" ;;
    esac
fi
# autopart: default exactly as before. ext4/xfs via --fstype on the
# plain layout; btrfs is a partitioning scheme (--type=btrfs, cannot
# combine with --fstype). SWAP_SIZE set -> --noswap plus an exact-size
# swapfile from %post (see ks.cfg.in); none -> just --noswap.
AUTOPART_ARGS="--type=plain"
case "$FILESYSTEM" in
    '') ;;
    ext4|xfs) AUTOPART_ARGS="--type=plain --fstype=$FILESYSTEM" ;;
    btrfs) AUTOPART_ARGS="--type=btrfs" ;;
esac
[ -n "$SWAP_SIZE" ] && AUTOPART_ARGS="$AUTOPART_ARGS --noswap"
SWAP_BYTES=
if [ -n "$SWAP_SIZE" ] && [ "$SWAP_SIZE" != none ]; then
    SWAP_BYTES=$((SWAP_SIZE * 1048576))
fi
# Extra packages, one per line for %packages (literal \n for GNU sed;
# package names are validated above, so no sed-special characters).
EXTRA_PACKAGES_LINES=
_rest=$EXTRA_PACKAGES
while [ -n "$_rest" ]; do
    case "$_rest" in *,*) _pkg=${_rest%%,*}; _rest=${_rest#*,} ;; *) _pkg=$_rest; _rest= ;; esac
    EXTRA_PACKAGES_LINES="${EXTRA_PACKAGES_LINES:+$EXTRA_PACKAGES_LINES\\n}$_pkg"
done
unset _rest _pkg

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates

NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done; chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"; }

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT" "$CACHE_DIR"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

log "Downloading AlmaLinux $RELEASE pxeboot kernel + initrd (cached)"
# The install tree's .treeinfo publishes sha256 for the pxeboot
# kernel/initrd - verify against it. (.treeinfo is unsigned and comes
# from the same TLS origin, so this catches corruption/stale cache;
# the trust root is still TLS to the mirror.)
treeinfo=$(curl -fsSL --retry 3 "${REPO_URL}.treeinfo") || die "could not fetch ${REPO_URL}.treeinfo to verify pxeboot checksums"
for f in vmlinuz initrd.img; do
    want=$(printf '%s\n' "$treeinfo" | awk -v k="images/pxeboot/$f" '$1 == k && $2 == "=" { sub(/^sha256:/, "", $3); print $3; exit }')
    case "$want" in *[!0-9a-f]*|"") die "no sha256 for images/pxeboot/$f in ${REPO_URL}.treeinfo" ;; esac
    [ "${#want}" -eq 64 ] || die "bad sha256 for images/pxeboot/$f in ${REPO_URL}.treeinfo: $want"
    cache="$CACHE_DIR/alma-$RELEASE-$f"
    if [ ! -s "$cache" ] || [ "$(sha256sum "$cache" | awk '{print $1}')" != "$want" ]; then
        # Missing, or stale cache (point release / rolling compose moved
        # under the same RELEASE): fetch fresh and verify before use.
        curl -fL --retry 3 -o "$cache.part" "${REPO_URL}images/pxeboot/$f"
        got=$(sha256sum "$cache.part" | awk '{print $1}')
        if [ "$got" != "$want" ]; then
            rm -f "$cache.part"
            die "sha256 mismatch for $f: got $got, .treeinfo says $want - refusing to serve unverified installer"
        fi
        mv "$cache.part" "$cache"
    fi
    install -m 0644 "$cache" "$HTTP_ROOT/$f"
done

if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="inst.ks=http://$PXE_IP:$HTTP_PORT/ks.cfg inst.repo=$REPO_URL ip=dhcp quiet"
else
    # Probe: interactive Anaconda, no kickstart, disk untouched.
    KERNEL_ARGS="inst.repo=$REPO_URL ip=dhcp quiet"
fi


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
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__KEYMAP__|$(sed_escape "$KEYMAP")|g" \
        -e "s|__HOSTNAME_FQDN__|$(sed_escape "$HOSTNAME_FQDN")|g" \
        -e "s|__AUTOPART_ARGS__|$(sed_escape "$AUTOPART_ARGS")|g" \
        -e "s|__FILESYSTEM__|$(sed_escape "$FILESYSTEM")|g" \
        -e "s|__SWAP_SIZE__|$(sed_escape "$SWAP_SIZE")|g" \
        -e "s|__SWAP_BYTES__|$(sed_escape "$SWAP_BYTES")|g" \
        -e "s|__EXTRA_PACKAGES_LINES__|$EXTRA_PACKAGES_LINES|g" \
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | if [ -n "$TARGET_DISK" ]; then sed -e 's| *__DISK_LINE__||g' -e '/__NO_DISK_LINE__/d'; else sed -e '/__DISK_LINE__/d' -e 's| *__NO_DISK_LINE__||g'; fi \
             | if [ -n "$EXTRA_PACKAGES" ]; then sed 's| *__EXTRA_PACKAGES_LINE__||g'; else sed '/__EXTRA_PACKAGES_LINE__/d'; fi \
             | if [ -n "$SWAP_BYTES" ]; then sed 's| *__SWAPFILE_LINE__||g'; else sed '/__SWAPFILE_LINE__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, kickstart and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/ks.cfg.in" "$HTTP_ROOT/ks.cfg"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# Kernel/initrd/boot script stay world-readable 0644; ks.cfg (password
# hash in install mode) and the HTTP docroot are nginx-group only.
chmod 0644 "$HTTP_ROOT/vmlinuz" "$HTTP_ROOT/initrd.img" "$HTTP_ROOT/boot.ipxe"
secure_served "$HTTP_ROOT/ks.cfg"

mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/alma-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/alma-pxe.conf "/etc/dnsmasq.d/alma-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/alma-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r _bak; do rm -f "$_bak"; done
fi
render "$script_dir/templates/dnsmasq-alma-pxe.conf.in" /etc/dnsmasq.d/alma-pxe.conf
if [ "$FIRMWARE" != auto ]; then
    if [ "$FIRMWARE" = bios ]; then
        sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/alma-pxe.conf
    elif [ "$FIRMWARE" = uefi ]; then
        sed -i -e '/tag:bios/d' /etc/dnsmasq.d/alma-pxe.conf
    fi
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-alma-pxe.conf.in" /etc/nginx/sites-available/alma-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/alma-pxe /etc/nginx/sites-enabled/alma-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-alma-pxe.conf.in" /etc/nginx/conf.d/alma-pxe.conf
fi

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

AlmaLinux PXE server is up: AlmaLinux $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/alma-pxe-access.log

PXE-boot the target. iPXE loads the Anaconda kernel+initrd over HTTP;
packages come from $REPO_URL + AppStream (target needs internet).
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    if [ -n "$TARGET_DISK" ]; then
        echo "UNATTENDED INSTALL: only /dev/$TARGET_DISK will be ERASED (ignoredisk --only-use=$TARGET_DISK, clearpart --all --drives=$TARGET_DISK)."
    else
        echo "UNATTENDED INSTALL: ALL target disks will be ERASED (kickstart clearpart --all)."
        echo "WARNING: no --disk: kickstart erases ALL disks" >&2
    fi
else
    echo "Probe mode: interactive Anaconda, no kickstart (served ks.cfg password hash redacted to '!'). Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root, root locked)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root, root locked)."
fi
