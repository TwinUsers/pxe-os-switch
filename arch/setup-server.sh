#!/usr/bin/env bash
# Arch Linux PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (archiso kernel/initramfs/airootfs + install script over HTTP).
# ARCH/RELEASE/ALLOW_INSTALL and admin user/hash come from the
# environment (parent switch script).
#   ARCH=amd64 only. Official Arch dropped i686 in 2017 (Arch32 is a
#     separate project and is not supported by this kit).
#   RELEASE=latest (default) or an ISO version like 2026.12.01.
#   ALLOW_INSTALL=0 probe: archiso live env boots, disk untouched
#     (served install.sh carries '!' instead of the password hash).
#   ALLOW_INSTALL=1 unattended install via archiso `script=` cmdline,
#     ERASES TARGET_DISK (switch.sh --disk) or, by default, the first
#     non-removable disk on the target.
#   TARGET_IP_STATIC (+TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP, from
#     switch.sh --ip): static IPv4 on the installed system via a
#     dhcpcd.conf interface block; empty = DHCP. IPv6 RA/DHCPv6 via
#     dhcpcd either way.
#   Install options (switch.sh, all optional, empty = default):
#     EXTRA_PACKAGES comma list appended to pacstrap; TIMEZONE
#     (config.env default); KEYMAP (gb; vconsole uk); LOCALE
#     (en_GB.UTF-8); DOMAIN (lan; hosts FQDN + dhcpcd search);
#     SWAP_SIZE (empty = scaled swapfile, none, or MiB);
#     FILESYSTEM (ext4 default, xfs or btrfs root).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-latest}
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
# vconsole keymap names: gb is uk there; others pass through raw.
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
    amd64) ;;
    i386) die "official Arch Linux dropped i686 in 2017; Arch32 is a separate project and not supported here. Use --arch amd64 (needs a 64-bit CPU)" ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
case "$RELEASE" in
    latest) ISO_URL="https://geo.mirror.pkgbuild.com/iso/latest/archlinux-x86_64.iso" ;;
    [0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9])
        ISO_URL="https://geo.mirror.pkgbuild.com/iso/$RELEASE/archlinux-$RELEASE-x86_64.iso" ;;
    *) die "RELEASE must be 'latest' or an ISO version like 2026.12.01 (got: $RELEASE)" ;;
esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
# Firmware: bios/uefi both supported, GRUB either way (ESP on UEFI,
# bios_grub partition on BIOS; GPT both, as before). auto = detect.
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
echo "Firmware: $FIRMWARE"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx, iPXE and bsdtar"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates libarchive-tools

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/arch/boot/x86_64" "$HTTP_ROOT/arch/x86_64" \
         "$HTTP_ROOT/done" "$CACHE_ROOT"
# iPXE binaries: BIOS (undionly) and x86_64 UEFI if present. On an ARM
# server (Raspberry Pi) the package has no x86 binaries; fetch official.
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

# Arch ISO is ~1.3 GB; cache it so re-runs/switches don't re-download.
ISO_FILE="$CACHE_ROOT/archlinux-$RELEASE-x86_64.iso"
if [ -f "$ISO_FILE" ]; then
    log "Using cached ISO $ISO_FILE"
else
    log "Downloading Arch ISO ($RELEASE) - about 1.3 GB"
    curl -fL --retry 3 -o "$ISO_FILE.part" "$ISO_URL"
    mv "$ISO_FILE.part" "$ISO_FILE"
fi

log "Extracting archiso netboot files"
# Preserve the arch/ layout archiso_http_srv expects:
#   arch/boot/x86_64/vmlinuz-linux, initramfs-linux.img
#   arch/x86_64/airootfs.sfs (+ .cms.sig, airootfs.sha512)
bsdtar -xf "$ISO_FILE" -C "$HTTP_ROOT" \
    arch/boot/x86_64/vmlinuz-linux \
    arch/boot/x86_64/initramfs-linux.img \
    arch/x86_64
[ -f "$HTTP_ROOT/arch/x86_64/airootfs.sfs" ] || [ -f "$HTTP_ROOT/arch/x86_64/airootfs.erofs" ] || \
    die "no airootfs.sfs/.erofs in ISO; layout changed upstream?"

# checksum=y + cms_verify=y: we serve airootfs.sha512 and the CMS
# signature extracted from the ISO, so the live env verifies itself.
# (The ISO download itself is HTTPS-only, cached via .part+mv above;
# the sha512+CMS check is what verifies the served airootfs.)
KERNEL_ARGS="archisobasedir=arch archiso_http_srv=http://$PXE_IP:$HTTP_PORT/ ip=dhcp checksum=y cms_verify=y"
if [ "$ALLOW_INSTALL" = 1 ]; then
    # archiso's .automated_script.sh fetches and runs script= on login.
    KERNEL_ARGS="$KERNEL_ARGS script=http://$PXE_IP:$HTTP_PORT/install.sh"
fi


sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Hash-bearing served files: nginx-only read (0640 root:NGINX_USER),
# docroot 0750 root:NGINX_USER (leaf only; parents stay traversable).
# Kernel/initramfs/airootfs/boot.ipxe stay 0644/a+rX, TFTP stays a+rX.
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
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, install script and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/install.sh.in" "$HTTP_ROOT/install.sh"
chmod 0644 "$HTTP_ROOT/boot.ipxe"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# After the a+rX above: install.sh is the hash-bearing file.
secure_served "$HTTP_ROOT/install.sh"

mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/arch-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/arch-pxe.conf "/etc/dnsmasq.d/arch-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/arch-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done
fi
render "$script_dir/templates/dnsmasq-arch-pxe.conf.in" /etc/dnsmasq.d/arch-pxe.conf
# Force PXE boot mode when firmware is forced.
# auto serves both, as before. Wrong-mode PXE gets no bootfile.
if [ "$FIRMWARE" = bios ]; then
    sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/arch-pxe.conf
elif [ "$FIRMWARE" = uefi ]; then
    sed -i -e '/tag:bios/d' /etc/dnsmasq.d/arch-pxe.conf
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-arch-pxe.conf.in" /etc/nginx/sites-available/arch-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/arch-pxe /etc/nginx/sites-enabled/arch-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-arch-pxe.conf.in" /etc/nginx/conf.d/arch-pxe.conf
fi

log "Installing status watcher (install-once done marker)"
install -m 0755 "$script_dir/arch-pxe-watcher.sh" /usr/local/bin/arch-pxe-watcher
cat > /etc/systemd/system/arch-pxe-watcher.service <<UNIT
[Unit]
Description=Arch PXE installer status watcher
After=nginx.service

[Service]
ExecStart=/usr/local/bin/arch-pxe-watcher $HTTP_ROOT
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
systemctl enable dnsmasq nginx arch-pxe-watcher >/dev/null
systemctl restart dnsmasq nginx arch-pxe-watcher

cat <<EOF

Arch PXE server is up: release $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -u arch-pxe-watcher -f
                tail -f /var/log/nginx/arch-pxe-access.log

PXE-boot the target. iPXE loads the archiso kernel/initramfs over HTTP;
the live env then downloads airootfs (~1.1 GB) into RAM - needs 2 GB+ RAM.
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    if [ -n "$TARGET_DISK" ]; then disk_desc="/dev/$TARGET_DISK"; else disk_desc="first non-removable disk"; fi
    echo "UNATTENDED INSTALL: $disk_desc on the target will be ERASED (pacstrap needs internet on target)."
else
    echo "Probe mode: archiso live shell, no install script. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root)."
fi
