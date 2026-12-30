#!/usr/bin/env bash
# NixOS PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (netboot kernel/initrd + install script + configuration.nix over HTTP).
# ARCH/RELEASE/ALLOW_INSTALL and admin user/hash come from the
# environment (parent switch script).
#   ARCH=amd64 only. NixOS dropped i686; no i386 netboot image.
#   RELEASE=26.11 (default, current stable) or another channel like
#     26.05 / 25.11 / unstable. Netboot images come from the
#     nix-community/nixos-images project (per-channel GitHub releases:
#     bzImage + initrd + netboot.ipxe), the same images netboot.xyz
#     uses; NixOS itself does not publish a netboot tarball.
#   ALLOW_INSTALL=0 probe: live env boots, install.sh refuses to run
#     and the served password hash is redacted to '!'.
#   ALLOW_INSTALL=1: boot.ipxe adds pxe_install=1; after autologin run
#     curl http://<server>:8080/install.sh | sudo bash
#     (no script= auto-run hook in the NixOS live env). ERASES disk.
#   TARGET_IP_STATIC (+TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP, from
#     switch.sh --ip): static IPv4 in configuration.nix via
#     systemd-networkd (match Name = "e*"); empty = DHCP via dhcpcd.
#     IPv6 RA + DHCPv6 kept either way.
#   Install options (switch.sh, all optional, empty = default):
#     EXTRA_PACKAGES comma list of nixpkgs attr names ->
#     environment.systemPackages; TIMEZONE (config.env default);
#     KEYMAP (gb; console.keyMap uk); LOCALE (en_GB.UTF-8);
#     DOMAIN (lan; networking.domain); SWAP_SIZE (empty = scaled,
#     none, or MiB); FILESYSTEM (ext4 default, xfs or btrfs root).
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-26.11}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
PXE_NETMASK_ENV=${PXE_NETMASK:-}; PXE_PREFIXLEN_ENV=${PXE_PREFIXLEN:-}; PXE_SUBNET_ENV=${PXE_SUBNET:-}
TARGET_DISK_ENV=${TARGET_DISK:-}; ALLOW_INSTALL_ENV=$ALLOW_INSTALL
# Install options: capture before config.env (it sets TIMEZONE).
EXTRA_PACKAGES_ENV=${EXTRA_PACKAGES:-}; TIMEZONE_ENV=${TIMEZONE:-}
KEYMAP_ENV=${KEYMAP:-}; LOCALE_ENV=${LOCALE:-}; DOMAIN_ENV=${DOMAIN:-}
SWAP_SIZE_ENV=${SWAP_SIZE:-}; FILESYSTEM_ENV=${FILESYSTEM:-}
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
# Detected LAN prefix from switch.sh overrides config.env's /24.
PXE_NETMASK=${PXE_NETMASK_ENV:-$PXE_NETMASK}
PXE_PREFIXLEN=${PXE_PREFIXLEN_ENV:-${PXE_PREFIXLEN:-}}
PXE_SUBNET=${PXE_SUBNET_ENV:-${PXE_SUBNET:-}}
ALLOW_INSTALL=$ALLOW_INSTALL_ENV
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_SHA512:-}" ] || { echo "ERROR: PASSWORD_HASH_SHA512 required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
# Probe redaction: the real hash is served only in install mode; in
# probe mode install.sh/configuration.nix carry '!' (locked password),
# and install.sh refuses to run anyway.
[ "$ALLOW_INSTALL" = 1 ] || ADMIN_PASSWORD_HASH='!'
# --disk (TARGET_DISK): sda/nvme0n1/vda; empty = install.sh picks the
# first non-removable disk on the target.
TARGET_DISK=${TARGET_DISK_ENV:-${TARGET_DISK:-}}
if [ -n "$TARGET_DISK" ]; then
    echo "$TARGET_DISK" | grep -qE '^[a-z][a-z0-9]*$' || { echo "ERROR: TARGET_DISK must be a disk name like sda, nvme0n1 or vda (got: $TARGET_DISK)" >&2; exit 1; }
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
# Served-file permissions: hash-bearing files 0640 root:nginx-user and
# the HTTP docroot 0750 (after chmod -R a+rX for kernels/ISO/TFTP,
# which dnsmasq's dropped-privilege TFTP needs world-readable).
NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done; chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"; }
# Keep only the newest 3 timestamped backups of a config file.
prune_baks() { ls -t "$1".bak.* 2>/dev/null | tail -n +4 | while IFS= read -r old; do rm -f "$old"; done || true; }

# Install options (env from switch.sh; empty/absent = defaults, so an
# all-empty run renders as before apart from networking.domain = lan).
# EXTRA_PACKAGES items are nixpkgs attribute names (htop,
# python3Packages.requests), validated so they can go straight into
# the systemPackages list in configuration.nix.
EXTRA_PACKAGES=${EXTRA_PACKAGES_ENV//[[:space:]]/}
if [ -n "$EXTRA_PACKAGES" ]; then
    case ",$EXTRA_PACKAGES," in *,,*) die "EXTRA_PACKAGES has an empty item: $EXTRA_PACKAGES_ENV" ;; esac
    IFS=, read -ra _pkgs <<<"$EXTRA_PACKAGES"
    for _p in "${_pkgs[@]}"; do
        case "$_p" in [!A-Za-z_]*|*[!A-Za-z0-9._+-]*) die "bad nixpkgs attr name in EXTRA_PACKAGES: $_p" ;; esac
    done
    unset _pkgs _p
fi
EXTRA_PACKAGES_SPACE=${EXTRA_PACKAGES//,/ }
TIMEZONE=${TIMEZONE_ENV:-${TIMEZONE:-Europe/London}}
case "$TIMEZONE" in *[!A-Za-z0-9/_+-]*) die "bad TIMEZONE: $TIMEZONE" ;; esac
KEYMAP=$(printf '%s' "${KEYMAP_ENV:-gb}" | tr '[:upper:]' '[:lower:]')
case "$KEYMAP" in *[!a-z0-9_-]*|'') die "bad KEYMAP: $KEYMAP_ENV" ;; esac
# console.keyMap (kbd) names: gb is uk there; others pass through raw.
case "$KEYMAP" in gb|uk) KEYMAP_CONSOLE=uk ;; *) KEYMAP_CONSOLE=$KEYMAP ;; esac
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
echo "Options: timezone=$TIMEZONE locale=$LOCALE keymap=$KEYMAP domain=$DOMAIN filesystem=$FILESYSTEM swap=${SWAP_SIZE:-scaled} extra=${EXTRA_PACKAGES:-none}"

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
    i386) die "NixOS dropped i686; no i386 netboot image. Use --arch amd64 (needs a 64-bit CPU)" ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
case "$RELEASE" in
    [0-9][0-9].[0-9][0-9]) STATE_VERSION=$RELEASE ;;
    unstable) STATE_VERSION=26.11 ;;
    *) die "RELEASE must be a channel like 26.11 or 'unstable' (got: $RELEASE)" ;;
esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
echo "Firmware: $FIRMWARE"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
derive_lan
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates python3

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/done" "$CACHE_ROOT"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

# Netboot kernel/initrd for the channel, cached per release. The
# init=/nix/store/... path is in the project's netboot.ipxe; parse it
# rather than guessing the store hash.
BASE="https://github.com/nix-community/nixos-images/releases/download/nixos-$RELEASE"
# Checksum: the release publishes no checksum file, but GitHub records
# a per-asset sha256 digest (API "digest" field). Fresh downloads are
# verified against it before caching, and the digest is kept as a
# sidecar so cached files stay verifiable after the rolling channel
# release moves on. A cache predating this has no sidecar: it is used
# with a warning (delete it to re-download and verify).
verify_cached() { # $1=file $2=sidecar
    if [ ! -f "$2" ]; then
        echo "NOTE: $1 cached without a recorded digest; delete it to re-download and verify"
        return 0
    fi
    [ "$(sha256sum "$1" | awk '{print $1}')" = "$(cat "$2")" ] || \
        die "SHA256 mismatch for cached $1; delete it and re-run to re-download"
    echo "SHA256 ok (cached): $(basename "$1")"
}
need_download=0
for f in bzImage-x86_64-linux initrd-x86_64-linux netboot-x86_64-linux.ipxe; do
    [ -f "$CACHE_ROOT/$RELEASE-$f" ] || need_download=1
done
digests=
if [ "$need_download" = 1 ]; then
    digests=$(mktemp)
    curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' \
        -H 'User-Agent: pxe-os-switch' \
        "https://api.github.com/repos/nix-community/nixos-images/releases/tags/nixos-$RELEASE" \
        | python3 -c 'import json,sys; [print(a["name"], a.get("digest","")) for a in json.load(sys.stdin).get("assets",[])]' \
        > "$digests" \
        || die "could not fetch nixos-images release digests from the GitHub API (rate limit?); retry"
fi
for f in bzImage-x86_64-linux initrd-x86_64-linux netboot-x86_64-linux.ipxe; do
    if [ -f "$CACHE_ROOT/$RELEASE-$f" ]; then
        log "Using cached $RELEASE-$f"
        verify_cached "$CACHE_ROOT/$RELEASE-$f" "$CACHE_ROOT/$RELEASE-$f.sha256"
    else
        log "Downloading $f (nixos-$RELEASE)"
        curl -fL --retry 3 -o "$CACHE_ROOT/$RELEASE-$f.part" "$BASE/$f"
        expected=$(awk -v f="$f" '$1 == f {sub(/^sha256:/, "", $2); print $2}' "$digests")
        if [ -z "$expected" ]; then
            rm -f "$CACHE_ROOT/$RELEASE-$f.part"
            die "no sha256 digest published for $f in the nixos-$RELEASE release"
        fi
        if [ "$(sha256sum "$CACHE_ROOT/$RELEASE-$f.part" | awk '{print $1}')" != "$expected" ]; then
            rm -f "$CACHE_ROOT/$RELEASE-$f.part"
            die "SHA256 mismatch for downloaded $f"
        fi
        echo "SHA256 ok: $f"
        echo "$expected" > "$CACHE_ROOT/$RELEASE-$f.sha256"
        mv "$CACHE_ROOT/$RELEASE-$f.part" "$CACHE_ROOT/$RELEASE-$f"
    fi
done
[ -z "$digests" ] || rm -f "$digests"
cp "$CACHE_ROOT/$RELEASE-bzImage-x86_64-linux" "$HTTP_ROOT/bzImage"
cp "$CACHE_ROOT/$RELEASE-initrd-x86_64-linux" "$HTTP_ROOT/initrd"
INIT_PATH=$(grep -oE 'init=/nix/store/[^ ]+/init' "$CACHE_ROOT/$RELEASE-netboot-x86_64-linux.ipxe" | head -n 1)
[ -n "$INIT_PATH" ] || die "no init=/nix/store/.../init in netboot.ipxe; upstream format changed?"
KERNEL_ARGS="$INIT_PATH initrd=initrd nohibernate root=fstab loglevel=4 lsm=landlock,yama,bpf"
[ "$ALLOW_INSTALL" = 1 ] && KERNEL_ARGS="$KERNEL_ARGS pxe_install=1"


sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Templates may tag lines __STATIC_ONLY__ / __DHCP_ONLY__ (networking
# block in configuration.nix.in) and __EXTRAS_ONLY__ (systemPackages,
# kept only when EXTRA_PACKAGES is non-empty); render keeps/drops them.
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
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__ARCH__|$(sed_escape "$ARCH")|g" \
        -e "s|__RELEASE__|$(sed_escape "$RELEASE")|g" \
        -e "s|__STATE_VERSION__|$(sed_escape "$STATE_VERSION")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__TARGET_DISK__|$(sed_escape "$TARGET_DISK")|g" \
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
        -e "s|__KEYMAP__|$(sed_escape "$KEYMAP_CONSOLE")|g" \
        -e "s|__LOCALE__|$(sed_escape "$LOCALE")|g" \
        -e "s|__DOMAIN__|$(sed_escape "$DOMAIN")|g" \
        -e "s|__SWAP_SIZE__|$(sed_escape "$SWAP_SIZE")|g" \
        -e "s|__FILESYSTEM__|$(sed_escape "$FILESYSTEM")|g" \
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | if [ -n "$TARGET_IP_STATIC" ]; then sed -e '/__DHCP_ONLY__/d' -e 's|__STATIC_ONLY__||g'; \
               else sed -e '/__STATIC_ONLY__/d' -e 's|__DHCP_ONLY__||g'; fi \
             | if [ -n "$EXTRA_PACKAGES" ]; then sed 's|__EXTRAS_ONLY__||g'; \
               else sed '/__EXTRAS_ONLY__/d'; fi \
             | if [ -n "$DOMAIN" ]; then sed 's|__DOMAIN_ONLY__||g'; \
               else sed '/__DOMAIN_ONLY__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, install script, configuration.nix and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/install.sh.in" "$HTTP_ROOT/install.sh"
# __GRUB_CONFIG__ stays: install.sh fills it per firmware/disk.
render "$script_dir/templates/configuration.nix.in" "$HTTP_ROOT/configuration.nix"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/bzImage" "$HTTP_ROOT/initrd"
# done/ markers: written by the watcher service (root), read by nginx
# via group traverse of the 0750 docroot; no DAV/group-write needed.
chmod 0755 "$HTTP_ROOT/done"
secure_served "$HTTP_ROOT/install.sh" "$HTTP_ROOT/configuration.nix"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/nixos-pxe.conf ] && cp -a /etc/dnsmasq.d/nixos-pxe.conf "/etc/dnsmasq.d/nixos-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
prune_baks /etc/dnsmasq.d/nixos-pxe.conf
render "$script_dir/templates/dnsmasq-nixos-pxe.conf.in" /etc/dnsmasq.d/nixos-pxe.conf
if [ "$FIRMWARE" = bios ]; then
    sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/nixos-pxe.conf
elif [ "$FIRMWARE" = uefi ]; then
    sed -i -e '/tag:bios/d' /etc/dnsmasq.d/nixos-pxe.conf
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-nixos-pxe.conf.in" /etc/nginx/sites-available/nixos-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/nixos-pxe /etc/nginx/sites-enabled/nixos-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-nixos-pxe.conf.in" /etc/nginx/conf.d/nixos-pxe.conf
fi

log "Installing status watcher (install-once done marker)"
install -m 0755 "$script_dir/nixos-pxe-watcher.sh" /usr/local/bin/nixos-pxe-watcher
cat > /etc/systemd/system/nixos-pxe-watcher.service <<UNIT
[Unit]
Description=NixOS PXE installer status watcher
After=nginx.service

[Service]
ExecStart=/usr/local/bin/nixos-pxe-watcher $HTTP_ROOT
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
systemctl enable dnsmasq nginx nixos-pxe-watcher >/dev/null
systemctl restart dnsmasq nginx nixos-pxe-watcher

cat <<EOF

NixOS PXE server is up: release $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -u nixos-pxe-watcher -f
                tail -f /var/log/nginx/nixos-pxe-access.log

PXE-boot the target. iPXE loads the NixOS netboot kernel/initrd over
HTTP into RAM (2 GB+ RAM recommended). Autologin as user 'nixos'.
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "UNATTENDED INSTALL armed: on the target run:"
    echo "  curl http://$PXE_IP:$HTTP_PORT/install.sh | sudo bash"
    echo "Disk ${TARGET_DISK:-first non-removable} will be ERASED; nixos-install needs internet (cache.nixos.org)."
else
    echo "Probe mode: live shell only; install.sh refuses to run. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root)."
fi
