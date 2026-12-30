#!/usr/bin/env bash
# Switch the PXE server between OS installers.
# Usage: sudo ./switch.sh <os> --user NAME [--password PASS]
#                          [--arch i386|amd64] [--release X] [--install]
#                          [--firmware auto|bios|uefi] [--hostname NAME]
#                          [--ssh-key FILE] [--ssh-password-auth yes|no]
#                          [--ip A.B.C.D[/NN]]
#   os: netbsd | alpine | debian | ubuntu | arch | fedora | proxmox | rocky | alma | openbsd | nixos | centos
#   default probe mode: installer boots, disk untouched
#   --install: real install on next PXE boot, ERASES the target disk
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
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

os=${1:-}; shift || true
arch=i386; arch_set=0; install=0; release=; mac=; server_ip=; iface=; gateway=; hostname=
firmware=auto; static_ip=
admin_user=; password=${PXE_PASSWORD:-}; ssh_key_file=; ssh_pubkey=; ssh_password_auth=yes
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
    --install) install=1; shift;;
    *) echo "unknown option: $1" >&2; exit 1;;
  esac
done
case "$os" in netbsd|alpine|debian|ubuntu|arch|fedora|proxmox|rocky|alma|openbsd|nixos|centos) ;;
  *) echo "usage: sudo ./switch.sh netbsd|alpine|debian|ubuntu|arch|fedora|proxmox|rocky|alma|openbsd|nixos|centos --user NAME [--password PASS] [--arch i386|amd64] [--release X] [--firmware auto|bios|uefi] [--hostname NAME] [--ssh-key FILE] [--ssh-password-auth yes|no] [--ip A.B.C.D[/NN]] [--install]" >&2; exit 1;;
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

{ [ "$os" = alpine ] || [ "$os" = ubuntu ] || [ "$os" = arch ] || [ "$os" = fedora ] || [ "$os" = proxmox ] || [ "$os" = rocky ] || [ "$os" = alma ] || [ "$os" = openbsd ] || [ "$os" = nixos ] || [ "$os" = centos ]; } && [ $arch_set = 0 ] && arch=amd64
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
  ubuntu:i386)
    echo "Ubuntu dropped i386 after 18.04; use --arch amd64" >&2; exit 1;;
esac
# Firmware support per OS. Partition scheme follows firmware
# (UEFI->GPT+ESP, BIOS->MBR or the kit's existing BIOS layout).
# Refuse unsupported combos here, before anything on the server is touched.
fw_refuse() { echo "$os/$arch: $1" >&2; exit 1; }
case "$os" in
  netbsd|openbsd)
    [ "$firmware" = uefi ] && fw_refuse "BIOS only (pxeboot + MBR install, both arches; UEFI PXE autoinstall is unverified here); boot the target in BIOS/CSM mode"
    ;;
  alpine|debian)
    if [ "$arch" = i386 ] && [ "$firmware" = uefi ]; then
      fw_refuse "i386 is BIOS only here (UEFI chainload is x86_64 iPXE); --firmware uefi not supported"
    fi
    ;;
  ubuntu)
    if [ "$firmware" != auto ]; then
      fw_refuse "subiquity autoinstall cannot force firmware mode; boot the target in the mode you want (UEFI->GPT, BIOS->MBR) and leave --firmware auto"
    fi
    ;;
  arch|fedora|proxmox|nixos)
    : # amd64 bios/uefi both supported (GRUB either way)
    ;;
esac
[ "$arch" = amd64 ] && echo "NOTE: amd64 needs a 64-bit CPU on the target."
# Default releases; --release overrides.
case "$os:$arch" in
  netbsd:*)  def=11.1;;   alpine:amd64) def=3.25.1;;  alpine:i386) def=3.18.12;;
  debian:i386) def=12;;   debian:amd64) def=13;;
  ubuntu:*)  def=24.04;;  arch:*) def=latest;;  fedora:*) def=45;;  rocky:*) def=10;;  alma:*) def=10;;  proxmox:*) def=9.3;;  openbsd:*) def=8.0;;  nixos:*) def=26.11;;  centos:*) def=10;;
esac
release=${release:-$def}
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
      hash_bcrypt=$(htpasswd -bnBC 8 "" "$password" 2>/dev/null | cut -d: -f2) || hash_bcrypt=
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
  echo "$mac" | grep -qiE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || { echo "--mac must look like aa:bb:cc:dd:ee:ff" >&2; exit 1; }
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
if { [ "$os" = netbsd ] || [ "$os" = openbsd ]; } && [ -z "$mac" ]; then
  echo "$os needs --mac aa:bb:cc:dd:ee:ff (its dnsmasq serves DHCP only to the target)" >&2; exit 1
fi
[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
# Server address/interface: flags > env > auto-detect from default route.
iface=${iface:-${PXE_INTERFACE:-$(ip -4 route show default | awk '{print $5; exit}')}}
server_ip=${server_ip:-${PXE_IP:-$(ip -4 -o addr show dev "$iface" | awk '{split($4,a,"/"); print a[1]; exit}')}}
gateway=${gateway:-${GATEWAY_IP:-$(ip -4 route show default | awk '{print $3; exit}')}}
[ -n "$iface" ] && [ -n "$server_ip" ] || { echo "could not auto-detect server IP/interface; use --server-ip and --interface" >&2; exit 1; }
echo "PXE server: $server_ip on $iface (gateway $gateway)"
echo "==> Disabling other OS PXE configs"
for other in netbsd alpine debian ubuntu arch fedora proxmox rocky alma openbsd nixos centos; do
  [ "$other" = "$os" ] && continue
  rm -f "/etc/dnsmasq.d/${other}-pxe.conf" \
        "/etc/nginx/sites-enabled/${other}-pxe" \
        "/etc/nginx/conf.d/${other}-pxe.conf"
  systemctl disable --now "${other}-pxe-watcher" >/dev/null 2>&1 || true
done

# Probe/install flag, in whatever form each kit takes it.
case "$os" in
  netbsd) sed -i "s/^ALLOW_INSTALL=.*/ALLOW_INSTALL=$install/" netbsd/config.env;;
  alpine)
    sed -i "s/^ALLOW_GENERIC_INSTALL=.*/ALLOW_GENERIC_INSTALL=$install/" \
        alpine/answers/default.answers
    rm -f /srv/alpine-pxe/www/answers/default.answers;;
esac

echo "==> Setting up $os/$arch release $release PXE server (install=$install, user=$admin_user, firmware=$firmware)"
ARCH=$arch ALLOW_INSTALL=$install RELEASE=$release TARGET_MAC=$mac HOSTNAME=$hostname PXE_IP=$server_ip PXE_INTERFACE=$iface GATEWAY_IP=$gateway DNS_IP=$gateway \
  ADMIN_USER=$admin_user PASSWORD_HASH_SHA512=$hash_sha512 FIRMWARE=$firmware \
  PASSWORD_HASH_BCRYPT=$hash_bcrypt SSH_PUBKEY="$ssh_pubkey" SSH_PASSWORD_AUTH=$ssh_password_auth TARGET_IP_STATIC=$target_ip_static TARGET_PREFIXLEN=$target_prefixlen TARGET_NETMASK=$target_netmask "./$os/setup-server.sh"

echo
echo "PXE server now serves: $os/$arch release $release, user=$admin_user${target_ip_static:+, static IP $target_ip_static/$target_prefixlen}${ssh_pubkey:+, ssh key installed} (probe=$([ $install = 1 ] && echo no || echo yes))"
case "$os" in
  netbsd) echo "Target: PXE -> sysinst -> Utility -> Run /bin/sh -> dhcpcd <iface>; ftp http://$server_ip:8080/i.sh; sh i.sh";;
  alpine) echo "Target: PXE -> iPXE menu auto-starts Alpine $release/$arch installer after 10s.";;
  debian) echo "Target: PXE -> iPXE -> Debian installer ($([ $arch = i386 ] && echo '12 bookworm' || echo '13 trixie')).";;
  ubuntu) echo "Target: PXE -> iPXE -> Ubuntu 24.04 installer (needs 2GB+ RAM, fetches ISO).";;
  arch) echo "Target: PXE -> iPXE -> Arch live env ($release); install script auto-runs only with --install.";;
  fedora) echo "Target: PXE -> iPXE -> Fedora $release Anaconda (needs 2GB+ RAM, packages from Fedora mirror).";;
  rocky) echo "Target: PXE -> iPXE -> Rocky $release Anaconda (2GB+ RAM, packages from Rocky mirrors).";;
  alma) echo "Target: PXE -> iPXE -> AlmaLinux $release Anaconda (2GB+ RAM, packages from Alma mirrors).";;
  centos) echo "Target: PXE -> iPXE -> CentOS Stream $release Anaconda (2GB+ RAM, packages from CentOS Stream mirror).";;
  proxmox) echo "Target: PXE -> iPXE -> Proxmox VE $release installer (needs 4GB+ RAM; root password = the one you gave).";;
  openbsd) echo "Target: PXE (BIOS) -> pxeboot -> bsd.rd; autoinstall only with --install. Switch back to probe after install.";;
  nixos) echo "Target: PXE -> iPXE -> NixOS $release live env; then: curl http://$server_ip:8080/install.sh | sudo bash (installs only with --install).";;
esac
echo "Watch: journalctl -u dnsmasq -f"
