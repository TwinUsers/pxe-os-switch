#!/usr/bin/env bash
# Switch the PXE server between OS installers.
# Usage: sudo ./switch.sh <os> --user NAME [--password PASS]
#                          [--arch i386|amd64] [--release X] [--install]
#                          [--keep-installing]
#                          [--firmware auto|bios|uefi] [--hostname NAME]
#                          [--ssh-key FILE] [--ssh-password-auth yes|no]
#                          [--ip A.B.C.D[/NN]] [--disk NAME]
#                          [--packages a,b] [--timezone ZONE] [--keymap MAP]
#                          [--locale LOC] [--domain NAME] [--swap SIZE|none]
#                          [--filesystem ext4|xfs|btrfs]
#   os: netbsd | alpine | debian | debian-kvm | debian-lamp | ubuntu | ubuntu-kvm | ubuntu-lamp | arch | fedora | proxmox | rocky | alma | openbsd | nixos | centos | slackware | opensuse
#   default probe mode: installer boots, disk untouched
#   --install: real install on next PXE boot, ERASES the target disk.
#     By default the install is armed: the installer notifies the
#     server on completion (/pxe-done/<token>) and PXE reverts to
#     probe automatically, so the target cannot reinstall itself.
#   --keep-installing: with --install, stay serving the installer
#     after completion (no callback, no auto-revert); switch back
#     to probe yourself. Probe/keep-installing switches disarm any
#     previously armed install.
#   Installed systems use DHCP IPv4 + IPv6 autoconfig by default;
#   --ip A.B.C.D[/NN] gives a static IPv4 (default /24, gateway/DNS =
#   detected gateway or --gateway). IPv6 stays autoconf either way.
#   --user NAME: admin user to create (REQUIRED, no default).
#   --password PASS: that user's password (REQUIRED, or PXE_PASSWORD env;
#     no baked-in password/hash). Prefer PXE_PASSWORD env: a
#     command-line password lands in shell history and the process list.
#   --ssh-key FILE: public key file; installed in the admin user's
#     ~/.ssh/authorized_keys on every OS.
#   --ssh-password-auth yes|no: default yes; no = key-only SSH login
#     (requires --ssh-key, so you cannot lock yourself out).
#   --disk NAME: target disk to erase/install to (sda, nvme0n1, vda;
#     NetBSD/OpenBSD wd0/sd0). Default per OS.
#     Kickstart OSes erase ALL disks unless --disk restricts them.
#   --packages a,b: extra packages on top of the minimal install.
#   --timezone/--keymap/--locale/--domain: defaults Europe/London, gb,
#     en_GB.UTF-8, lan. --swap SIZE|none (512M, 2G; default scaled).
#     --filesystem ext4|xfs|btrfs (default per OS; NetBSD/OpenBSD FFS/UFS
#     only, Alpine/Ubuntu ext4 only, no btrfs
#     on Rocky/CentOS/Alma<10).
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

os=${1:-}; shift || true
arch=i386; arch_set=0; install=0; keep_installing=0; release=; mac=; server_ip=; iface=; gateway=; hostname=
firmware=auto; static_ip=; target_disk=
extra_packages=; opt_timezone=; opt_keymap=; opt_locale=; opt_domain=; opt_swap=; opt_filesystem=
admin_user=; password=${PXE_PASSWORD:-}; ssh_key_file=; ssh_pubkey=; ssh_password_auth=yes
unset PXE_PASSWORD  # don't leak plaintext password to setup children
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) arch=${2:?--arch needs i386 or amd64}; arch_set=1; shift 2;;
    --release) release=${2:?--release needs a version}; shift 2;;
    --mac) mac=${2:?--mac needs aa:bb:cc:dd:ee:ff}; shift 2;;
    --server-ip) server_ip=${2:?--server-ip needs an IPv4 address}; shift 2;;
    --interface) iface=${2:?--interface needs a name}; shift 2;;
    --gateway) gateway=${2:?--gateway needs an IPv4 address}; shift 2;;
    --hostname) hostname=${2:?--hostname needs a name}; shift 2;;
    --user) admin_user=${2:?--user needs a name}; shift 2;;
    --password) password=${2:?--password needs a value}; shift 2;;
    --firmware) firmware=${2:?--firmware needs auto, bios or uefi}; shift 2;;
    --ssh-key) ssh_key_file=${2:?--ssh-key needs a public key file}; shift 2;;
    --ssh-password-auth) ssh_password_auth=${2:?--ssh-password-auth needs yes or no}; shift 2;;
    --ip) static_ip=${2:?--ip needs A.B.C.D or A.B.C.D/NN}; shift 2;;
    --disk) target_disk=${2:?--disk needs a disk name like sda or nvme0n1}; shift 2;;
    --packages) extra_packages=${2:?--packages needs a comma list like htop,curl}; shift 2;;
    --timezone) opt_timezone=${2:?--timezone needs a zone like Europe/London}; shift 2;;
    --keymap) opt_keymap=${2:?--keymap needs a map like gb or us}; shift 2;;
    --locale) opt_locale=${2:?--locale needs a locale like en_GB.UTF-8}; shift 2;;
    --domain) opt_domain=${2:?--domain needs a DNS domain like lan}; shift 2;;
    --swap) opt_swap=${2:?--swap needs a size like 512M or 2G, or none}; shift 2;;
    --filesystem) opt_filesystem=${2:?--filesystem needs ext4, xfs or btrfs}; shift 2;;
    --install) install=1; shift;;
    --keep-installing) keep_installing=1; shift;;
    *) echo "unknown option: $1" >&2; exit 1;;
  esac
done
case "$os" in netbsd|alpine|debian|debian-kvm|debian-lamp|ubuntu|ubuntu-kvm|ubuntu-lamp|arch|fedora|proxmox|rocky|alma|openbsd|nixos|centos|slackware|opensuse) ;;
  *) echo "usage: sudo ./switch.sh netbsd|alpine|debian|debian-kvm|debian-lamp|ubuntu|ubuntu-kvm|ubuntu-lamp|arch|fedora|proxmox|rocky|alma|openbsd|nixos|centos|slackware|opensuse --user NAME [--password PASS] [--arch i386|amd64] [--release X] [--firmware auto|bios|uefi] [--hostname NAME] [--ssh-key FILE] [--ssh-password-auth yes|no] [--ip A.B.C.D[/NN]] [--disk NAME] [--packages a,b] [--timezone ZONE] [--keymap MAP] [--locale LOC] [--domain NAME] [--swap SIZE|none] [--filesystem ext4|xfs|btrfs] [--install] [--keep-installing]" >&2; exit 1;;
esac
case "$arch" in i386|amd64) ;; *) echo "--arch must be i386 or amd64" >&2; exit 1;; esac
case "$firmware" in auto|bios|uefi) ;; *) echo "--firmware must be auto, bios or uefi" >&2; exit 1;; esac
[ -n "$admin_user" ] || { echo "--user NAME is required (no default user)" >&2; exit 1; }
case "$admin_user" in
  root|*[!a-z0-9_-]*|[0-9-]*) echo "--user must be a plain lowercase username (not root)" >&2; exit 1;;
esac
[ ${#admin_user} -le 32 ] || { echo "--user too long (max 32)" >&2; exit 1; }
[ -n "$password" ] || { echo "password required: --password PASS or PXE_PASSWORD env (no default password)" >&2; exit 1; }

case "$ssh_password_auth" in yes|no) ;; *) echo "--ssh-password-auth must be yes or no" >&2; exit 1;; esac
if [ -n "$ssh_key_file" ]; then
  [ -f "$ssh_key_file" ] || { echo "--ssh-key: no such file: $ssh_key_file" >&2; exit 1; }
  ssh_pubkey=$(cat "$ssh_key_file")
  # Exactly one line, an OpenSSH public key, no quoting hazards (the key is
  # embedded in shell/YAML/Nix/kickstart configs served to the target).
  case "$ssh_pubkey" in
    *$'\n'*) echo "--ssh-key: file must contain exactly one public key line" >&2; exit 1;;
  esac
  echo "$ssh_pubkey" | grep -qE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+( [A-Za-z0-9@._+ -]*)?$' \
    || { echo "--ssh-key: not a recognised OpenSSH public key line (ssh-ed25519/ssh-rsa/ecdsa-*/sk-*)" >&2; exit 1; }
  if command -v ssh-keygen >/dev/null; then
    ssh-keygen -l -f "$ssh_key_file" >/dev/null 2>&1 \
      || { echo "--ssh-key: ssh-keygen cannot parse $ssh_key_file" >&2; exit 1; }
  fi
fi
if [ "$ssh_password_auth" = no ] && [ -z "$ssh_pubkey" ]; then
  echo "--ssh-password-auth no requires --ssh-key (refusing to lock you out)" >&2; exit 1
fi

{ [ "$os" = alpine ] || [ "$os" = ubuntu ] || [ "$os" = arch ] || [ "$os" = fedora ] || [ "$os" = proxmox ] || [ "$os" = rocky ] || [ "$os" = alma ] || [ "$os" = openbsd ] || [ "$os" = nixos ] || [ "$os" = centos ] || [ "$os" = slackware ] || [ "$os" = opensuse ] || [ "$os" = debian-kvm ] || [ "$os" = debian-lamp ] || [ "$os" = ubuntu-kvm ] || [ "$os" = ubuntu-lamp ]; } && [ $arch_set = 0 ] && arch=amd64
# Arch availability per OS.
case "$os:$arch" in
  proxmox:i386)
    echo "Proxmox VE is amd64 only; use --arch amd64" >&2; exit 1;;
  fedora:i386)
    echo "Fedora dropped i686 after Fedora 30; use --arch amd64" >&2; exit 1;;
  rocky:i386|alma:i386|centos:i386)
    echo "Rocky/Alma/CentOS Stream dropped i686; use --arch amd64" >&2; exit 1;;
  arch:i386)
    echo "Arch dropped i686 in 2017 (Arch32 is separate); use --arch amd64" >&2; exit 1;;
  nixos:i386)
    echo "NixOS dropped i686; use --arch amd64" >&2; exit 1;;
  ubuntu:i386|ubuntu-kvm:i386|ubuntu-lamp:i386)
    echo "Ubuntu dropped i386 after 18.04; use --arch amd64" >&2; exit 1;;
  debian-kvm:i386)
    echo "debian-kvm is amd64 only (KVM host needs a 64-bit CPU with VT-x/AMD-V); use --arch amd64" >&2; exit 1;;
  opensuse:i386)
    echo "openSUSE Leap is amd64 only here (Tumbleweed i586 exists but is not served); use --arch amd64" >&2; exit 1;;
esac
# Firmware support per OS. Partition scheme follows firmware
# (UEFI->GPT+ESP, BIOS->MBR or the kit's existing BIOS layout).
# Refuse unsupported combos here, before anything on the server is touched.
fw_refuse() { echo "$os/$arch: $1" >&2; exit 1; }
case "$os" in
  netbsd|openbsd)
    [ "$firmware" = uefi ] && fw_refuse "BIOS only (pxeboot + MBR install, both arches; UEFI PXE autoinstall is unverified here); boot the target in BIOS/CSM mode"
    ;;
  alpine|debian|debian-kvm|debian-lamp|slackware)
    if [ "$arch" = i386 ] && [ "$firmware" = uefi ]; then
      fw_refuse "i386 is BIOS only here (UEFI chainload is x86_64 iPXE); --firmware uefi not supported"
    fi
    ;;
  ubuntu|ubuntu-kvm|ubuntu-lamp)
    if [ "$firmware" != auto ]; then
      fw_refuse "subiquity autoinstall cannot force firmware mode; boot the target in the mode you want (UEFI->GPT, BIOS->MBR) and leave --firmware auto"
    fi
    ;;
  arch|fedora|proxmox|nixos|opensuse)
    : # amd64 bios/uefi both supported (GRUB either way)
    ;;
esac
[ "$arch" = amd64 ] && echo "NOTE: amd64 needs a 64-bit CPU on the target."
# Default releases; --release overrides.
case "$os:$arch" in
  netbsd:*)  def=11.1;;   alpine:amd64) def=3.25.1;;  alpine:i386) def=3.18.12;;
  debian:i386) def=12;;   debian:amd64) def=13;;   debian-kvm:*) def=13;;   debian-lamp:i386) def=12;;   debian-lamp:amd64) def=13;;
  ubuntu:*)  def=26.04;;  arch:*) def=latest;;  fedora:*) def=45;;  rocky:*) def=10;;  alma:*) def=10;;  proxmox:*) def=9.3;;  openbsd:*) def=8.0;;  nixos:*) def=26.11;;  centos:*) def=10;;  slackware:*) def=15.0;;  opensuse:*) def=16.1;;
esac
release=${release:-$def}
case "$release" in *[!A-Za-z0-9._-]*|'') echo "--release has invalid characters: $release" >&2; exit 1;; esac
if [ "$os" = opensuse ]; then
  case "$release" in 16.1|16.0|tumbleweed) ;;
    *) echo "--release for opensuse must be 16.1, 16.0 or tumbleweed (Leap <16 used YaST/AutoYaST, not Agama; got: $release)" >&2; exit 1;; esac
fi
if [ "$os" = alpine ] && [ "$arch" = i386 ]; then
  case "$release" in 3.1[0-8].*|3.[0-9].*) ;;
    *) echo "WARNING: Alpine $release i386 needs SSE2 (3.18.x is the last release without it).";; esac
fi

# Password hashes from the required password; nothing baked into the kit.
hash_sha512='' hash_bcrypt=''
if [ -n "$password" ]; then
  hash_sha512=$(printf %s "$password" | openssl passwd -6 -stdin) || {
    echo "openssl passwd -6 failed; cannot hash password" >&2; exit 1; }
  if [ "$os" = netbsd ] || [ "$os" = openbsd ]; then
    # NetBSD/OpenBSD want bcrypt. python3 crypt (blowfish), else htpasswd.
    hash_bcrypt=$(PXE_PW=$password python3 -c '
import crypt, os, sys
try:
    h = crypt.crypt(os.environ["PXE_PW"], crypt.mksalt(crypt.METHOD_BLOWFISH))
except Exception:
    sys.exit(1)
if not h or h == "*":
    sys.exit(1)
print(h)' 2>/dev/null) || hash_bcrypt=
    if [ -z "$hash_bcrypt" ] && command -v htpasswd >/dev/null; then
      hash_bcrypt=$(printf %s "$password" | htpasswd -niBC 8 "" 2>/dev/null | cut -d: -f2) || hash_bcrypt=
    fi
    [ -n "$hash_bcrypt" ] || {
      echo "cannot make a bcrypt hash: need python3 with crypt module or htpasswd (apache2-utils)" >&2
      exit 1; }
    # python3/htpasswd emit $2b$/$2y$; for ASCII passwords $2a$ is identical
    # and is what NetBSD's config has always used here.
    case "$password" in
      *[!\ -~]*) ;;
      *) hash_bcrypt=$(printf %s "$hash_bcrypt" | sed 's/^\$2[by]\$/$2a$/') ;;
    esac
  fi
  password=
fi

if [ -n "$hostname" ]; then
  echo "$hostname" | grep -qE '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' || { echo "--hostname must be a DNS label: lowercase letters/digits/hyphens, not starting/ending with a hyphen, max 63 chars" >&2; exit 1; }
fi
if [ -n "$mac" ]; then
  mac=$(printf %s "$mac" | tr 'A-F' 'a-f')
  echo "$mac" | grep -qE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || { echo "--mac must look like aa:bb:cc:dd:ee:ff" >&2; exit 1; }
fi
# --disk: target disk name, with or without /dev/ prefix.
target_disk=${target_disk#/dev/}
if [ -n "$target_disk" ]; then
  case "$os" in
    netbsd|openbsd)
      echo "$target_disk" | grep -qE '^[a-z]+[0-9]+$' \
        || { echo "--disk for $os must be a native disk name like wd0 or sd0 (got: $target_disk)" >&2; exit 1; } ;;
    *)
      echo "$target_disk" | grep -qE '^[a-z][a-z0-9]*$' \
        || { echo "--disk must be a disk name like sda, nvme0n1 or vda (got: $target_disk)" >&2; exit 1; } ;;
  esac
fi
# --ip: static IPv4 for the installed system, A.B.C.D or A.B.C.D/NN.
target_ip_static=; target_prefixlen=; target_netmask=
if [ -n "$static_ip" ]; then
  target_ip_static=${static_ip%%/*}
  case "$static_ip" in */*) target_prefixlen=${static_ip##*/};; *) target_prefixlen=24;; esac
  echo "$target_ip_static" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' \
    || { echo "--ip must be A.B.C.D or A.B.C.D/NN (got: $static_ip)" >&2; exit 1; }
  oldifs=$IFS; IFS=.
  # shellcheck disable=SC2086
  set -- $target_ip_static; IFS=$oldifs
  for octet in "$@"; do
    [ "$octet" -le 255 ] 2>/dev/null || { echo "--ip octet out of range: $static_ip" >&2; exit 1; }
    case "$octet" in 0?*) echo "--ip octet has leading zero: $static_ip" >&2; exit 1;; esac
  done
  case "$target_prefixlen" in *[!0-9]*|'') echo "--ip prefix must be 8-30 (got: /$target_prefixlen)" >&2; exit 1;; esac
  [ "$target_prefixlen" -ge 8 ] && [ "$target_prefixlen" -le 30 ] \
    || { echo "--ip prefix must be 8-30 (got: /$target_prefixlen)" >&2; exit 1; }
  target_netmask=$(python3 -c "import ipaddress,sys; print(ipaddress.IPv4Network('0.0.0.0/'+sys.argv[1]).netmask)" "$target_prefixlen")
  echo "WARNING: static IP $target_ip_static/$target_prefixlen - make sure it is outside the router DHCP pool or reserved there, or another machine may be leased the same address."
fi
if { [ "$os" = netbsd ] || [ "$os" = openbsd ] ; } && [ -z "$mac" ]; then
  echo "$os needs --mac aa:bb:cc:dd:ee:ff (its dnsmasq serves DHCP only to the target)" >&2; exit 1
fi
# --packages/--timezone/--keymap/--locale/--domain/--swap/--filesystem.
if [ -n "$extra_packages" ]; then
  echo "$extra_packages" | grep -qE '^[a-z0-9][a-z0-9+._-]*(,[a-z0-9][a-z0-9+._-]*)*$' \
    || { echo "--packages must be a comma list of package names like htop,curl (got: $extra_packages)" >&2; exit 1; }
fi
if [ -n "$opt_timezone" ]; then
  echo "$opt_timezone" | grep -qE '^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$' \
    || { echo "--timezone must be a zoneinfo name like Europe/London (got: $opt_timezone)" >&2; exit 1; }
  if [ -d /usr/share/zoneinfo ] && [ ! -f "/usr/share/zoneinfo/$opt_timezone" ]; then
    echo "--timezone: no such zone in /usr/share/zoneinfo: $opt_timezone" >&2; exit 1
  fi
fi
if [ -n "$opt_keymap" ]; then
  echo "$opt_keymap" | grep -qE '^[a-z]{2,3}(-[a-z]+)?$' \
    || { echo "--keymap must look like gb, us or de-nodeadkeys (got: $opt_keymap)" >&2; exit 1; }
fi
if [ -n "$opt_locale" ]; then
  echo "$opt_locale" | grep -qE '^[a-z]{2,3}_[A-Z]{2}(\.[A-Za-z0-9-]+)?(@[a-z]+)?$' \
    || { echo "--locale must look like en_GB.UTF-8 (got: $opt_locale)" >&2; exit 1; }
fi
if [ -n "$opt_domain" ]; then
  echo "$opt_domain" | grep -qE '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$' \
    || { echo "--domain must be a DNS domain like lan or home.example (got: $opt_domain)" >&2; exit 1; }
fi
# --swap normalized for setups: empty=default scaled, none, or MiB integer.
swap_size=
if [ -n "$opt_swap" ]; then
  case "$opt_swap" in
    none|0) swap_size=none ;;
    *[0-9]M) swap_size=${opt_swap%M} ;;
    *[0-9]G) swap_size=$(( ${opt_swap%G} * 1024 )) ;;
    *) echo "--swap must be a size like 512M or 2G, or none (got: $opt_swap)" >&2; exit 1 ;;
  esac
  if [ "$swap_size" != none ]; then
    case "$swap_size" in *[!0-9]*|'') echo "--swap must be a size like 512M or 2G, or none (got: $opt_swap)" >&2; exit 1;; esac
    { [ "$swap_size" -ge 64 ] && [ "$swap_size" -le 1048576 ]; } \
      || { echo "--swap size out of range (64M to 1T): $opt_swap" >&2; exit 1; }
  fi
fi
if [ -n "$opt_filesystem" ]; then
  case "$opt_filesystem" in ext4|xfs|btrfs) ;;
    *) echo "--filesystem must be ext4, xfs or btrfs (got: $opt_filesystem)" >&2; exit 1;; esac
  case "$os" in
    netbsd) echo "--filesystem: NetBSD root is FFS only; --filesystem $opt_filesystem not supported" >&2; exit 1;;
    openbsd) echo "--filesystem: OpenBSD root is FFS/UFS only; --filesystem $opt_filesystem not supported" >&2; exit 1;;
    alpine) [ "$opt_filesystem" = ext4 ] || { echo "--filesystem: Alpine setup-disk sys install is ext4 only; --filesystem $opt_filesystem not supported" >&2; exit 1; } ;;
    ubuntu|ubuntu-kvm|ubuntu-lamp) [ "$opt_filesystem" = ext4 ] || { echo "--filesystem: Ubuntu autoinstall direct layout is ext4 only; --filesystem $opt_filesystem not supported" >&2; exit 1; } ;;
    rocky|centos) [ "$opt_filesystem" != btrfs ] || { echo "--filesystem: $os (RHEL-family anaconda) has no btrfs support; use ext4 or xfs" >&2; exit 1; } ;;
    alma) if [ "$opt_filesystem" = btrfs ]; then case "$release" in 10*) ;; *) echo "--filesystem: AlmaLinux $release has no btrfs support (re-added in 10); use ext4 or xfs" >&2; exit 1;; esac; fi ;;
  esac
fi
[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
# Server address/interface: flags > env > auto-detect from default route.
iface=${iface:-${PXE_INTERFACE:-$(ip -4 route show default | awk '{print $5; exit}')}}
server_ip=${server_ip:-${PXE_IP:-$(ip -4 -o addr show dev "$iface" | awk '{split($4,a,"/"); print a[1]; exit}')}}
gateway=${gateway:-${GATEWAY_IP:-$(ip -4 route show default | awk '{print $3; exit}')}}
[ -n "$iface" ] && [ -n "$server_ip" ] || { echo "could not auto-detect server IP/interface; use --server-ip and --interface" >&2; exit 1; }
for v in "$server_ip" "$gateway"; do
  [ -z "$v" ] || echo "$v" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "invalid IPv4 address: $v" >&2; exit 1; }
done
case "$iface" in *[!A-Za-z0-9._-]*|'') echo "invalid interface name: $iface" >&2; exit 1;; esac
if [ -n "$target_ip_static" ]; then
  [ -n "$gateway" ] || { echo "--ip needs a gateway; none detected, use --gateway" >&2; exit 1; }
  [ "$target_ip_static" != "$server_ip" ] && [ "$target_ip_static" != "$gateway" ] \
    || { echo "--ip $target_ip_static collides with the PXE server/gateway address" >&2; exit 1; }
fi
# LAN prefix from the interface address (not assumed /24).
pxe_cidr=$(ip -4 -o addr show dev "$iface" | awk -v ip="$server_ip" '{split($4,a,"/"); if (a[1]==ip) {print $4; exit}}')
[ -n "$pxe_cidr" ] || pxe_cidr=$(ip -4 -o addr show dev "$iface" | awk '{print $4; exit}')
pxe_prefixlen=${pxe_cidr##*/}
case "$pxe_prefixlen" in ''|*[!0-9]*) pxe_prefixlen=24;; esac
read -r pxe_subnet pxe_netmask <<EOF
$(python3 -c "import ipaddress,sys; n=ipaddress.IPv4Network(sys.argv[1],strict=False); print(n.network_address, n.netmask)" "$server_ip/$pxe_prefixlen")
EOF
echo "PXE server: $server_ip/$pxe_prefixlen on $iface (gateway $gateway, subnet $pxe_subnet)"

# Install-complete callback: --install arms it unless
# --keep-installing; probe never does. The installer GETs
# PXE_DONE_URL when done, pxe-probe-watcher sees it in the nginx
# log and pxe-revert-probe.sh re-runs this OS setup as probe.
# OpenBSD serves HTTP on port 80, everything else on 8080.
kit_dir=$(pwd)
armed=0; done_token=; pxe_done_url=
if [ $install = 1 ] && [ $keep_installing = 0 ]; then
  armed=1
  done_token=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  [ ${#done_token} -eq 32 ] || { echo "could not generate callback token" >&2; exit 1; }
  done_port=8080; [ "$os" = openbsd ] && done_port=80
  pxe_done_url="http://$server_ip:$done_port/pxe-done/$done_token"
fi

# Snapshot current PXE service configs so a failed setup restores the
# previous working state instead of leaving no PXE at all.
snap=$(mktemp -d /tmp/pxe-switch-snap.XXXXXX)
for f in /etc/dnsmasq.d/*-pxe.conf /etc/nginx/sites-enabled/*-pxe /etc/nginx/conf.d/*-pxe.conf \
         /etc/pxe-os-switch/state /etc/pxe-os-switch/done-token \
         /etc/systemd/system/pxe-probe-watcher.service; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  mkdir -p "$snap$(dirname "$f")"
  cp -a "$f" "$snap$f"
done
probe_watcher_enabled=0
systemctl is-enabled pxe-probe-watcher >/dev/null 2>&1 && probe_watcher_enabled=1 || true
for other in netbsd alpine debian ubuntu arch fedora proxmox rocky alma openbsd nixos centos slackware opensuse; do
  systemctl is-enabled "${other}-pxe-watcher" >/dev/null 2>&1 && echo "$other" >> "$snap/watchers-enabled" || true
done
restore_snapshot() {
  echo "==> Setup failed; restoring previous PXE configs" >&2
  for f in /etc/dnsmasq.d/*-pxe.conf /etc/nginx/sites-enabled/*-pxe /etc/nginx/conf.d/*-pxe.conf \
           /etc/pxe-os-switch/state /etc/pxe-os-switch/done-token \
           /etc/systemd/system/pxe-probe-watcher.service; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rm -f "$f"
  done
  if [ -d "$snap/etc" ]; then cp -a "$snap/etc/." /etc/; fi
  for other in netbsd alpine debian ubuntu arch fedora proxmox rocky alma openbsd nixos centos slackware opensuse; do
    if [ -f "$snap/watchers-enabled" ] && grep -qx "$other" "$snap/watchers-enabled"; then
      systemctl enable --now "${other}-pxe-watcher" >/dev/null 2>&1 || true
    else
      systemctl disable --now "${other}-pxe-watcher" >/dev/null 2>&1 || true
    fi
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [ "$probe_watcher_enabled" = 1 ]; then
    systemctl enable --now pxe-probe-watcher >/dev/null 2>&1 || true
  else
    systemctl disable --now pxe-probe-watcher >/dev/null 2>&1 || true
  fi
  systemctl restart dnsmasq >/dev/null 2>&1 || true
  systemctl restart nginx >/dev/null 2>&1 || true
  rm -rf "$snap"
}
echo "==> Disabling other OS PXE configs"
for other in netbsd alpine debian ubuntu arch fedora proxmox rocky alma openbsd nixos centos slackware opensuse; do
  [ "$other" = "$os" ] && continue
  rm -f "/etc/dnsmasq.d/${other}-pxe.conf" \
        "/etc/nginx/sites-enabled/${other}-pxe" \
        "/etc/nginx/conf.d/${other}-pxe.conf"
  systemctl disable --now "${other}-pxe-watcher" >/dev/null 2>&1 || true
done

# Probe/install flag travels as ALLOW_INSTALL env; setups apply it
# without mutating kit files or deleting served answers. In probe mode
# setups redact the password hash in served configs.

# debian-kvm/debian-lamp and ubuntu-kvm/ubuntu-lamp are templates on
# the debian/ubuntu sub-kits: same setup and templates,
# KVM_TEMPLATE=1 / LAMP_TEMPLATE=1 add the KVM/libvirt or
# Apache/MariaDB/PHP packages and config.
setup_os=$os; kvm_template=0; lamp_template=0
if [ "$os" = debian-kvm ]; then setup_os=debian; kvm_template=1; fi
if [ "$os" = debian-lamp ]; then setup_os=debian; lamp_template=1; fi
if [ "$os" = ubuntu-kvm ]; then setup_os=ubuntu; kvm_template=1; fi
if [ "$os" = ubuntu-lamp ]; then setup_os=ubuntu; lamp_template=1; fi
echo "==> Setting up $os/$arch release $release PXE server (install=$install, user=$admin_user, firmware=$firmware${target_disk:+, disk=$target_disk})"
if ! KVM_TEMPLATE=$kvm_template LAMP_TEMPLATE=$lamp_template ARCH=$arch ALLOW_INSTALL=$install RELEASE=$release TARGET_MAC=$mac HOSTNAME=$hostname PXE_IP=$server_ip PXE_INTERFACE=$iface GATEWAY_IP=$gateway DNS_IP=$gateway \
  PXE_PREFIXLEN=$pxe_prefixlen PXE_NETMASK=$pxe_netmask PXE_SUBNET=$pxe_subnet TARGET_DISK=$target_disk \
  ADMIN_USER=$admin_user PASSWORD_HASH_SHA512=$hash_sha512 FIRMWARE=$firmware \
  PASSWORD_HASH_BCRYPT=$hash_bcrypt SSH_PUBKEY="$ssh_pubkey" SSH_PASSWORD_AUTH=$ssh_password_auth TARGET_IP_STATIC=$target_ip_static TARGET_PREFIXLEN=$target_prefixlen TARGET_NETMASK=$target_netmask \
  EXTRA_PACKAGES=$extra_packages TIMEZONE=$opt_timezone KEYMAP=$opt_keymap LOCALE=$opt_locale DOMAIN=$opt_domain SWAP_SIZE=$swap_size FILESYSTEM=$opt_filesystem PXE_DONE_URL="$pxe_done_url" bash "./$setup_os/setup-server.sh"; then
  restore_snapshot
  echo "switch to $os failed; previous PXE state restored" >&2
  exit 1
fi
rm -rf "$snap"
# Arm or disarm the install-complete callback now setup succeeded.
# (On setup failure restore_snapshot put the previous state back.)
if [ $armed = 1 ]; then
  # State holds the password hashes: dir 0700, files 0600,
  # shell-quoted so pxe-revert-probe.sh can source it safely.
  mkdir -p /etc/pxe-os-switch
  chmod 700 /etc/pxe-os-switch
  ( umask 077
    {
      printf 'OS=%q\n' "$os"
      printf 'ARCH=%q\n' "$arch"
      printf 'RELEASE=%q\n' "$release"
      printf 'ADMIN_USER=%q\n' "$admin_user"
      printf 'HOSTNAME=%q\n' "$hostname"
      printf 'TARGET_MAC=%q\n' "$mac"
      printf 'TARGET_IP_STATIC=%q\n' "$target_ip_static"
      printf 'TARGET_PREFIXLEN=%q\n' "$target_prefixlen"
      printf 'TARGET_NETMASK=%q\n' "$target_netmask"
      printf 'FIRMWARE=%q\n' "$firmware"
      printf 'TARGET_DISK=%q\n' "$target_disk"
      printf 'EXTRA_PACKAGES=%q\n' "$extra_packages"
      printf 'TIMEZONE=%q\n' "$opt_timezone"
      printf 'KEYMAP=%q\n' "$opt_keymap"
      printf 'LOCALE=%q\n' "$opt_locale"
      printf 'DOMAIN=%q\n' "$opt_domain"
      printf 'SWAP_SIZE=%q\n' "$swap_size"
      printf 'FILESYSTEM=%q\n' "$opt_filesystem"
      printf 'KVM_TEMPLATE=%q\n' "$kvm_template"
      printf 'LAMP_TEMPLATE=%q\n' "$lamp_template"
      printf 'SSH_PUBKEY=%q\n' "$ssh_pubkey"
      printf 'SSH_PASSWORD_AUTH=%q\n' "$ssh_password_auth"
      printf 'PXE_IP=%q\n' "$server_ip"
      printf 'PXE_INTERFACE=%q\n' "$iface"
      printf 'GATEWAY_IP=%q\n' "$gateway"
      printf 'PXE_PREFIXLEN=%q\n' "$pxe_prefixlen"
      printf 'PXE_NETMASK=%q\n' "$pxe_netmask"
      printf 'PXE_SUBNET=%q\n' "$pxe_subnet"
      printf 'PASSWORD_HASH_SHA512=%q\n' "$hash_sha512"
      printf 'PASSWORD_HASH_BCRYPT=%q\n' "$hash_bcrypt"
      printf 'KIT_DIR=%q\n' "$kit_dir"
    } > /etc/pxe-os-switch/state.tmp
    printf '%s\n' "$done_token" > /etc/pxe-os-switch/done-token.tmp
    mv /etc/pxe-os-switch/state.tmp /etc/pxe-os-switch/state
    mv /etc/pxe-os-switch/done-token.tmp /etc/pxe-os-switch/done-token )
  chmod 600 /etc/pxe-os-switch/state /etc/pxe-os-switch/done-token
  chmod +x "$kit_dir/pxe-probe-watcher.sh" "$kit_dir/pxe-revert-probe.sh"
  cat > /etc/systemd/system/pxe-probe-watcher.service <<UNIT
[Unit]
Description=PXE install-complete watcher (reverts PXE to probe)
After=nginx.service

[Service]
ExecStart=$kit_dir/pxe-probe-watcher.sh
Restart=on-failure
RestartSec=5
# The revert script runs as a child and disables this unit at the
# end; kill only the watcher, and do not wait long for it.
KillMode=process
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now pxe-probe-watcher >/dev/null
else
  # Probe or --keep-installing: disarm any previously armed install.
  systemctl disable --now pxe-probe-watcher >/dev/null 2>&1 || true
  rm -f /etc/pxe-os-switch/done-token /etc/pxe-os-switch/state
fi
# Prune timestamped config backups: keep newest 3 per file.
for pat in '/etc/dnsmasq.d/*.bak.*' '/etc/nginx/sites-available/*.bak.*' '/etc/nginx/conf.d/*.bak.*'; do
  # shellcheck disable=SC2086
  ls -t $pat 2>/dev/null | awk '{f=$0; sub(/\.bak\..*/,"",f); if (++c[f]>3) print}' | while read -r old; do rm -f "$old"; done
done
echo
echo "PXE server now serves: $os/$arch release $release, user=$admin_user${target_ip_static:+, static IP $target_ip_static/$target_prefixlen}${ssh_pubkey:+, ssh key installed} (probe=$([ $install = 1 ] && echo no || echo yes))"
if [ $armed = 1 ]; then
  echo "Install armed: on completion installer notifies server and PXE reverts to probe (--keep-installing to stay armed)"
elif [ $install = 1 ]; then
  echo "Install armed (--keep-installing): PXE stays serving the installer after install; switch back to probe (or another OS) when done."
fi
case "$os" in
  netbsd) echo "Target: PXE -> sysinst -> Utility -> Run /bin/sh -> dhcpcd <iface>; ftp http://$server_ip:8080/i.sh; sh i.sh";;
  alpine) echo "Target: PXE -> iPXE menu auto-starts Alpine $release/$arch installer after 10s.";;
  debian) echo "Target: PXE -> iPXE -> Debian $release installer.";;
  debian-kvm) echo "Target: PXE -> iPXE -> Debian $release installer + KVM/libvirt (needs VT-x/AMD-V enabled in firmware; check with kvm-ok after install).";;
  debian-lamp) echo "Target: PXE -> iPXE -> Debian $release installer + LAMP (Apache/MariaDB/PHP; web root /var/www/html, http://<target-ip>/ after install).";;
  ubuntu) echo "Target: PXE -> iPXE -> Ubuntu $release installer (needs 2GB+ RAM, fetches ISO).";;
  ubuntu-kvm) echo "Target: PXE -> iPXE -> Ubuntu $release installer + KVM/libvirt (needs 2GB+ RAM, VT-x/AMD-V in firmware; check with kvm-ok after install).";;
  ubuntu-lamp) echo "Target: PXE -> iPXE -> Ubuntu $release installer + LAMP (Apache/MariaDB/PHP; web root /var/www/html, http://<target-ip>/ after install).";;
  arch) echo "Target: PXE -> iPXE -> Arch live env ($release); install script auto-runs only with --install.";;
  fedora) echo "Target: PXE -> iPXE -> Fedora $release Anaconda (needs 2GB+ RAM, packages from Fedora mirror).";;
  rocky) echo "Target: PXE -> iPXE -> Rocky $release Anaconda (2GB+ RAM, packages from Rocky mirrors).";;
  alma) echo "Target: PXE -> iPXE -> AlmaLinux $release Anaconda (2GB+ RAM, packages from Alma mirrors).";;
  centos) echo "Target: PXE -> iPXE -> CentOS Stream $release Anaconda (2GB+ RAM, packages from CentOS Stream mirror).";;
  proxmox) echo "Target: PXE -> iPXE -> Proxmox VE $release installer (needs 4GB+ RAM; root password = the one you gave).";;
  openbsd) echo "Target: PXE (BIOS) -> pxeboot -> bsd.rd; autoinstall only with --install.";;
  nixos) echo "Target: PXE -> iPXE -> NixOS $release live env; then: curl http://$server_ip:8080/install.sh | sudo bash (installs only with --install).";;
  slackware) echo "Target: PXE -> iPXE -> Slackware $release installer; unattended install only with --install (packages from mirrors.slackware.com)." ;;
  opensuse) echo "Target: PXE -> iPXE -> openSUSE $release Agama installer (needs 2GB+ RAM, packages from download.opensuse.org)." ;;
esac
echo "Watch: journalctl -u dnsmasq -f"
