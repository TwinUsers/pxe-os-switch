#!/usr/bin/env bash
# openSUSE PXE install server: dnsmasq proxyDHCP+TFTP (iPXE) and nginx
# (Agama live kernel/initrd/squashfs + JSON profile over HTTP).
# ARCH, RELEASE and ALLOW_INSTALL come from the environment
# (parent switch script).
#   ARCH=amd64 only (Leap dropped 32-bit x86; Tumbleweed i586 exists
#     but is not served here)
#   RELEASE=16.1 (default) | 16.0 | tumbleweed. Leap <16 used the
#     YaST/AutoYaST installer and is refused.
#   ALLOW_INSTALL=0 probe (interactive Agama, disk untouched)
#   ALLOW_INSTALL=1 unattended Agama profile, ERASES the target disk
#   TARGET_DISK=<name> (sda/nvme0n1/vda, no /dev/) restricts the
#     erase/install to that disk; empty = first disk by name.
#   PXE_PREFIXLEN/PXE_NETMASK/PXE_SUBNET: detected LAN prefix from
#     switch.sh; env wins over config.env (no assumed /24).
#   TARGET_IP_STATIC=<ipv4> static IPv4 for the installed system
#     (with TARGET_NETMASK or TARGET_PREFIXLEN, GATEWAY_IP, DNS_IP);
#     empty/unset = DHCP. IPv6 stays auto either way.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ARCH=${ARCH:-amd64}
ALLOW_INSTALL=${ALLOW_INSTALL:-0}
RELEASE=${RELEASE:-16.1}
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
# Probe mode: Agama gets no inst.auto, so the served profile must not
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

# Static IPv4 validation (profile network section built later).
if [ -n "$TARGET_IP_STATIC" ]; then
    [ -n "$GATEWAY_IP" ] || die "TARGET_IP_STATIC requires GATEWAY_IP (use switch.sh --ip)"
    [ -n "$DNS_IP" ] || die "TARGET_IP_STATIC requires DNS_IP (use switch.sh --ip)"
    case "$TARGET_PREFIXLEN" in ""|*[!0-9]*) die "TARGET_IP_STATIC requires TARGET_PREFIXLEN (use switch.sh --ip)" ;; esac
fi

case "$ARCH" in
    amd64) ;;
    i386) die "openSUSE Leap is amd64 only here (Tumbleweed i586 exists but is not served); use ARCH=amd64 (needs a 64-bit CPU)." ;;
    *) die "ARCH must be amd64 (got: $ARCH)" ;;
esac
case "$RELEASE" in
    16.1|16.0) PRODUCT_ID=openSUSE_Leap
        ISO_URL="https://download.opensuse.org/distribution/leap/$RELEASE/installer/iso/agama-installer.x86_64-Leap_$RELEASE.iso" ;;
    tumbleweed) PRODUCT_ID=Tumbleweed
        ISO_URL="https://download.opensuse.org/tumbleweed/appliances/iso/agama-installer.x86_64-openSUSE.iso" ;;
    *) die "RELEASE must be 16.1, 16.0 or tumbleweed (Leap <16 used YaST/AutoYaST, not Agama; got: $RELEASE)" ;;
esac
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
    echo "WARNING: no --disk: Agama erases the first disk by name" >&2
    [ "$ALLOW_INSTALL" = 1 ] || echo "         (probe mode: profile is not used and the disk is untouched; this applies if you switch to --install without --disk)" >&2
fi
echo "Firmware: $FIRMWARE (Agama partitioning follows boot mode; forcing restricts PXE chainload and sets partition table type)"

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
# Domain: only when DOMAIN is set explicitly does the hostname become
# an FQDN (host.domain) and the search domain get set; unset keeps the
# short hostname as the other OSes do.
if [ -n "$DOMAIN_ENV" ]; then HOSTNAME_FQDN="$HOSTNAME.$DOMAIN"; else HOSTNAME_FQDN=$HOSTNAME; fi
# Root filesystem: ext4 by default (minimal, no snapper; openSUSE's
# own default is btrfs - pick it with --filesystem btrfs).
FILESYSTEM=${FILESYSTEM:-ext4}
# Swap: default 2 GiB partition; --swap SIZE exact, none = no swap.
SWAP_MIB=2048
case "$SWAP_SIZE" in
    '') ;;
    none) SWAP_MIB= ;;
    *) SWAP_MIB=$SWAP_SIZE ;;
esac

[ "$(id -u)" -eq 0 ] || die "run with sudo: sudo ARCH=$ARCH ALLOW_INSTALL=$ALLOW_INSTALL ./setup-server.sh"
command -v apt-get >/dev/null || die "Debian/Ubuntu only"
ip link show dev "$PXE_INTERFACE" >/dev/null 2>&1 || die "interface $PXE_INTERFACE not found"
ip -4 addr show dev "$PXE_INTERFACE" | grep -qw "$PXE_IP" || \
    die "$PXE_IP is not assigned to $PXE_INTERFACE"

log "Installing dnsmasq, nginx and iPXE"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dnsmasq nginx ipxe curl ca-certificates libarchive-tools python3

NGINX_USER=$(awk '$1=="user"{v=$2; sub(/;$/,"",v); print v; exit}' /etc/nginx/nginx.conf 2>/dev/null); NGINX_USER=${NGINX_USER:-www-data}; id "$NGINX_USER" >/dev/null 2>&1 || NGINX_USER=www-data
secure_served() { for f in "$@"; do [ -e "$f" ] || continue; chown "root:$NGINX_USER" "$f" 2>/dev/null || true; chmod 0640 "$f"; done; chown "root:$NGINX_USER" "$HTTP_ROOT" 2>/dev/null || true; chmod 0750 "$HTTP_ROOT"; }

mkdir -p "$TFTP_ROOT" "$HTTP_ROOT" "$CACHE_DIR"
for f in undionly.kpxe ipxe.efi; do
    [ -f "/usr/lib/ipxe/$f" ] && cp "/usr/lib/ipxe/$f" "$TFTP_ROOT/$f"
done
[ -s "$TFTP_ROOT/undionly.kpxe" ] || { curl -fL -o "$TFTP_ROOT/undionly.kpxe.part" https://boot.ipxe.org/undionly.kpxe && mv "$TFTP_ROOT/undionly.kpxe.part" "$TFTP_ROOT/undionly.kpxe"; }
[ -s "$TFTP_ROOT/ipxe.efi" ] || { curl -fL -o "$TFTP_ROOT/ipxe.efi.part" https://boot.ipxe.org/ipxe.efi && mv "$TFTP_ROOT/ipxe.efi.part" "$TFTP_ROOT/ipxe.efi"; } || true

log "Downloading openSUSE $RELEASE Agama installer ISO (cached, sha256-verified)"
iso_name=$(basename "$ISO_URL")
iso_cache="$CACHE_DIR/$iso_name"
# Published .sha256 next to the ISO; verify mandatory. (Unsigned file
# from same TLS origin: catches corruption/stale cache; trust root is
# TLS to download.opensuse.org. Tumbleweed ISO name is stable but its
# content rolls, so always re-check the published hash.)
want=$(curl -fsSL --retry 3 "$ISO_URL.sha256" | awk '{print $1; exit}') || die "could not fetch $ISO_URL.sha256"
case "$want" in *[!0-9a-f]*|"") die "bad sha256 published for $iso_name: $want" ;; esac
[ "${#want}" -eq 64 ] || die "bad sha256 published for $iso_name: $want"
if [ ! -s "$iso_cache" ] || [ "$(sha256sum "$iso_cache" | awk '{print $1}')" != "$want" ]; then
    curl -fL --retry 3 -o "$iso_cache.part" "$ISO_URL"
    got=$(sha256sum "$iso_cache.part" | awk '{print $1}')
    if [ "$got" != "$want" ]; then
        rm -f "$iso_cache.part"
        die "sha256 mismatch for $iso_name: got $got, published $want - refusing to serve unverified installer"
    fi
    mv "$iso_cache.part" "$iso_cache"
fi
# Extract Agama live boot files: kernel, initrd, squashfs root.
# bsdtar reads ISO9660 without mounting (works unprivileged-ish, Pi ok).
extract_dir="$CACHE_DIR/extract-$want"
if [ ! -s "$extract_dir/linux" ] || [ ! -s "$extract_dir/initrd" ] || [ ! -s "$extract_dir/squashfs.img" ]; then
    rm -rf "$extract_dir.part"; mkdir -p "$extract_dir.part"
    bsdtar -xf "$iso_cache" -C "$extract_dir.part" \
        boot/x86_64/loader/linux boot/x86_64/loader/initrd LiveOS/squashfs.img \
        || die "could not extract Agama boot files from $iso_name (layout changed?)"
    mv "$extract_dir.part/boot/x86_64/loader/linux" "$extract_dir.part/linux"
    mv "$extract_dir.part/boot/x86_64/loader/initrd" "$extract_dir.part/initrd"
    mv "$extract_dir.part/LiveOS/squashfs.img" "$extract_dir.part/squashfs.img"
    rm -rf "$extract_dir.part/boot" "$extract_dir.part/LiveOS"
    rm -rf "$extract_dir"; mv "$extract_dir.part" "$extract_dir"
fi
for f in linux initrd squashfs.img; do
    install -m 0644 "$extract_dir/$f" "$HTTP_ROOT/$f"
done

if [ "$ALLOW_INSTALL" = 1 ]; then
    KERNEL_ARGS="root=live:http://$PXE_IP:$HTTP_PORT/squashfs.img ip=dhcp rd.neednet=1 inst.auto=http://$PXE_IP:$HTTP_PORT/profile.json"
else
    # Probe: interactive Agama (web UI on target IP), no profile.
    KERNEL_ARGS="root=live:http://$PXE_IP:$HTTP_PORT/squashfs.img ip=dhcp rd.neednet=1"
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
        -e "s|__ADMIN_USER__|$(sed_escape "$ADMIN_USER")|g" \
        -e "s|__ADMIN_PASSWORD_HASH__|$(sed_escape "$ADMIN_PASSWORD_HASH")|g" \
        -e "s|__TIMEZONE__|$(sed_escape "$TIMEZONE")|g" \
        -e "s|__RELEASE__|$(sed_escape "$RELEASE")|g" \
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
        -e "s|__FILESYSTEM__|$(sed_escape "$FILESYSTEM")|g" \
        -e "s|__SWAP_SIZE__|$(sed_escape "$SWAP_SIZE")|g" \
        "$1" | if [ -n "$SSH_PUBKEY" ]; then sed 's| *__SSH_KEY_LINE__||g'; else sed '/__SSH_KEY_LINE__/d'; fi \
             | if [ -n "$TARGET_DISK" ]; then sed -e 's| *__DISK_LINE__||g' -e '/__NO_DISK_LINE__/d'; else sed -e '/__DISK_LINE__/d' -e 's| *__NO_DISK_LINE__||g'; fi \
             | if [ -n "$EXTRA_PACKAGES" ]; then sed 's| *__EXTRA_PACKAGES_LINE__||g'; else sed '/__EXTRA_PACKAGES_LINE__/d'; fi \
             | { if [ -n "$PXE_DONE_URL" ]; then sed 's| *__PXE_DONE_LINE__||g'; else sed '/__PXE_DONE_LINE__/d'; fi; } > "$2"
}

log "Rendering boot script, Agama profile and configs"
render "$script_dir/templates/boot.ipxe.in" "$HTTP_ROOT/boot.ipxe"
# Agama JSON profile generated with python3 (proper JSON escaping;
# values arrive via environment, hash already redacted in probe mode).
PRODUCT_ID=$PRODUCT_ID ADMIN_USER=$ADMIN_USER \
ADMIN_PASSWORD_HASH=$ADMIN_PASSWORD_HASH SSH_PUBKEY=$SSH_PUBKEY \
SSH_PASSWORD_AUTH=$SSH_PASSWORD_AUTH HOSTNAME_FQDN=$HOSTNAME_FQDN \
DOMAIN=$DOMAIN DOMAIN_EXPLICIT=${DOMAIN_ENV:+1} TIMEZONE=$TIMEZONE \
KEYMAP=$KEYMAP LOCALE=$LOCALE FILESYSTEM=$FILESYSTEM SWAP_MIB=$SWAP_MIB \
TARGET_DISK=$TARGET_DISK FIRMWARE=$FIRMWARE \
EXTRA_PACKAGES=$EXTRA_PACKAGES TARGET_IP_STATIC=$TARGET_IP_STATIC \
TARGET_PREFIXLEN=$TARGET_PREFIXLEN GATEWAY_IP=$GATEWAY_IP DNS_IP=$DNS_IP \
PXE_DONE_URL=$PXE_DONE_URL \
python3 - > "$HTTP_ROOT/profile.json" <<'PYEOF'
import json, os
e = os.environ
user = e["ADMIN_USER"]
post = [
    "#!/bin/bash",
    "set -x",
    # Admin in wheel + sudo for wheel (Agama user has no groups field).
    f"usermod -aG wheel {user} || true",
    "sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers || true",
    "grep -q '^%wheel' /etc/sudoers || echo '%wheel ALL=(ALL:ALL) ALL' >> /etc/sudoers",
    "systemctl enable sshd.service || systemctl enable ssh.service || true",
]
if e.get("SSH_PUBKEY"):
    post += [
        f"install -d -m 0700 -o {user} -g users /home/{user}/.ssh",
        f"printf '%s\\n' '{e['SSH_PUBKEY']}' > /home/{user}/.ssh/authorized_keys",
        f"chmod 0600 /home/{user}/.ssh/authorized_keys",
        f"chown {user}:users /home/{user}/.ssh/authorized_keys",
    ]
pw = "yes" if e.get("SSH_PASSWORD_AUTH", "yes") == "yes" else "no"
post += [
    "mkdir -p /etc/ssh/sshd_config.d",
    f"printf 'PasswordAuthentication {pw}\\n' > /etc/ssh/sshd_config.d/10-pxe-os-switch.conf",
    # Firewall: open ssh if firewalld is present (offline, in chroot).
    "command -v firewall-offline-cmd >/dev/null && firewall-offline-cmd --add-service=ssh || true",
]
if e.get("PXE_DONE_URL"):
    post.append(
        f"curl -fsS -m 5 '{e['PXE_DONE_URL']}' >/dev/null 2>&1 || "
        f"wget -q -T 5 -O /dev/null '{e['PXE_DONE_URL']}' || true")
parts = [{"search": {}, "deleteIfNeeded": True},
         {"filesystem": {"path": "/", "type": e["FILESYSTEM"]},
          "size": {"min": "7 GiB"}}]
if e.get("SWAP_MIB"):
    parts.append({"filesystem": {"path": "swap", "type": "swap"},
                  "size": f"{e['SWAP_MIB']} MiB"})
drive = {"alias": "target", "partitions": parts}
if e.get("TARGET_DISK"):
    drive["search"] = f"/dev/{e['TARGET_DISK']}"
if e.get("FIRMWARE") == "uefi":
    drive["ptableType"] = "gpt"
elif e.get("FIRMWARE") == "bios":
    drive["ptableType"] = "msdos"
conn = {"id": "pxe", "method6": "auto", "autoconnect": True,
        "persistent": True, "match": {"interface": ["e*"]}}
if e.get("TARGET_IP_STATIC"):
    conn.update({"method4": "manual",
                 "addresses": [f"{e['TARGET_IP_STATIC']}/{e['TARGET_PREFIXLEN']}"],
                 "gateway4": e["GATEWAY_IP"],
                 "nameservers": [e["DNS_IP"]]})
else:
    conn["method4"] = "auto"
if e.get("DOMAIN_EXPLICIT"):
    conn["dnsSearchList"] = [e["DOMAIN"]]
pkgs = ["openssh-server", "sudo"]
if e.get("EXTRA_PACKAGES"):
    pkgs += e["EXTRA_PACKAGES"].split(",")
profile = {
    "product": {"id": e["PRODUCT_ID"]},
    "hostname": {"static": e["HOSTNAME_FQDN"]},
    "user": {"fullName": user, "userName": user,
             "hashedPassword": True, "password": e["ADMIN_PASSWORD_HASH"]},
    "l10n": {"locale": e["LOCALE"], "keymap": e["KEYMAP"],
             "timezone": e["TIMEZONE"]},
    "software": {"patterns": ["minimal_base"], "packages": pkgs},
    "storage": {"drives": [drive],
                "boot": {"configure": True, "device": "target"}},
    "network": {"connections": [conn]},
    "access": {"ssh": "enabled", "webConsole": "default"},
    "questions": {"policy": "auto"},
    "scripts": {"post": [{"name": "pxe-os-switch.sh", "chroot": True,
                          "content": "\n".join(post) + "\n"}]},
}
if e["PRODUCT_ID"] == "openSUSE_Leap":
    profile["product"]["mode"] = "standard"  # not immutable
if e.get("SSH_PUBKEY"):
    profile["user"]["sshPublicKey"] = e["SSH_PUBKEY"]
print(json.dumps(profile, indent=2))
PYEOF
chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"
# Boot files stay world-readable 0644; profile.json (password hash in
# install mode) and the HTTP docroot are nginx-group only.
chmod 0644 "$HTTP_ROOT/linux" "$HTTP_ROOT/initrd" "$HTTP_ROOT/squashfs.img" "$HTTP_ROOT/boot.ipxe"
secure_served "$HTTP_ROOT/profile.json"

mkdir -p /etc/dnsmasq.d
if [ -e /etc/dnsmasq.d/opensuse-pxe.conf ]; then
    cp -a /etc/dnsmasq.d/opensuse-pxe.conf "/etc/dnsmasq.d/opensuse-pxe.conf.bak.$(date +%Y%m%d%H%M%S)"
    ls -t /etc/dnsmasq.d/opensuse-pxe.conf.bak.* 2>/dev/null | tail -n +4 | while read -r _bak; do rm -f "$_bak"; done
fi
render "$script_dir/templates/dnsmasq-opensuse-pxe.conf.in" /etc/dnsmasq.d/opensuse-pxe.conf
if [ "$FIRMWARE" != auto ]; then
    if [ "$FIRMWARE" = bios ]; then
        sed -i -e '/efi64/d' -e '/ipxe\.efi/d' /etc/dnsmasq.d/opensuse-pxe.conf
    elif [ "$FIRMWARE" = uefi ]; then
        sed -i -e '/tag:bios/d' /etc/dnsmasq.d/opensuse-pxe.conf
    fi
fi
if [ -d /etc/nginx/sites-available ]; then
    render "$script_dir/templates/nginx-opensuse-pxe.conf.in" /etc/nginx/sites-available/opensuse-pxe
    mkdir -p /etc/nginx/sites-enabled
    ln -sf /etc/nginx/sites-available/opensuse-pxe /etc/nginx/sites-enabled/opensuse-pxe
else
    mkdir -p /etc/nginx/conf.d
    render "$script_dir/templates/nginx-opensuse-pxe.conf.in" /etc/nginx/conf.d/opensuse-pxe.conf
fi

dnsmasq --test
nginx -t
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 67/udp; ufw allow 69/udp; ufw allow 4011/udp; ufw allow "$HTTP_PORT/tcp"
fi
systemctl enable dnsmasq nginx >/dev/null
systemctl restart dnsmasq nginx

cat <<EOF

openSUSE PXE server is up: openSUSE $RELEASE amd64, ALLOW_INSTALL=$ALLOW_INSTALL, user=$ADMIN_USER
Watch progress: journalctl -u dnsmasq -f; tail -f /var/log/nginx/opensuse-pxe-access.log

PXE-boot the target. iPXE loads the Agama live kernel/initrd/squashfs
over HTTP; packages come from download.opensuse.org (target needs
internet, 2GB+ RAM).
EOF
if [ "$ALLOW_INSTALL" = 1 ]; then
    if [ -n "$TARGET_DISK" ]; then
        echo "UNATTENDED INSTALL: only /dev/$TARGET_DISK will be ERASED."
    else
        echo "UNATTENDED INSTALL: first disk by name will be ERASED."
        echo "WARNING: no --disk: Agama erases the first disk by name" >&2
    fi
else
    echo "Probe mode: interactive Agama web UI on the target IP, no profile (served profile.json password hash redacted to '!'). Disk untouched."
fi
if [ -n "$TARGET_IP_STATIC" ]; then
    echo "After install: ssh $ADMIN_USER@$TARGET_IP_STATIC (static IPv4; sudo for root, root locked)."
else
    echo "After install: ssh $ADMIN_USER@<DHCP address> (check router leases; sudo for root, root locked)."
fi
