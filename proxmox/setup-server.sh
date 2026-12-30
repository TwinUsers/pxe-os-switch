#!/usr/bin/env bash
# Proxmox VE PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (installer kernel/initrd/ISO + answer.toml over HTTP). ARCH, RELEASE
# and ALLOW_INSTALL come from the environment (parent switch script).
#   ARCH=amd64 only (Proxmox VE has no 32-bit x86 build)
#   RELEASE=<version> e.g. 9.3-1 or 9.3 (default: current, see switch.sh)
#   ALLOW_INSTALL=0 probe (interactive installer, disk untouched)
#   ALLOW_INSTALL=1 automated install via answer.toml, ERASES a disk
#   TARGET_IP_STATIC (+TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP, from
#     switch.sh --ip): answer.toml [network] source = "from-answer"
#     with cidr/gateway/dns + NIC filter; empty = "from-dhcp".
#
# How it works: proxmox-auto-install-assistant prepare-iso --pxe splits
# the stock ISO into vmlinuz + initrd.img + a prepared ISO that fetches
# answer.toml over HTTP. iPXE loads the ISO as a second initrd named
# proxmox.iso; kernel arg proxmox-start-auto-installer (install mode
# only) triggers the unattended install.
#
# The assistant is an amd64-only Debian package from the Proxmox repo.
# On an ARM server (Raspberry Pi) it cannot run: prepare the files on an
# amd64 Debian machine and copy vmlinuz, initrd.img and the prepared ISO
# (renamed proxmox.iso) into $CACHE_DIR/prepared-<release>-<server-ip>/
# on the Pi, then re-run. See README.md.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-9.3}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
if [ -n "$HOSTNAME_ENV" ]; then HOSTNAME=$HOSTNAME_ENV; FQDN="$HOSTNAME.lan"; fi
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
GATEWAY_IP=${GATEWAY_IP:-}
DNS_IP=${DNS_IP:-$GATEWAY_IP}
[ -n "$PXE_IP" ] && [ -n "$PXE_INTERFACE" ] || { echo "ERROR: PXE_IP/PXE_INTERFACE not set - run via switch.sh (auto-detects) or set both in env" >&2; exit 1; }
[ -n "$ADMIN_USER_ENV" ] && ADMIN_USER=$ADMIN_USER_ENV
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
    i386) die "Proxmox VE is amd64 only; no 32-bit x86 build. Use ARCH=amd64 (needs a 64-bit CPU with VT-x/AMD-V for VMs)." ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
# Accept 9.3 or 9.3-1; ISO filename needs the -N suffix.
case "$RELEASE" in
    [0-9]*.[0-9]*-[0-9]*) ;;
    [0-9]*.[0-9]*) RELEASE="$RELEASE-1" ;;
    *) die "RELEASE must look like 9.3 or 9.3-1 (got: $RELEASE)" ;;
esac
case "$ALLOW_INSTALL" in 0|1) ;; *) die "ALLOW_INSTALL must be 0 or 1" ;; esac
FIRMWARE=${FIRMWARE:-auto}
case "$FIRMWARE" in auto|bios|uefi) ;; *) die "FIRMWARE must be auto, bios or uefi" ;; esac
ISO_URL=${ISO_URL//__RELEASE__/$RELEASE}
# Proxmox repo codename follows the PVE major version's Debian base.
case "$RELEASE" in
    9.*) PVE_CODENAME=trixie ;;
    8.*) PVE_CODENAME=bookworm ;;
    *) die "unsupported RELEASE $RELEASE (automated install needs PVE 8.2+; --pxe needs 9.2+)" ;;
esac
echo "Firmware: $FIRMWARE (installer follows boot mode; forcing restricts PXE chainload)"

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates xorriso

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT" "$CACHE_DIR"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -f "$TFTP_ROOT/undionly.kpxe" ] || curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
[ -f "$TFTP_ROOT/ipxe.efi" ] || curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi || true

# Prepared PXE files are bound to the answer URL, hence to the server IP.
prepared="$CACHE_DIR/prepared-$RELEASE-$PXE_IP"
if [ -s "$prepared/vmlinuz" ] && [ -s "$prepared/initrd.img" ] && [ -s "$prepared/proxmox.iso" ]; then
    log "Using cached prepared PXE files in $prepared"
else
    server_arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    if [ "$server_arch" != amd64 ] && [ "$server_arch" != x86_64 ]; then
        die "proxmox-auto-install-assistant is amd64-only and this server is $server_arch.
Prepare on an amd64 Debian machine:
  apt install proxmox-auto-install-assistant xorriso   # from the Proxmox repo
  proxmox-auto-install-assistant prepare-iso proxmox-ve_$RELEASE.iso \\
      --fetch-from http --url http://$PXE_IP:$HTTP_PORT/answer.toml \\
      --pxe --pxe-loader ipxe --output prepared/
Then copy prepared/vmlinuz, prepared/initrd.img and the prepared ISO
(renamed to proxmox.iso) into $prepared/ on this server and re-run."
    fi
    if ! command -v proxmox-auto-install-assistant >/dev/null; then
        log "Adding Proxmox $PVE_CODENAME repo for proxmox-auto-install-assistant"
        curl -fsSL "https://enterprise.proxmox.com/debian/proxmox-release-$PVE_CODENAME.gpg" \
            -o "/etc/apt/trusted.gpg.d/proxmox-release-$PVE_CODENAME.gpg"
        echo "deb [arch=amd64] http://download.proxmox.com/debian/pve $PVE_CODENAME pve-no-subscription" \
            > /etc/apt/sources.list.d/pve-no-subscription.list
        apt-get update
        apt-get install -y proxmox-auto-install-assistant
    fi
    iso="$CACHE_DIR/proxmox-ve_$RELEASE.iso"
    if [ ! -s "$iso" ]; then
        log "Downloading Proxmox VE $RELEASE ISO (~1.8 GB, cached)"
        curl -fL --retry 3 -o "$iso.part" "$ISO_URL"
        mv "$iso.part" "$iso"
    fi
    log "Preparing PXE files (answer fetched from http://$PXE_IP:$HTTP_PORT/answer.toml)"
    rm -rf "$prepared.tmp"; mkdir -p "$prepared.tmp"
    proxmox-auto-install-assistant prepare-iso "$iso" \
        --fetch-from http --url "http://$PXE_IP:$HTTP_PORT/answer.toml" \
        --pxe --pxe-loader ipxe --output "$prepared.tmp"
    # Output dir holds vmlinuz, initrd.img, boot.ipxe and the prepared
    # ISO (name varies); normalise the ISO to proxmox.iso.
    prepared_iso=$(ls "$prepared.tmp"/*.iso 2>/dev/null | head -n 1)
    [ -n "$prepared_iso" ] || die "prepare-iso produced no ISO in $prepared.tmp"
    mv "$prepared_iso" "$prepared.tmp/proxmox.iso"
    rm -rf "$prepared"; mv "$prepared.tmp" "$prepared"
fi
install -m 0644 "$prepared/vmlinuz" "$HTTP_ROOT/vmlinuz"
install -m 0644 "$prepared/initrd.img" "$HTTP_ROOT/initrd.img"
install -m 0644 "$prepared/proxmox.iso" "$HTTP_ROOT/proxmox.iso"

if [ "$ALLOW_INSTALL" = 1 ]; then
    AUTO_ARG="proxmox-start-auto-installer"
else
    # Probe: same installer, no auto-install trigger, disk untouched.
    AUTO_ARG=""
fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Templates may tag lines __STATIC_ONLY__ / __DHCP_ONLY__ ([network]
# block in answer.toml.in); render keeps one set, drops the other.
render() {
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
        -e "s|__PXE_INTERFACE__|$(sed_escape "$PXE_INTERFACE")|g" \
        -e "s|__PXE_SUBNET__|$(sed_escape "$PXE_SUBNET")|g" \
        -e "s|__PXE_NETMASK__|$(sed_escape "$PXE_NETMASK")|g" \
        -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
        -e "s|__HOSTNAME__|$(sed_escape "$HOSTNAME")|g" \
        -e "s|__FQDN__|$(sed_escape "$FQDN")|g" \
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__RELEASE__|$(sed_escape "$RELEASE")|g" \
        -e "s|__ALLOW_INSTALL__|$(sed_escape "$ALLOW_INSTALL")|g" \
        -e "s|__AUTO_ARG__|$(sed_escape "$AUTO_ARG")|g" \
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
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | if [ -n "$TARGET_IP_STATIC" ]; then sed -e '/__DHCP_ONLY__/d' -e 's|__STATIC_ONLY__||g'; \
               else sed -e '/__STATIC_ONLY__/d' -e 's|__DHCP_ONLY__||g'; fi > "$2"
}

log "Rendering boot script, answer file and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/answer.toml.in" "$HTTP_ROOT/answer.toml"
render "$script_dir/templates/first-boot.sh.in" "$HTTP_ROOT/first-boot.sh"
if command -v proxmox-auto-install-assistant >/dev/null; then
    proxmox-auto-install-assistant validate-answer "$HTTP_ROOT/answer.toml" || \
        die "answer.toml failed validation (see above)"
fi
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/proxmox-pxe.conf ] && cp -a /etc/dnsmasq.d/proxmox-pxe.conf "/etc/dnsmasq.d/proxmox-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
render "$script_dir/templates/dnsmasq-proxmox-pxe.conf.in" /etc/dnsmasq.d/proxmox-pxe.conf
if [ "$FIRMWARE" != auto ]; then
    if [ "$FIRMWARE" = bios ]; then
        sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/proxmox-pxe.conf
    elif [ "$FIRMWARE" = uefi ]; then
        sed -i -e '/tag:bios/d' /etc/dnsmasq.d/proxmox-pxe.conf
    fi
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-proxmox-pxe.conf.in" /etc/nginx/sites-available/proxmox-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/proxmox-pxe /etc/nginx/sites-enabled/proxmox-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-proxmox-pxe.conf.in" /etc/nginx/conf.d/proxmox-pxe.conf
fi

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

Proxmox VE PXE server is up: PVE $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/proxmox-pxe-access.log

PXE-boot the target. iPXE loads the installer kernel/initrd plus the
prepared ISO (~1.8 GB) over HTTP - target wants 4 GB+ RAM (8 GB+ to
actually run VMs) and VT-x/AMD-V enabled.
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    echo "AUTOMATED INSTALL: first candidate disk (sda/nvme0n1/vda...) will be ERASED."
    echo "After install, switch back to probe or set disk first in boot order,"
    echo "or a PXE-first target will reinstall itself."
else
    echo "Probe mode: interactive installer, no auto-install trigger. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: https://$TARGET_IP_STATIC:8006 (root / your password),"
    echo "ssh root@$TARGET_IP_STATIC, or ssh $ADMIN_USER@$TARGET_IP_STATIC (sudo)."
    echo "Static management IPv4 from answer.toml (from-answer); no DHCP lease involved."
else
    echo "After install: https://<DHCP address>:8006 (root / your password),"
    echo "ssh root@<DHCP address>, or ssh $ADMIN_USER@<DHCP address> (sudo)."
    echo "Network config is the DHCP lease written out static by the installer;"
    echo "reserve that address on the router to keep it stable."
fi
