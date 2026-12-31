#!/usr/bin/env bash
# Slackware PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (huge.s kernel + installer initrd + install script over HTTP).
# ARCH/RELEASE/ALLOW_INSTALL and admin user/hash come from the
# environment (parent switch script).
#   ARCH=amd64 (slackware64) or i386 (32-bit Slackware, i586 packages,
#     huge.s kernel built for i586 - no SSE2 needed).
#   RELEASE=15.0 (default, current stable) or current (rolling tree).
#   ALLOW_INSTALL=0 probe: stock Slackware installer boots, disk
#     untouched (served install.sh carries '!' instead of the hash).
#   ALLOW_INSTALL=1 unattended install: kernel cmdline pxeinstall=1
#     wakes the pxe-os-switch hook appended to the installer initrd
#     (second cpio archive, /etc/profile.d/pxe-os-switch.sh); it
#     DHCPs, fetches install.sh, and installpkg-installs a minimal
#     set from the official mirror, MD5-verified. ERASES TARGET_DISK
#     or the first non-removable disk.
#   TARGET_IP_STATIC etc: static IPv4 via rc.inet1.conf; empty=DHCP.
#     IPv6 SLAAC/DHCPv6 either way.
#   Install options (switch.sh, all optional, empty = default):
#     EXTRA_PACKAGES Slackware package names; TIMEZONE; KEYMAP (gb;
#     loadkeys uk, installer kbd=uk); LOCALE; DOMAIN; SWAP_SIZE;
#     FILESYSTEM (ext4 default, xfs or btrfs root).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-15.0}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_SUBNET_ENV=${PXE_SUBNET:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}
TARGET_DISK_ENV=${TARGET_DISK:-}
# Install options: capture before config.env (it sets TIMEZONE).
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}
KEYMAP_ENV=${KEYMAP:-}; LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}
SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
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
# --disk target (disk name without /dev/); empty = install.sh picks
# the first non-removable disk.
if [ -n "$TARGET_DISK" ]; then
    case "$TARGET_DISK" in *[!a-z0-9]*|[0-9]*) echo "ERROR: TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" >&2; exit 1;; esac
fi
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
# ADMIN_USER + PASSWORD_HASH_SHA512 from switch.sh --user/--password. No defaults.
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_SHA512:-}" ] || { echo "ERROR: PASSWORD_HASH_SHA512 required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
# Probe redaction at the hash source: unless this is a real install,
# every rendered config carries '!' (locked) instead of the real hash,
# so fetching install.sh in probe mode does not leak it.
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

# Install options (env from switch.sh; empty/absent = defaults, so an
# all-empty run renders as before apart from the lan search domain).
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
# Slackware loadkeys / installer kbd= names: gb is uk; others raw.
case "$KEYMAP" in gb|uk) KEYMAP_VCONSOLE=uk ;; *) KEYMAP_VCONSOLE=$KEYMAP ;; esac
LOCALE=${LOCALE_ENV:-en_GB.UTF-8}
case "$LOCALE" in *[!A-Za-z0-9_@.-]*|'') die "bad LOCALE: $LOCALE" ;; esac
DOMAIN=$(printf '%s' "$DOMAIN_ENV" | tr '[:upper:]' '[:lower:]')
case "$DOMAIN" in ''|*[!a-z0-9.-]*|.*|*.|-*|*-|*..*) [ -z "$DOMAIN" ] || die "bad DOMAIN: $DOMAIN_ENV" ;; esac
SWAP_SIZE=$SWAP_SIZE_ENV
case "$SWAP_SIZE" in
    ''|none) ;;
    *[!0-9]*) die "SWAP_SIZE must be empty, none or MiB integer (got: $SWAP_SIZE)" ;;
    *) SWAP_SIZE=$((10#$SWAP_SIZE)); [ "$SWAP_SIZE" -eq 0 ] && SWAP_SIZE=none ;;
esac
FILESYSTEM=${FILESYSTEM_ENV:-ext4}
case "$FILESYSTEM" in ext4|xfs|btrfs) ;; *) die "FILESYSTEM must be ext4, xfs or btrfs (got: $FILESYSTEM)" ;; esac
echo "Options: timezone=$TIMEZONE locale=$LOCALE keymap=$KEYMAP domain=${DOMAIN:-lan(default)} filesystem=$FILESYSTEM swap=${SWAP_SIZE:-scaled} extra=${EXTRA_PACKAGES:-none}"

# --ip static IPv4 (env from switch.sh); empty = DHCP as before.
# TARGET_NETMASK is part of the contract but unused here (CIDR form).
TARGET_IP_STATIC=${TARGET_IP_STATIC:-}
TARGET_PREFIXLEN=${TARGET_PREFIXLEN:-}
TARGET_NETMASK=${TARGET_NETMASK:-}
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$TARGET_PREFIXLEN" ] && [ -n "$GATEWAY_IP" ] && [ -n "$DNS_IP" ] || \
        die "TARGET_IP_STATIC set but TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP missing (use switch.sh --ip)"
    echo "Static IPv4 for installed system: $TARGET_IP_STATIC/$TARGET_PREFIXLEN gateway $GATEWAY_IP DNS $DNS_IP"
fi

case "$ARCH" in
    amd64) SLACK_TREE_BASE=slackware64 ;;
    i386) SLACK_TREE_BASE=slackware ;;
    *) die "ARCH must be amd64 or i386 (got: $ARCH)" ;;
esac
case "$RELEASE" in
    15.0) SLACK_TREE="$SLACK_TREE_BASE-15.0" ;;
    current) SLACK_TREE="$SLACK_TREE_BASE-current" ;;
    *) die "RELEASE must be 15.0 (current stable) or current (got: $RELEASE)" ;;
esac
SLACK_MIRROR="https://mirrors.slackware.com/slackware/$SLACK_TREE"
echo "Slackware tree: $SLACK_MIRROR"
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
# Firmware: amd64 bios/uefi both supported, GRUB either way (ESP
# on UEFI, bios_grub on BIOS; GPT both). i386 is BIOS only (UEFI
# chainload is x86_64 iPXE). auto = detect.
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
if [ "$ARCH" = i386 ] && [ "$FIRMWARE" = uefi ]; then
    die "i386 is BIOS only here (UEFI chainload is x86_64 iPXE); --firmware uefi not supported"
fi
echo "Firmware: $FIRMWARE"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx, iPXE, gnupg and python3"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates gnupg python3

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/done" "$CACHE_ROOT"
# iPXE binaries: BIOS (undionly) and x86_64 UEFI if present. On an ARM
# server (Raspberry Pi) the package has no x86 binaries; fetch official.
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

# Installer kernel (huge.s, ~11 MB) + initrd (~49 MB), cached per
# tree. Verified against the tree CHECKSUMS.md5, whose own GPG
# signature is verified against the tree GPG-KEY.
KERNEL_FILE="$CACHE_ROOT/$SLACK_TREE-bzImage"
INITRD_FILE="$CACHE_ROOT/$SLACK_TREE-initrd.img"
if [ -s "$KERNEL_FILE" ] && [ -s "$INITRD_FILE" ]; then
    log "Using cached Slackware kernel/initrd for $SLACK_TREE"
else
    log "Downloading Slackware $RELEASE/$ARCH kernel + installer initrd"
    curl -fL --retry 3 -o "$CACHE_ROOT/CHECKSUMS.md5.part" "$SLACK_MIRROR/CHECKSUMS.md5"
    curl -fL --retry 3 -o "$CACHE_ROOT/CHECKSUMS.md5.asc.part" "$SLACK_MIRROR/CHECKSUMS.md5.asc"
    curl -fL --retry 3 -o "$CACHE_ROOT/GPG-KEY.part" "$SLACK_MIRROR/GPG-KEY"
    GNUPGHOME=$(mktemp -d); export GNUPGHOME; chmod 700 "$GNUPGHOME"
    gpg --batch --quiet --import "$CACHE_ROOT/GPG-KEY.part"
    gpg --batch --quiet --verify "$CACHE_ROOT/CHECKSUMS.md5.asc.part" "$CACHE_ROOT/CHECKSUMS.md5.part" \
        || die "GPG verification of CHECKSUMS.md5 failed for $SLACK_TREE"
    rm -rf "$GNUPGHOME"; unset GNUPGHOME
    mv "$CACHE_ROOT/CHECKSUMS.md5.part" "$CACHE_ROOT/$SLACK_TREE-CHECKSUMS.md5"
    rm -f "$CACHE_ROOT/CHECKSUMS.md5.asc.part" "$CACHE_ROOT/GPG-KEY.part"
    curl -fL --retry 3 -o "$KERNEL_FILE.part" "$SLACK_MIRROR/kernels/huge.s/bzImage"
    curl -fL --retry 3 -o "$INITRD_FILE.part" "$SLACK_MIRROR/isolinux/initrd.img"
    for pair in "./kernels/huge.s/bzImage:$KERNEL_FILE.part" "./isolinux/initrd.img:$INITRD_FILE.part"; do
        rel=${pair%%:*}; file=${pair#*:}
        want=$(awk -v p="$rel" '$2==p {print $1; exit}' "$CACHE_ROOT/$SLACK_TREE-CHECKSUMS.md5")
        [ -n "$want" ] || die "no MD5 in CHECKSUMS.md5 for $rel"
        got=$(md5sum "$file" | cut -d' ' -f1)
        [ "$got" = "$want" ] || die "MD5 mismatch for $rel (got $got, want $want)"
    done
    mv "$KERNEL_FILE.part" "$KERNEL_FILE"
    mv "$INITRD_FILE.part" "$INITRD_FILE"
fi
cp "$KERNEL_FILE" "$HTTP_ROOT/bzImage"
# Append the pxe-os-switch hook to the initrd as a second xz cpio
# archive (/etc/profile.d/pxe-os-switch.sh). The kernel unpacks
# concatenated initramfs archives in order; the hook is inert unless
# the cmdline carries pxeinstall=1, so probe boots the stock
# installer. Original initrd bytes are untouched (MD5 above).
python3 - "$INITRD_FILE" "$script_dir/templates/pxe-hook.sh.in" "$HTTP_ROOT/initrd.img" <<'PYEOF'
import lzma, sys
orig, hook_path, out = sys.argv[1], sys.argv[2], sys.argv[3]
hook = open(hook_path, 'rb').read()
def entry(name, data, mode):
    nb = name.encode() + b'\0'
    fields = [1, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(nb), 0]
    hdr = b'070701' + b''.join(b'%08x' % f for f in fields)
    blob = hdr + nb
    blob += b'\0' * ((4 - len(blob) % 4) % 4)
    blob += data
    blob += b'\0' * ((4 - len(data) % 4) % 4)
    return blob
cpio = entry('etc/profile.d/pxe-os-switch.sh', hook, 0o100755)
cpio += entry('TRAILER!!!', b'', 0)
with open(orig, 'rb') as f, open(out, 'wb') as o:
    o.write(f.read())
    o.write(lzma.compress(cpio, format=lzma.FORMAT_XZ))
PYEOF

KERNEL_ARGS="load_ramdisk=1 prompt_ramdisk=0 rw printk.time=0 nomodeset SLACK_KERNEL=huge.s kbd=$KEYMAP_VCONSOLE"
if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="$KERNEL_ARGS pxeinstall=1 pxeserver=$PXE_IP:$HTTP_PORT"
fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Hash-bearing served files: nginx-only read (0640 root:NGINX_USER),
# docroot 0750 root:NGINX_USER (leaf only; parents stay traversable).
# Kernel/initrd/boot.ipxe stay 0644/a+rX, TFTP stays a+rX.
# The done/ watcher runs as root (systemd unit has no User=) and
# nginx only reads done/<mac> markers (status location returns 204,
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
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_DONE_URL__|$(sed_escape "$PXE_DONE_URL")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__ARCH__|$(sed_escape "$ARCH")|g" \
        -e "s|__RELEASE__|$(sed_escape "$RELEASE")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__FIRMWARE__|$(sed_escape "$FIRMWARE")|g" \
        -e "s|__KERNEL_ARGS__|$(sed_escape "$KERNEL_ARGS")|g" \
        -e "s|__TFTP_ROOT__|$(sed_escape "$TFTP_ROOT")|g" \
        -e "s|__HTTP_ROOT__|$(sed_escape "$HTTP_ROOT")|g" \
        -e "s|__SSH_PUBKEY__|$(sed_escape "$SSH_PUBKEY")|g" \
        -e "s|__SSH_PASSWORD_AUTH__|$(sed_escape "$SSH_PASSWORD_AUTH")|g" \
        -e "s|__SSH_ALLOW_PW__|$(sed_escape "$SSH_ALLOW_PW")|g" \
        -e "s|__TARGET_IP_STATIC__|$(sed_escape "$TARGET_IP_STATIC")|g" \
        -e "s|__TARGET_PREFIXLEN__|$(sed_escape "$TARGET_PREFIXLEN")|g" \
        -e "s|__TARGET_NETMASK__|$(sed_escape "$TARGET_NETMASK")|g" \
        -e "s|__GATEWAY_IP__|$(sed_escape "$GATEWAY_IP")|g" \
        -e "s|__DNS_IP__|$(sed_escape "$DNS_IP")|g" \
        -e "s|__EXTRA_PACKAGES__|$(sed_escape "$EXTRA_PACKAGES_SPACE")|g" \
        -e "s|__KEYMAP__|$(sed_escape "$KEYMAP_VCONSOLE")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__SWAP_SIZE__|$(sed_escape "$SWAP_SIZE")|g" \
        -e "s|__FILESYSTEM__|$(sed_escape "$FILESYSTEM")|g" \
        -e "s|__SLACK_MIRROR__|$(sed_escape "$SLACK_MIRROR")|g" \
        -e "s|__SLACK_TREE__|$(sed_escape "$SLACK_TREE")|g" \
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, install script and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/install.sh.in" "$HTTP_ROOT/install.sh"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/bzImage" "$HTTP_ROOT/initrd.img"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# After the a+rX above: install.sh is the hash-bearing file.
secure_served "$HTTP_ROOT/install.sh"

mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/slackware-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/slackware-pxe.conf "/etc/dnsmasq.d/slackware-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/slackware-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done
fi
render "$script_dir/templates/dnsmasq-slackware-pxe.conf.in" /etc/dnsmasq.d/slackware-pxe.conf
# Force PXE boot mode when firmware is forced.
# auto serves both, as before. Wrong-mode PXE gets no bootfile.
if [ "$FIRMWARE" = bios ]; then
    sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/slackware-pxe.conf
elif [ "$FIRMWARE" = uefi ]; then
    sed -i -e '/tag:bios/d' /etc/dnsmasq.d/slackware-pxe.conf
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-slackware-pxe.conf.in" /etc/nginx/sites-available/slackware-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/slackware-pxe /etc/nginx/sites-enabled/slackware-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-slackware-pxe.conf.in" /etc/nginx/conf.d/slackware-pxe.conf
fi

log "Installing status watcher (install-once done marker)"
install -m 0755 "$script_dir/slackware-pxe-watcher.sh" /usr/local/bin/slackware-pxe-watcher
cat > /etc/systemd/system/slackware-pxe-watcher.service <<UNIT
[Unit]
Description=Slackware PXE installer status watcher
After=nginx.service

[Service]
ExecStart=/usr/local/bin/slackware-pxe-watcher $HTTP_ROOT
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
if [ "${ALLOW_INSTALL:-0}" = 1 ] && ls "$HTTP_ROOT"/done/* >/dev/null 2>&1; then
    echo "WARNING: done markers exist in $HTTP_ROOT/done - those MACs will boot local disk, not reinstall. Delete the marker to reinstall."
fi
systemctl enable dnsmasq nginx slackware-pxe-watcher >/dev/null
systemctl restart dnsmasq nginx slackware-pxe-watcher

cat <<EOF

Slackware PXE server is up: release $RELEASE $ARCH, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -u slackware-pxe-watcher -f
                tail -f /var/log/nginx/slackware-pxe-access.log

PXE-boot the target. iPXE loads the huge.s kernel + installer initrd
over HTTP (~60 MB into RAM).
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    if [ -n "$TARGET_DISK" ]; then disk_desc="/dev/$TARGET_DISK"; else disk_desc="first non-removable disk"; fi
    echo "UNATTENDED INSTALL: $disk_desc on the target will be ERASED (packages download from mirrors.slackware.com; target needs internet)."
else
    echo "Probe mode: stock Slackware installer, disk untouched. Do not run setup unless you mean it."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root)."
fi
