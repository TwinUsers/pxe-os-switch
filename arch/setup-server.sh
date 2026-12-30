#!/usr/bin/env bash
# Arch Linux PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (archiso kernel/initramfs/airootfs + install script over HTTP).
# ARCH/RELEASE/ALLOW_INSTALL and admin user/hash come from the
# environment (parent switch script).
#   ARCH=amd64 only. Official Arch dropped i686 in 2017 (Arch32 is a
#     separate project and is not supported by this kit).
#   RELEASE=latest (default) or an ISO version like 2026.12.01.
#   ALLOW_INSTALL=0 probe: archiso live env boots, disk untouched.
#   ALLOW_INSTALL=1 unattended install via archiso `script=` cmdline,
#     ERASES the first disk on the target.
#   TARGET_IP_STATIC (+TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP, from
#     switch.sh --ip): static IPv4 on the installed system via a
#     dhcpcd.conf interface block; empty = DHCP. IPv6 RA/DHCPv6 via
#     dhcpcd either way.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-latest}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
# ADMIN_USER + PASSWORD_HASH_SHA512 from switch.sh --user/--password. No defaults.
[ -n "${ADMIN_USER:-}" ] || { echo "ERROR: ADMIN_USER required (use switch.sh --user NAME)" >&2; exit 1; }
[ -n "${PASSWORD_HASH_SHA512:-}" ] || { echo "ERROR: PASSWORD_HASH_SHA512 required (use switch.sh --password/PXE_PASSWORD)" >&2; exit 1; }
ADMIN_PASSWORD_HASH=$PASSWORD_HASH_SHA512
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
[ -f "$TFTP_ROOT/undionly.kpxe" ] || curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
[ -f "$TFTP_ROOT/ipxe.efi" ] || curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi || true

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
KERNEL_ARGS="archisobasedir=arch archiso_http_srv=http://$PXE_IP:$HTTP_PORT/ ip=dhcp checksum=y cms_verify=y"
if [ "$ALLOW_INSTALL" = 1 ]; then
    # archiso's .automated_script.sh fetches and runs script= on login.
    KERNEL_ARGS="$KERNEL_ARGS script=http://$PXE_IP:$HTTP_PORT/install.sh"
fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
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
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi > "$2"
}

log "Rendering boot script, install script and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/install.sh.in" "$HTTP_ROOT/install.sh"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/install.sh"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/arch-pxe.conf ] && cp -a /etc/dnsmasq.d/arch-pxe.conf "/etc/dnsmasq.d/arch-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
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
    echo "UNATTENDED INSTALL: first disk on the target will be ERASED (pacstrap needs internet on target)."
else
    echo "Probe mode: archiso live shell, no install script. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root)."
fi
