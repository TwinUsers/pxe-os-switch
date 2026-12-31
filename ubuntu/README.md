# Ubuntu 26.04 PXE autoinstall (amd64 only)

**amd64 only.** Ubuntu dropped i386 after 18.04, so there is no i386
netboot/autoinstall for 26.04 — `ARCH=i386` makes setup refuse with that
message. The target (old 32-bit CPU, 32-bit) **cannot run this**; use it on a
64-bit machine. For the target use the NetBSD or Alpine kits.

How it works:

1. `dnsmasq` proxyDHCP + TFTP on the Debian server :
   router keeps handing out IPs, dnsmasq adds PXE info and serves iPXE
   (`undionly.kpxe` BIOS / `ipxe.efi` UEFI).
2. iPXE fetches `boot.ipxe` over HTTP :8080, loads the Ubuntu 26.04
   netboot `linux` + `initrd` from nginx.
3. Subiquity fetches the live-server ISO (`ISO_URL` in config.env,
   currently ubuntu-26.04.1-live-server-amd64.iso — bump it when a newer
   point release replaces it) and cloud-init `user-data`/`meta-data`
   from the same HTTP root (`ds=nocloud-net`).

```sh
sudo ../switch.sh ubuntu --user alice             # probe: interactive
sudo ../switch.sh ubuntu --user alice --install   # autoinstall: erases disk
sudo ../switch.sh ubuntu --user alice --install --disk nvme0n1  # that disk only
# direct setup also works but needs ADMIN_USER + PASSWORD_HASH_SHA512 env.
```

Probe mode omits `autoinstall` from the kernel cmdline, so the installer
is interactive and the disk is untouched until confirmed there. The
served `user-data` carries `"!"` (locked) instead of the real password
hash in probe mode; the real hash is rendered only with `--install`.
Autoinstall mode is fully unattended whole-disk install. `--disk NAME`
adds a subiquity storage `match: path: /dev/<disk>` to the direct
layout; without `--disk` there is no match and subiquity picks the
disk, as before.

Checksums: setup downloads only the loose netboot `linux`/`initrd`,
which have no published `SHA256SUMS` entry (the release-dir
`SHA256SUMS` covers the ISO and netboot tarball; the target fetches
the ISO itself), so those rely on HTTPS (`.part` + move into place).
Setup does fetch the release `SHA256SUMS` and refuses to run if
`ISO_URL` (when on releases.ubuntu.com) names an ISO that is no
longer listed there — bump the point release in `config.env`.

Permissions: `user-data` (hash-bearing) is `0640 root:<nginx user>`
and the HTTP docroot `0750 root:<nginx user>`; kernel, initrd,
`boot.ipxe` and `meta-data` stay `0644`, TFTP `a+rX`. Still plain
HTTP on the LAN in install mode — LAN only.

Installed system: hostname `ubuntu` (or `--hostname NAME`), the --user admin account,
Europe/London, gb keyboard, DHCP IPv4 + IPv6 (netplan dhcp4/dhcp6,
machine; or static IPv4 with `--ip`), openssh-server with password login. SSH to the
DHCP address from your router's leases. User/password via switch.sh
`--user`/`--password` (required, no defaults).

Note: the target needs enough RAM for the live installer (~2 GB+) and
internet access to fetch the ISO, or point `ISO_URL` at a local copy
served by nginx.

Firmware: `--firmware` non-auto is refused — subiquity cannot force it.
Boot the target in UEFI (GPT) or BIOS (MBR) mode; auto detects.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).

## ubuntu-kvm template

`../switch.sh ubuntu-kvm --user alice --install` reuses this sub-kit
(`KVM_TEMPLATE=1`): Ubuntu minimal plus `qemu-system-x86 qemu-utils
libvirt-daemon-system libvirt-clients bridge-utils virtinst
cpu-checker` in the autoinstall packages, admin user in `libvirt`+`kvm`
groups, `libvirtd` enabled and the default NAT network set to
autostart via late-commands. Hostname defaults to `ubuntu-kvm`.
amd64 only; the target needs VT-x/AMD-V enabled in firmware (verify
with `kvm-ok` after install). Nested virtualization and IOMMU are not
enabled by default.

## ubuntu-lamp template

`../switch.sh ubuntu-lamp --user alice --install` reuses this sub-kit
(`LAMP_TEMPLATE=1`): Ubuntu minimal plus `apache2 mariadb-server php
php-mysql libapache2-mod-php` (mod_php; PHP 8.5 on 26.04), `apache2`
and `mariadb` enabled via late-commands, web root `/var/www/html`.
Hostname defaults to `ubuntu-lamp`. No firewall is configured: Apache
listens on port 80, MariaDB binds localhost only by default (3306 not
exposed). Run `mariadb-secure-installation` after first boot.
