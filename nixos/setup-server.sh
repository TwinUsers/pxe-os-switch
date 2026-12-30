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
#   ALLOW_INSTALL=0 probe: live env boots, install.sh refuses to run.
#   ALLOW_INSTALL=1: boot.ipxe adds pxe_install=1; after autologin run
#     curl http://<server>:8080/install.sh | sudo bash
#     (no script= auto-run hook in the NixOS live env). ERASES disk.
#   TARGET_IP_STATIC (+TARGET_PREFIXLEN/GATEWAY_IP/DNS_IP, from
#     switch.sh --ip): static IPv4 in configuration.nix via
#     systemd-networkd (match Name = "e*"); empty = DHCP via dhcpcd.
#     IPv6 RA + DHCPv6 kept either way.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-26.11}
ADMIN_USER_ENV=${ADMIN_USER:-}
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
[ -n "$HOSTNAME_ENV" ] && HOSTNAME=$HOSTNAME_ENV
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
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT/done" "$CACHE_ROOT"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -f "$TFTP_ROOT/undionly.kpxe" ] || curl -fL -o "$TFTP_ROOT/undionly.kpxe" https://boot.ipxe.org/undionly.kpxe
[ -f "$TFTP_ROOT/ipxe.efi" ] || curl -fL -o "$TFTP_ROOT/ipxe.efi" https://boot.ipxe.org/ipxe.efi || true

# Netboot kernel/initrd for the channel, cached per release. The
# init=/nix/store/... path is in the project's netboot.ipxe; parse it
# rather than guessing the store hash.
BASE="https://github.com/nix-community/nixos-images/releases/download/nixos-$RELEASE"
for f in bzImage-x86_64-linux initrd-x86_64-linux netboot-x86_64-linux.ipxe; do
    if [ -f "$CACHE_ROOT/$RELEASE-$f" ]; then
        log "Using cached $RELEASE-$f"
    else
        log "Downloading $f (nixos-$RELEASE)"
        curl -fL --retry 3 -o "$CACHE_ROOT/$RELEASE-$f.part" "$BASE/$f"
        mv "$CACHE_ROOT/$RELEASE-$f.part" "$CACHE_ROOT/$RELEASE-$f"
    fi
done
cp "$CACHE_ROOT/$RELEASE-bzImage-x86_64-linux" "$HTTP_ROOT/bzImage"
cp "$CACHE_ROOT/$RELEASE-initrd-x86_64-linux" "$HTTP_ROOT/initrd"
INIT_PATH=$(grep -oE 'init=/nix/store/[^ ]+/init' "$CACHE_ROOT/$RELEASE-netboot-x86_64-linux.ipxe" | head -n 1)
[ -n "$INIT_PATH" ] || die "no init=/nix/store/.../init in netboot.ipxe; upstream format changed?"
KERNEL_ARGS="$INIT_PATH initrd=initrd nohibernate root=fstab loglevel=4 lsm=landlock,yama,bpf"
[ "$ALLOW_INSTALL" = 1 ] && KERNEL_ARGS="$KERNEL_ARGS pxe_install=1"

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
# Templates may tag lines __STATIC_ONLY__ / __DHCP_ONLY__ (networking
# block in configuration.nix.in); render keeps one set, drops the other.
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
        -e "s|__STATE_VERSION__|$(sed_escape "$STATE_VERSION")|g" \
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
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | if [ -n "$TARGET_IP_STATIC" ]; then sed -e '/__DHCP_ONLY__/d' -e 's|__STATIC_ONLY__||g'; \
               else sed -e '/__STATIC_ONLY__/d' -e 's|__DHCP_ONLY__||g'; fi > "$2"
}

log "Rendering boot script, install script, configuration.nix and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
render "$script_dir/templates/install.sh.in" "$HTTP_ROOT/install.sh"
# __GRUB_CONFIG__ stays: install.sh fills it per firmware/disk.
render "$script_dir/templates/configuration.nix.in" "$HTTP_ROOT/configuration.nix"
chmod 0644 "$HTTP_ROOT/boot.ipxe" "$HTTP_ROOT/install.sh" "$HTTP_ROOT/configuration.nix"
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

mkdir -p /etc/dnsmasq.d
[ -e /etc/dnsmasq.d/nixos-pxe.conf ] && cp -a /etc/dnsmasq.d/nixos-pxe.conf "/etc/dnsmasq.d/nixos-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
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
    echo "First disk will be ERASED; nixos-install needs internet (cache.nixos.org)."
else
    echo "Probe mode: live shell only; install.sh refuses to run. Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root)."
fi
