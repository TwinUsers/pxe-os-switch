#!/usr/bin/env bash
# Set up a Debian/Ubuntu machine as an Alpine PXE autoinstall server.
# Router DHCP stays in charge of IP addresses; dnsmasq runs as proxyDHCP+TFTP,
# nginx serves the Alpine netboot files, boot script, overlay and answers.
#   ALLOW_INSTALL=0 probe: generic answers disabled and served answers
#     carry '!' instead of the password hash.
#   ALLOW_INSTALL=1 install, ERASES TARGET_DISK (switch.sh --disk,
#     default sda).
#   Install options (switch.sh, all optional, empty = default):
#     EXTRA_PACKAGES comma list -> answers apk add; TIMEZONE
#     (Europe/London); KEYMAP (gb); LOCALE (en_GB.UTF-8, LANG
#     export only - musl); DOMAIN (lan; resolv.conf search);
#     SWAP_SIZE (empty = overlay-scaled, none, or MiB; answers
#     value wins over the overlay); FILESYSTEM ext4 only
#     (xfs/btrfs refused here as well as in switch.sh).
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_SUBNET_ENV=${PXE_SUBNET:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}
TARGET_DISK_ENV=${TARGET_DISK:-}
# Install options: capture before config.env (future-proofing; it
# does not set these today).
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}
KEYMAP_ENV=${KEYMAP:-}; LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}
SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
HOSTNAME=${HOSTNAME_ENV:-alpine}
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
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
case "$ALLOW_INSTALL" in 0|1) ;; *) echo "ERROR: ALLOW_INSTALL must be 0 or 1" >&2; exit 1;; esac
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
# --ip static IPv4 from switch.sh (empty = DHCP, as before). IPv6 stays
# autoconfig either way; gateway/DNS are switch.sh's router values.
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_NETMASK" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || { echo "ERROR: static --ip needs TARGET_NETMASK, GATEWAY_IP and DNS_IP (run via switch.sh --ip)" >&2; exit 1; }
    NET_DESC="static IPv4 $TARGET_IP_STATIC/${TARGET_PREFIXLEN:-?} + IPv6 autoconfig"
else
    NET_DESC="DHCP IPv4 + IPv6 autoconfig"
fi
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
# RELEASE env (e.g. 3.18.12) overrides ALPINE_VERSION; branch derived.
# ARCH env from switch.sh: amd64 -> x86_64, i386 -> x86.
case "${ARCH:-}" in
    amd64) ALPINE_ARCH=x86_64 ;;
    i386)  ALPINE_ARCH=x86 ;;
esac
if [ -n "${RELEASE:-}" ]; then
    ALPINE_VERSION=$RELEASE
    ALPINE_BRANCH=v$(echo "$RELEASE" | cut -d. -f1,2)
fi
# ADMIN_USER + PASSWORD_HASH_SHA512 from switch.sh --user/--password.
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_SHA512:-}" ] || { echo "ERROR: PASSWORD_HASH_SHA512 required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
# Probe redaction at the hash source: unless this is a real install,
# every served answers file carries '!' (locked) instead of the real
# hash, so fetching answers in probe mode does not leak it. This also
# rewrites a MAC-specific answers file kept from an install run.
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

# Install options (env from switch.sh; empty/absent = defaults).
# Applied to the served answers by the python transform below, which
# flip-flops cleanly on a kept answers file (set -> unset restores
# gb / Europe/London / en_GB.UTF-8 / lan / no extras / scaled swap).
EXTRA_PACKAGES=${EXTRA_PACKAGES_ENV//[[:space:]]/}
if [ -n "$EXTRA_PACKAGES" ]; then
    case ",$EXTRA_PACKAGES," in *,,*) die "EXTRA_PACKAGES has an empty item: $EXTRA_PACKAGES_ENV" ;; esac
    IFS=, read -ra _pkgs <<<"$EXTRA_PACKAGES"
    for _p in "${_pkgs[@]}"; do
        case "$_p" in [!A-Za-z0-9]*|*[!A-Za-z0-9+._@-]*) die "bad package name in EXTRA_PACKAGES: $_p" ;; esac
    done
    unset _pkgs _p
fi
EXTRA_PACKAGES_SPACE=${EXTRA_PACKAGES//,/ }
TIMEZONE=${TIMEZONE_ENV:-${TIMEZONE:-Europe/London}}
case "$TIMEZONE" in *[!A-Za-z0-9/_+-]*) die "bad TIMEZONE: $TIMEZONE" ;; esac
KEYMAP=$(printf '%s' "${KEYMAP_ENV:-gb}" | tr '[:upper:]' '[:lower:]')
case "$KEYMAP" in *[!a-z0-9_-]*|'') die "bad KEYMAP: $KEYMAP_ENV" ;; esac
LOCALE=${LOCALE_ENV:-en_GB.UTF-8}
case "$LOCALE" in *[!A-Za-z0-9_@.-]*|'') die "bad LOCALE: $LOCALE" ;; esac
DOMAIN=$(printf '%s' "${DOMAIN_ENV:-lan}" | tr '[:upper:]' '[:lower:]')
case "$DOMAIN" in *[!a-z0-9.-]*|.*|*.|-*|*-|*..*|'') die "bad DOMAIN: $DOMAIN_ENV" ;; esac
SWAP_SIZE=$SWAP_SIZE_ENV
case "$SWAP_SIZE" in
    ''|none) ;;
    *[!0-9]*) die "SWAP_SIZE must be empty, none or MiB integer (got: $SWAP_SIZE)" ;;
    *) SWAP_SIZE=$((10#$SWAP_SIZE)); [ "$SWAP_SIZE" -eq 0 ] && SWAP_SIZE=none ;;
esac
FILESYSTEM=${FILESYSTEM_ENV:-ext4}
case "$FILESYSTEM" in
    ext4) ;;
    xfs|btrfs) die "FILESYSTEM=$FILESYSTEM not supported for Alpine: this kit's setup-disk layout is ext4 only (use --filesystem ext4, or another OS for $FILESYSTEM)" ;;
    *) die "FILESYSTEM must be ext4, xfs or btrfs (got: $FILESYSTEM)" ;;
esac
echo "Options: timezone=$TIMEZONE locale=$LOCALE keymap=$KEYMAP domain=$DOMAIN filesystem=$FILESYSTEM swap=${SWAP_SIZE:-scaled} extra=${EXTRA_PACKAGES:-none}"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ./setup-server.sh"
command -v apt-get >/dev/null || die "this script is for Debian/Ubuntu (apt-get not found)"
command -v systemctl >/dev/null || die "systemd not found"

for value in PXE_IP PXE_INTERFACE PXE_SUBNET PXE_NETMASK HTTP_PORT \
             ALPINE_VERSION ALPINE_BRANCH ALPINE_ARCH KERNEL_FLAVOR TFTP_ROOT HTTP_ROOT; do
    [ -n "${!value:-}" ] || die "$value is empty in config.env"
done
case "$ALPINE_ARCH" in
    x86|x86_64) ;;
    *) die "ALPINE_ARCH must be x86 (32-bit) or x86_64" ;;
esac
# Firmware -> answers BOOTLOADER/DISKLABEL (GRUB either way;
# partition scheme follows firmware: UEFI->GPT+ESP, BIOS->dos/MBR).
# auto = historical default (grub + dos).
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
if [ "$ALPINE_ARCH" = x86 ]; then
    [ "$FIRMWARE" = uefi ] && die "alpine i386 is BIOS only; FIRMWARE=uefi not supported"
    BOOTLOADER=grub; DISKLABEL=dos
elif [ "$FIRMWARE" = uefi ]; then
    BOOTLOADER=grub-efi; DISKLABEL=gpt
else
    BOOTLOADER=grub; DISKLABEL=dos
fi
echo "Firmware: $FIRMWARE -> BOOTLOADER=$BOOTLOADER DISKLABEL=$DISKLABEL"
if [ "$ALPINE_ARCH" = x86 ] && [ "$KERNEL_FLAVOR" != lts ]; then
    die "32-bit x86 netboot only ships the lts kernel; set KERNEL_FLAVOR=lts"
fi
case "$HTTP_ROOT" in /|/etc|/usr|/var) die "refusing unsafe HTTP_ROOT=$HTTP_ROOT" ;; esac
case "$TFTP_ROOT" in /|/etc|/usr|/var) die "refusing unsafe TFTP_ROOT=$TFTP_ROOT" ;; esac

ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || {
    ip -br link >&2 || true
    die "interface $PXE_INTERFACE not found; fix PXE_INTERFACE in config.env"
}
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE; give the PXE server that static/reserved address first"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates python3

ipxe_dir=
for dir in /usr/lib/ipxe /usr/share/ipxe; do
    if [ -f "$dir/undionly.kpxe" ]; then
        ipxe_dir=$dir
        break
    fi
done
log "Preparing $TFTP_ROOT and $HTTP_ROOT"
mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/answers" "$HTTP_ROOT/done"
# Packaged iPXE binaries are x86-only; on an ARM server (Raspberry Pi)
# the package has none, so fetch the official builds instead.
if [ -n "$ipxe_dir" ]; then
    install -m 0644 "$ipxe_dir/undionly.kpxe" "$TFTP_ROOT/undionly.kpxe"
else
    curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
fi
if [ "$ALPINE_ARCH" = x86_64 ]; then
    if [ -n "$ipxe_dir" ] && [ -f "$ipxe_dir/ipxe.efi" ]; then
        install -m 0644 "$ipxe_dir/ipxe.efi" "$TFTP_ROOT/ipxe.efi"
    else
        curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi
    fi
else
    # 32-bit target: BIOS PXE only. The packaged ipxe.efi is x86_64 and
    # will not run on 32-bit firmware, so do not offer it.
    rm -f "$TFTP_ROOT/ipxe.efi"
fi
chmod -R a+rX "$TFTP_ROOT"
printf 'ok\n' > "$HTTP_ROOT/health.txt"

cache_dir=/var/cache/alpine-pxe
mkdir -p "$cache_dir"
tarball="alpine-netboot-${ALPINE_VERSION}-${ALPINE_ARCH}.tar.gz"
base_url="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/${ALPINE_ARCH}"
log "Downloading Alpine ${ALPINE_VERSION} (${ALPINE_ARCH}) netboot tarball"
curl -fL --retry 3 -o "$cache_dir/$tarball" "$base_url/$tarball"
curl -fL --retry 3 -o "$cache_dir/$tarball.sha256" "$base_url/$tarball.sha256"
# Verified before extraction (set -e: mismatch aborts, served tree
# untouched; extraction goes to alpine.new and is swapped in after).
(cd "$cache_dir" && sha256sum -c "$tarball.sha256")

rm -rf "$HTTP_ROOT/alpine.new" "$HTTP_ROOT/alpine.old"
mkdir -p "$HTTP_ROOT/alpine.new"
tar -xzf "$cache_dir/$tarball" -C "$HTTP_ROOT/alpine.new"
for file in "boot/vmlinuz-$KERNEL_FLAVOR" "boot/initramfs-$KERNEL_FLAVOR" "boot/modloop-$KERNEL_FLAVOR"; do
    [ -f "$HTTP_ROOT/alpine.new/$file" ] || die "netboot tarball is missing $file"
done
if [ -d "$HTTP_ROOT/alpine" ]; then
    mv "$HTTP_ROOT/alpine" "$HTTP_ROOT/alpine.old"
fi
mv "$HTTP_ROOT/alpine.new" "$HTTP_ROOT/alpine"
rm -rf "$HTTP_ROOT/alpine.old"
chmod -R a+rX "$HTTP_ROOT/alpine"


sed_escape() {
    printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}
# Hash-bearing served files: nginx-only read (0640 root:NGINX_USER),
# docroot 0750 root:NGINX_USER (leaf only; parents stay traversable).
# Kernel/initramfs/modloop/boot.ipxe stay 0644/a+rX, TFTP stays a+rX.
# The done/ watcher runs as root (systemd unit has no User=) and
# nginx only reads done/<mac> markers (status location returns 200,
# no DAV), so docroot 0750 needs no group-write.
NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { # files with password hash: nginx-only read
    for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done
    chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"
}
# Install-complete callback URL from switch.sh --install (empty =
# probe/keep-installing; __PXE_DONE_LINE__ lines are then deleted).
PXE_DONE_URL=${PXE_DONE_URL:-}
render() {
    local src=$1 dst=$2 default_item=local
    [ "${AUTO_START_INSTALL:-0}" = 1 ] && default_item=install
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_DONE_URL__|$(sed_escape "$PXE_DONE_URL")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__ALPINE_VERSION__|$(sed_escape "$ALPINE_VERSION")|g" \
        -e "s|__ALPINE_BRANCH__|$(sed_escape "$ALPINE_BRANCH")|g" \
        -e "s|__ALPINE_ARCH__|$(sed_escape "$ALPINE_ARCH")|g" \
        -e "s|__KERNEL_FLAVOR__|$(sed_escape "$KERNEL_FLAVOR")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        -e "s|__DEFAULT_ITEM__|$default_item|g" \
        "$src" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$dst"
}

log "Rendering boot script and service configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
chmod 0644 "$HTTP_ROOT/boot.ipxe"

# Answers are served directly, so later edits take effect without rerunning
# this script. Never overwrite an answers file that is already being served.
for src in "$script_dir"/answers/*.answers; do
    dst="$HTTP_ROOT/answers/$(basename "$src")"
    if [ -e "$dst" ]; then
        echo "Keeping existing $dst"
        grep -q '^export BOOTLOADER=grub' "$dst" || \
            echo "WARNING: $dst has no 'export BOOTLOADER=grub'; add it (and DISKLABEL=dos) for GRUB"
    else
        install -m 0644 "$src" "$dst"
        echo "Installed $dst"
    fi
done
# Point the served answers at the selected release's repos.
sed -i "s|alpine/v[0-9.]*/|alpine/$ALPINE_BRANCH/|g" "$HTTP_ROOT"/answers/*.answers

# Apply admin user / password hash / disk / networking to served
# answers. Idempotent flip-flop: DHCP block <-> static (--ip) block on
# an answers file kept from a previous run, nameserver line included
# (see below). INTERFACESOPTS still names eth0; the post-install
# PXE_IFACE_FIX block swaps in the default-route NIC at install time.
for ans in "$HTTP_ROOT"/answers/*.answers; do
    ADMIN_USER=$ADMIN_USER \
    HOSTNAME=$HOSTNAME \
    BOOTLOADER=$BOOTLOADER DISKLABEL=$DISKLABEL \
    TARGET_DISK=$TARGET_DISK \
    ADMIN_PASSWORD_HASH=$ADMIN_PASSWORD_HASH \
    SSH_PUBKEY="$SSH_PUBKEY" SSH_PASSWORD_AUTH="$SSH_PASSWORD_AUTH" \
    ALLOW_INSTALL="${ALLOW_INSTALL:-0}" \
    TARGET_IP_STATIC="$TARGET_IP_STATIC" TARGET_NETMASK="$TARGET_NETMASK" \
    GATEWAY_IP="$GATEWAY_IP" DNS_IP="$DNS_IP" \
    PXE_KEYMAP="$KEYMAP" PXE_TIMEZONE="$TIMEZONE" PXE_LOCALE="$LOCALE_ENV" \
    PXE_DOMAIN="$DOMAIN_ENV" PXE_EXTRA_PACKAGES="$EXTRA_PACKAGES_SPACE" \
    PXE_SWAP_SIZE="$SWAP_SIZE" \
    python3 - "$ans" <<'PYEOF'
import os, re, sys
path = sys.argv[1]
s = open(path).read()
user = os.environ["ADMIN_USER"]
static_ip = os.environ.get("TARGET_IP_STATIC", "")
if static_ip:
    block = ('INTERFACESOPTS="auto lo\niface lo inet loopback\n\nauto eth0\n'
             'iface eth0 inet static\n'
             '\taddress ' + static_ip + '\n'
             '\tnetmask ' + os.environ["TARGET_NETMASK"] + '\n'
             '\tgateway ' + os.environ["GATEWAY_IP"] + '\n'
             '\niface eth0 inet6 auto\n"')
else:
    block = ('INTERFACESOPTS="auto lo\niface lo inet loopback\n\nauto eth0\n'
             'iface eth0 inet dhcp\n\niface eth0 inet6 auto\n"')
s, n = re.subn(r'INTERFACESOPTS=".*?"', lambda m: block, s, count=1, flags=re.S)
if not n:
    sys.exit("no INTERFACESOPTS in " + path)
s = re.sub(r'^(USEROPTS="[^"]* )[^" ]*(")', r'\g<1>' + user + r'\g<2>', s, flags=re.M)
s, n = re.subn(r'^HOSTNAMEOPTS="[^"]*"', 'HOSTNAMEOPTS="' + os.environ["HOSTNAME"] + '"', s, count=1, flags=re.M)
if not n:
    s += '\nHOSTNAMEOPTS="' + os.environ["HOSTNAME"] + '"\n' 
s = re.sub(r'\$1=="[^"]*"', '$1=="' + user + '"', s)
s, n = re.subn(r'^ALLOW_GENERIC_INSTALL=.*$',
               'ALLOW_GENERIC_INSTALL=' + os.environ.get("ALLOW_INSTALL", "0"),
               s, count=1, flags=re.M)
if not n:
    s = 'ALLOW_GENERIC_INSTALL=' + os.environ.get("ALLOW_INSTALL", "0") + '\n' + s
s = re.sub(r'^ssh_user="[^"]*"', 'ssh_user="' + user + '"', s, flags=re.M)
# SSH key / password-auth from switch.sh --ssh-key (idempotent).
for key in ("SSH_PUBKEY", "SSH_PASSWORD_AUTH"):
    val = os.environ.get(key, "")
    s, n = re.subn(r"^export " + key + r"=.*$",
                   "export " + key + "='" + val + "'", s, count=1, flags=re.M)
    if not n:
        s += "\nexport " + key + "='" + val + "'\n"
h = os.environ["ADMIN_PASSWORD_HASH"]
s = re.sub(r"^export USER_PASSWORD_HASH=.*$",
           "export USER_PASSWORD_HASH='" + h + "'", s, flags=re.M)
# Bootloader/disk label from --firmware (idempotent).
for key in ("BOOTLOADER", "DISKLABEL"):
    val = os.environ[key]
    s, n = re.subn(r"^export " + key + r"=.*$", "export " + key + "=" + val, s, flags=re.M)
    if not n:
        s += "\nexport " + key + "=" + val + "\n"
# Target disk from --disk (default sda): TARGET_DISK, DISKOPTS and
# ERASE_DISKS must all agree (the overlay script checks this).
disk = "/dev/" + os.environ["TARGET_DISK"]
s, n = re.subn(r"^TARGET_DISK=.*$", "TARGET_DISK=" + disk, s, count=1, flags=re.M)
if not n:
    s = "TARGET_DISK=" + disk + "\n" + s
s, n = re.subn(r"^(DISKOPTS=[^\n]*?)/dev/[^\"\s]+", r"\g<1>" + disk, s, count=1, flags=re.M)
if not n:
    sys.exit("no DISKOPTS disk device in " + path)
s, n = re.subn(r"^export ERASE_DISKS=.*$",
               'export ERASE_DISKS="' + disk + '"', s, count=1, flags=re.M)
if not n:
    s += '\nexport ERASE_DISKS="' + disk + '"\n'
# Install options from switch.sh (flip-flop: unset restores the
# defaults gb / Europe/London / no extras / overlay-scaled swap).
keymap = os.environ.get("PXE_KEYMAP", "gb")
s, n = re.subn(r'^KEYMAPOPTS="[^"]*"',
               'KEYMAPOPTS="' + keymap + ' ' + keymap + '"',
               s, count=1, flags=re.M)
if not n:
    s += '\nKEYMAPOPTS="' + keymap + ' ' + keymap + '"\n'
s, n = re.subn(r'^TIMEZONEOPTS="[^"]*"',
               'TIMEZONEOPTS="-z ' + os.environ.get("PXE_TIMEZONE", "Europe/London") + '"',
               s, count=1, flags=re.M)
if not n:
    s += '\nTIMEZONEOPTS="-z ' + os.environ.get("PXE_TIMEZONE", "Europe/London") + '"\n'
# Extra packages: post-install apk-adds $EXTRA_PACKAGES (space list).
s, n = re.subn(r"^export EXTRA_PACKAGES=.*$",
               'export EXTRA_PACKAGES="' + os.environ.get("PXE_EXTRA_PACKAGES", "") + '"',
               s, count=1, flags=re.M)
if not n:
    s += '\nexport EXTRA_PACKAGES="' + os.environ.get("PXE_EXTRA_PACKAGES", "") + '"\n'
# Swap: by default the overlay computes a scaled SWAP_SIZE at install
# time (RAM and disk size) and exports it before setup-alpine;
# answers only supplies the fallback (${SWAP_SIZE:-1024} keeps the
# overlay value). An explicit --swap MiB/none instead writes an
# unconditional export, which setup-alpine sources after the overlay
# export, so the answers value wins; unsetting restores the fallback
# line and with it the scaled size.
swap_opt = os.environ.get("PXE_SWAP_SIZE", "")
if swap_opt:
    swap_line = ("export SWAP_SIZE=" + ("0" if swap_opt == "none" else swap_opt) +
                 " # pxe-os-switch --swap: overrides overlay scaled size")
else:
    swap_line = "export SWAP_SIZE=${SWAP_SIZE:-1024}"
s, n = re.subn(r"^export SWAP_SIZE=.*$", lambda m: swap_line, s, count=1, flags=re.M)
if not n:
    s += "\n" + swap_line + "\n"
# Post-install interface fix: inject into a kept answers file that
# predates it (fresh kit answers already contain the block).
if "PXE_IFACE_FIX" not in s:
    iface_fix = '''# PXE_IFACE_FIX: use the NIC that carried the install (default route
# in the live env), not hardcoded eth0 - predictable names differ
# (enp0s3/ens3/...). Swap only the name in the interfaces file
# setup-interfaces wrote, keeping DHCP or the static
# address/netmask/gateway values as rendered.
pxe_iface=$(ip route show default 2>/dev/null | awk 'NR==1 {print $5}')
if [ -z "$pxe_iface" ]; then
    for pxe_path in /sys/class/net/*; do
        pxe_name=${pxe_path##*/}
        [ "$pxe_name" = lo ] && continue
        if [ "$(cat "$pxe_path/operstate" 2>/dev/null)" = up ]; then
            pxe_iface=$pxe_name
            break
        fi
    done
fi
if [ -n "$pxe_iface" ] && [ -f "$root/etc/network/interfaces" ]; then
    if [ "$pxe_iface" != eth0 ]; then
        sed -i -e "s/^auto eth0$/auto $pxe_iface/" \\
               -e "s/^allow-hotplug eth0$/allow-hotplug $pxe_iface/" \\
               -e "s/^iface eth0 /iface $pxe_iface /" \\
               "$root/etc/network/interfaces"
    fi
elif [ -n "$pxe_iface" ]; then
    # No interfaces file was written: fall back to DHCP on the
    # install NIC (a static --ip config would already be lost here).
    mkdir -p "$root/etc/network"
    printf 'auto lo\\niface lo inet loopback\\n\\nauto %s\\niface %s inet dhcp\\n\\niface %s inet6 auto\\n' \\
        "$pxe_iface" "$pxe_iface" "$pxe_iface" > "$root/etc/network/interfaces"
fi
'''
    if "\nPOSTEOF\n" in s:
        s = s.replace("\nPOSTEOF\n", "\n" + iface_fix + "POSTEOF\n", 1)
    else:
        print("WARNING: no post-install hook in " + path +
              "; cannot inject PXE_IFACE_FIX (eth0 stays hardcoded)",
              file=sys.stderr)
# resolv.conf in post-install: DHCP mode drops any hardcoded nameserver
# (DHCP provides DNS); static mode writes DNS_IP explicitly (no DHCPv4).
# Strip both lines first, then re-add in static mode: flip-flop safe.
s = re.sub(r"^printf 'nameserver [^']*' > \"\$root/etc/resolv\.conf\"\n", "", s, flags=re.M)
s = s.replace("# Static IPv4 (--ip): no DHCPv4 DNS, write it explicitly.\n", "")
if static_ip:
    dns_line = ("# Static IPv4 (--ip): no DHCPv4 DNS, write it explicitly.\n"
                "printf 'nameserver " + os.environ["DNS_IP"] +
                "\\n' > \"$root/etc/resolv.conf\"\n")
    anchor = "# resolv.conf left to the DHCP client (DNS from DHCP)\n"
    if anchor in s:
        s = s.replace(anchor, anchor + dns_line, 1)
    elif "\nPOSTEOF\n" in s:
        s = s.replace("\nPOSTEOF\n", "\n" + dns_line + "POSTEOF\n", 1)
    else:
        sys.exit("no post-install anchor for resolv.conf in " + path)
# Locale + search domain in post-install (marker block, rewritten
# every run so set -> unset flip-flops back to en_GB.UTF-8 / lan;
# injected before POSTEOF on a kept answers file that predates it,
# which is after the resolv.conf nameserver line above either way).
locale_block = '''# PXE_LOCALE_DOMAIN_BEGIN: --locale/--domain from pxe-os-switch
# (defaults en_GB.UTF-8 / lan), rewritten by setup-server.sh on
# every run. Alpine/musl has no locale-gen and only C/POSIX/C.UTF-8
# built in: LANG below (login shells) is for programs that honour
# it; install musl-locales/lang packages via --packages for more.
mkdir -p "$root/etc/profile.d"
printf '%s\\n' 'export LANG=__LOCALE__' > "$root/etc/profile.d/10-pxe-locale.sh"
# Search domain: append, so the static-mode nameserver line above
# (if any) is kept. In DHCP mode the DHCP client rewrites
# resolv.conf at boot and may replace or drop this search line.
if grep -qs '^search ' "$root/etc/resolv.conf"; then
    sed -i 's/^search .*/search __DOMAIN__/' "$root/etc/resolv.conf"
else
    printf 'search __DOMAIN__\\n' >> "$root/etc/resolv.conf"
fi
grep -qs '__HOSTNAME__.__DOMAIN__' "$root/etc/hosts" || \\
    printf '127.0.1.1 %s.%s %s\\n' '__HOSTNAME__' '__DOMAIN__' '__HOSTNAME__' >> "$root/etc/hosts"
# PXE_LOCALE_DOMAIN_END
'''.replace("__LOCALE__", os.environ.get("PXE_LOCALE") or "en_GB.UTF-8") \
   .replace("__DOMAIN__", os.environ.get("PXE_DOMAIN") or "lan") \
   .replace("__HOSTNAME__", os.environ["HOSTNAME"])
if not (os.environ.get("PXE_LOCALE") or os.environ.get("PXE_DOMAIN")):
    # Neither --locale nor --domain given: no block (old behaviour).
    s = re.sub(r"# PXE_LOCALE_DOMAIN_BEGIN.*?# PXE_LOCALE_DOMAIN_END\n", "", s, count=1, flags=re.S)
elif "# PXE_LOCALE_DOMAIN_BEGIN" in s:
    s, n = re.subn(r"# PXE_LOCALE_DOMAIN_BEGIN.*?# PXE_LOCALE_DOMAIN_END\n",
                   lambda m: locale_block, s, count=1, flags=re.S)
    if not n:
        sys.exit("broken PXE_LOCALE_DOMAIN block in " + path)
elif "\nPOSTEOF\n" in s:
    s = s.replace("\nPOSTEOF\n", "\n" + locale_block + "POSTEOF\n", 1)
else:
    print("WARNING: no post-install hook in " + path +
          "; cannot inject PXE_LOCALE_DOMAIN (locale/domain not applied)",
          file=sys.stderr)
open(path, "w").write(s)
PYEOF
done
echo "Answers: user=$ADMIN_USER, disk=/dev/$TARGET_DISK, $NET_DESC, BOOTLOADER=$BOOTLOADER DISKLABEL=$DISKLABEL, keymap=$KEYMAP tz=$TIMEZONE locale=$LOCALE domain=$DOMAIN swap=${SWAP_SIZE:-scaled} extra=${EXTRA_PACKAGES:-none}"

log "Building autoinstall overlay"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -a "$script_dir/overlay/." "$stage/"
sed -i \
    -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
    -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
    -e "s|__PXE_DONE_URL__|$(sed_escape "${PXE_DONE_URL:-}")|g" \
    "$stage/etc/alpine-autoinstall.conf"
mkdir -p "$stage/etc/runlevels/default"
ln -sf /etc/init.d/local "$stage/etc/runlevels/default/local"
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
chmod 0755 "$stage/etc/local.d/10-alpine-autoinstall.start"
tar --owner=0 --group=0 -czf "$HTTP_ROOT/autoinstall.apkovl.tar.gz" -C "$stage" .
# answers/ and done/ must stay traversable by nginx (docroot 0750
# below gates other local users); watcher (root) writes done/.
chmod 0755 "$HTTP_ROOT/answers" "$HTTP_ROOT/done"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/health.txt"
# After the a+rX above (alpine tree, TFTP): answers + apkovl are the
# hash-bearing served files.
secure_served "$HTTP_ROOT"/answers/*.answers "$HTTP_ROOT/autoinstall.apkovl.tar.gz"

backup_if_present() {
    local file=$1
    if [ -e "$file" ]; then
        cp -a "$file" "$file.bak.$(date +%Y%m%d%H%M%S)"
        ls -t "$file".bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done
    fi
}

mkdir -p /etc/dnsmasq.d
backup_if_present /etc/dnsmasq.d/alpine-pxe.conf
render "$script_dir/templates/dnsmasq-alpine-pxe.conf.in" /etc/dnsmasq.d/alpine-pxe.conf
if [ "$ALPINE_ARCH" = x86 ] || { [ "$BOOTLOADER" = grub ] && [ "$FIRMWARE" = bios ]; }; then
    # BIOS-only: drop the x86_64 UEFI chainload lines so a UEFI-mode
    # PXE boot cannot start an install that would write a BIOS grub.
    sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/alpine-pxe.conf
elif [ "$BOOTLOADER" = grub-efi ]; then
    # UEFI-only: drop BIOS chainload lines for the same reason.
    sed -i -e '/tag:bios/d' /etc/dnsmasq.d/alpine-pxe.conf
fi

if [ -d /etc/nginx/sites-available ]; then
    backup_if_present /etc/nginx/sites-available/alpine-pxe
    render "$script_dir/templates/nginx-alpine-pxe.conf.in" /etc/nginx/sites-available/alpine-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/alpine-pxe /etc/nginx/sites-enabled/alpine-pxe
else
    mkdir -p /etc/nginx/conf.d
    backup_if_present /etc/nginx/conf.d/alpine-pxe.conf
    render "$script_dir/templates/nginx-alpine-pxe.conf.in" /etc/nginx/conf.d/alpine-pxe.conf
fi

log "Validating configs"
dnsmasq --test
nginx -t

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    log "Opening PXE ports in ufw"
    ufw allow 67/udp
    ufw allow 69/udp
    ufw allow 4011/udp
    ufw allow "$HTTP_PORT/tcp"
fi

log "Installing one-shot watcher (headless reinstall protection)"
install -m 0755 "$script_dir/alpine-pxe-watcher.sh" /usr/local/bin/alpine-pxe-watcher
cat > /etc/systemd/system/alpine-pxe-watcher.service <<UNIT
[Unit]
Description=Alpine PXE installer status watcher
After=nginx.service

[Service]
ExecStart=/usr/local/bin/alpine-pxe-watcher $HTTP_ROOT
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload

log "Starting services"
if [ "${ALLOW_INSTALL:-0}" = 1 ] && ls "$HTTP_ROOT"/done/* >/dev/null 2>&1; then
    echo "WARNING: done markers exist in $HTTP_ROOT/done - those MACs will boot local disk, not reinstall. Delete the marker to reinstall."
fi
systemctl enable dnsmasq nginx alpine-pxe-watcher >/dev/null
systemctl restart dnsmasq nginx alpine-pxe-watcher
curl -fsS "http://$PXE_IP:$HTTP_PORT/health.txt" >/dev/null

# iPXE boot media: forces network boot on machines whose BIOS PXE is
# disabled/unconfigured. Generic iPXE DHCPs and dnsmasq hands it boot.ipxe.
log "Downloading iPXE floppy/CD boot media (force-PXE fallback)"
mkdir -p "$HTTP_ROOT/boot-media"
curl -fL --retry 3 -o "$HTTP_ROOT/boot-media/ipxe.dsk" https://boot.ipxe.org/ipxe.dsk || \
    echo "WARN: ipxe.dsk download failed"
curl -fL --retry 3 -o "$HTTP_ROOT/boot-media/ipxe.iso" https://boot.ipxe.org/ipxe.iso || \
    echo "WARN: ipxe.iso download failed"
chmod -R a+rX "$HTTP_ROOT/boot-media" 2>/dev/null || true
# Re-apply after that a+rX (scoped to boot-media, but keep the
# hash-bearing files and docroot secured regardless).
secure_served "$HTTP_ROOT"/answers/*.answers "$HTTP_ROOT/autoinstall.apkovl.tar.gz"

cat <<EOF

PXE server is up:
  Boot script : http://$PXE_IP:$HTTP_PORT/boot.ipxe
  Answers     : $HTTP_ROOT/answers/default.answers
  TFTP root   : $TFTP_ROOT

User/password and disk already set from switch.sh --user/--password
and --disk: TARGET_DISK / DISKOPTS / ERASE_DISKS all point at
/dev/$TARGET_DISK, which will be erased completely on install.
ALLOW_GENERIC_INSTALL=$ALLOW_INSTALL in the served answers
(1 = any PXE-booted machine installs; 0 = probe, hash redacted to
'!', generic install disabled - a MAC-specific
answers/<target-mac>.answers would still install, with the locked
'!' password, so use --install for a real install).

Then PXE-boot the target and choose "Install Alpine" in the menu.
EOF
if [ "$ALPINE_ARCH" = x86 ]; then
    echo "32-bit build: BIOS PXE only, GRUB (i386-pc) on a DOS-labelled disk."
    echo "Tuned for 512 MB RAM: rootflags=size=448M, mdev, swap scaled to RAM/disk (1 GB at 512 MB RAM)."
else
    echo "UEFI note: the packaged ipxe.efi is unsigned, so disable Secure Boot"
    echo "on the target (or use a signed iPXE/shim build)."
fi
