#!/usr/bin/env bash
# Set up a Debian/Ubuntu machine as an Alpine PXE autoinstall server.
# Router DHCP stays in charge of IP addresses; dnsmasq runs as proxyDHCP+TFTP,
# nginx serves the Alpine netboot files, boot script, overlay and answers.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
PXE_IP_ENV=${PXE_IP:-}; PXE_INTERFACE_ENV=${PXE_INTERFACE:-}; HOSTNAME_ENV=${HOSTNAME:-}
. "$script_dir/config.env"
# Server address/interface overrides (e.g. Raspberry Pi: eth0, its LAN IP).
PXE_IP=${PXE_IP_ENV:-${PXE_IP:-}}
PXE_INTERFACE=${PXE_INTERFACE_ENV:-${PXE_INTERFACE:-}}
# --hostname (env) wins over config.env default.
HOSTNAME=${HOSTNAME_ENV:-alpine}
PXE_SUBNET=${PXE_SUBNET:-$(echo "$PXE_IP" | sed 's/\.[0-9]*$/.0/')}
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
printf 'ok\n' > "$HTTP_ROOT/health.txt"

cache_dir=/var/cache/alpine-pxe
mkdir -p "$cache_dir"
tarball="alpine-netboot-${ALPINE_VERSION}-${ALPINE_ARCH}.tar.gz"
base_url="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/${ALPINE_ARCH}"
log "Downloading Alpine ${ALPINE_VERSION} (${ALPINE_ARCH}) netboot tarball"
curl -fL --retry 3 -o "$cache_dir/$tarball" "$base_url/$tarball"
curl -fL --retry 3 -o "$cache_dir/$tarball.sha256" "$base_url/$tarball.sha256"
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
render() {
    local src=$1 dst=$2 default_item=local
    [ "${AUTO_START_INSTALL:-0}" = 1 ] && default_item=install
    sed \
        -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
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
        "$src" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi > "$dst"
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

# Apply admin user / password hash / networking to served answers.
# Idempotent flip-flop: DHCP block <-> static (--ip) block on an answers
# file kept from a previous run, nameserver line included (see below).
# AUTO_INTERFACE stays 0: the block below names eth0 explicitly.
for ans in "$HTTP_ROOT"/answers/*.answers; do
    ADMIN_USER=$ADMIN_USER \
    HOSTNAME=$HOSTNAME \
    BOOTLOADER=$BOOTLOADER DISKLABEL=$DISKLABEL \
    PASSWORD_HASH_SHA512=$PASSWORD_HASH_SHA512 \
    SSH_PUBKEY="$SSH_PUBKEY" SSH_PASSWORD_AUTH="$SSH_PASSWORD_AUTH" \
    TARGET_IP_STATIC="$TARGET_IP_STATIC" TARGET_NETMASK="$TARGET_NETMASK" \
    GATEWAY_IP="$GATEWAY_IP" DNS_IP="$DNS_IP" \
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
s = re.sub(r'^ssh_user="[^"]*"', 'ssh_user="' + user + '"', s, flags=re.M)
# SSH key / password-auth from switch.sh --ssh-key (idempotent).
for key in ("SSH_PUBKEY", "SSH_PASSWORD_AUTH"):
    val = os.environ.get(key, "")
    s, n = re.subn(r"^export " + key + r"=.*$",
                   "export " + key + "='" + val + "'", s, count=1, flags=re.M)
    if not n:
        s += "\nexport " + key + "='" + val + "'\n"
h = os.environ["PASSWORD_HASH_SHA512"]
s = re.sub(r"^export USER_PASSWORD_HASH=.*$",
           "export USER_PASSWORD_HASH='" + h + "'", s, flags=re.M)
# Bootloader/disk label from --firmware (idempotent).
for key in ("BOOTLOADER", "DISKLABEL"):
    val = os.environ[key]
    s, n = re.subn(r"^export " + key + r"=.*$", "export " + key + "=" + val, s, flags=re.M)
    if not n:
        s += "\nexport " + key + "=" + val + "\n"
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
open(path, "w").write(s)
PYEOF
done
echo "Answers: user=$ADMIN_USER, $NET_DESC, BOOTLOADER=$BOOTLOADER DISKLABEL=$DISKLABEL"

log "Building autoinstall overlay"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -a "$script_dir/overlay/." "$stage/"
sed -i \
    -e "s|__PXE_IP__|$(sed_escape "$PXE_IP")|g" \
    -e "s|__HTTP_PORT__|$(sed_escape "$HTTP_PORT")|g" \
    "$stage/etc/alpine-autoinstall.conf"
mkdir -p "$stage/etc/runlevels/default"
ln -sf /etc/init.d/local "$stage/etc/runlevels/default/local"
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
chmod 0755 "$stage/etc/local.d/10-alpine-autoinstall.start"
tar --owner=0 --group=0 -czf "$HTTP_ROOT/autoinstall.apkovl.tar.gz" -C "$stage" .
chmod 0644 "$HTTP_ROOT/autoinstall.apkovl.tar.gz"

backup_if_present() {
    local file=$1
    if [ -e "$file" ]; then
        cp -a "$file" "$file.bak.$(date +%Y%m%d%H%M%S)"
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

cat <<EOF

PXE server is up:
  Boot script : http://$PXE_IP:$HTTP_PORT/boot.ipxe
  Answers     : $HTTP_ROOT/answers/default.answers
  TFTP root   : $TFTP_ROOT

Before PXE-booting the target, edit the answers file:
  1. User/password already set from switch.sh --user/--password.
  2. Check TARGET_DISK / DISKOPTS / ERASE_DISKS (/dev/sda, /dev/nvme0n1, ...).
     That disk will be erased completely.
  3. Set ALLOW_GENERIC_INSTALL=1, or copy the file to
     $HTTP_ROOT/answers/<target-mac>.answers instead.

Then PXE-boot the target and choose "Install Alpine" in the menu.
EOF
if [ "$ALPINE_ARCH" = x86 ]; then
    echo "32-bit build: BIOS PXE only, GRUB (i386-pc) on a DOS-labelled disk."
    echo "Tuned for 512 MB RAM: rootflags=size=448M, mdev, 1 GB swap."
else
    echo "UEFI note: the packaged ipxe.efi is unsigned, so disable Secure Boot"
    echo "on the target (or use a signed iPXE/shim build)."
fi
