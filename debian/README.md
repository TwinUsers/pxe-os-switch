# Debian PXE install

Debian installer over PXE from the Debian server .
dnsmasq runs proxyDHCP + TFTP (router stays DHCP server), iPXE chainloads
the installer kernel/initrd and preseed over HTTP on port 8080.

```sh
# via switch.sh (sets user/password hashes for you):
sudo ../switch.sh debian --user alice --arch amd64            # trixie, probe
sudo ../switch.sh debian --user alice --arch i386             # bookworm, probe
sudo ../switch.sh debian --user alice --arch i386 --install   # erases /dev/sda
sudo ../switch.sh debian --user alice --install --disk nvme0n1  # erases /dev/nvme0n1
# direct setup also works but needs ADMIN_USER + PASSWORD_HASH_SHA512 env.
```

- `ARCH=i386` = Debian 12 bookworm, the last release with an i386
  kernel/installer. `ARCH=amd64` = Debian 13 trixie.
- `ALLOW_INSTALL=0` (default): probe preseed, interactive installer,
  no partitioning answers, disk untouched. The served `preseed.cfg`
  carries `!` (locked) instead of the real password hash in probe
  mode; the real hash is rendered only with `--install`.
- `ALLOW_INSTALL=1`: `auto=true priority=critical`, full unattended
  install, whole-disk guided partitioning, GRUB to the same disk.
  Disk is `--disk NAME` (e.g. `nvme0n1`, `vda`), default `sda`:
  preseed `partman-auto/disk` and `grub-installer/bootdev` both point
  at `/dev/<disk>`. The `atomic` recipe sizes swap from RAM (no fixed
  swap size in the preseed).
- Downloads: the netboot tarball and its `linux`/`initrd.gz` are
  verified against the `SHA256SUMS` in the installer images dir
  before being served; a mismatch aborts setup.
- Permissions: `preseed.cfg` (hash-bearing) is `0640 root:<nginx
  user>` and the HTTP docroot `0750 root:<nginx user>`; kernel,
  initrd, `boot.ipxe` and the probe preseed stay `0644`, TFTP `a+rX`.
  Still plain HTTP on the LAN in install mode — LAN only.

Installed system: hostname `debian` (or `--hostname NAME`), the --user admin account (sudo,
root login disabled), Europe/London, gb keymap, DHCP IPv4 + IPv6
autoconfig (or static IPv4 with `--ip`), openssh-server. SSH to the DHCP/static address from
your router's leases. User/password via switch.sh `--user`/`--password`
(required, no defaults).

target note: bookworm i386 baseline is i686 with no SSE/SSE2 requirement
(SSE2 only became required for i386 userland in trixie, which has no i386
installer anyway), so the old 32-bit CPU should run it. 512 MB RAM is tight
for debian-installer but workable in text mode; the preseed avoids
tasksel/desktops. amd64 will not boot on the target at all (32-bit CPU) —
that option is for other machines.

Firmware: `--firmware bios|uefi` via switch.sh (amd64 only for uefi) preseeds
msdos+grub-pc or gpt+ESP+grub-efi; auto lets the installer detect. i386 BIOS only.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).

## debian-kvm template

`../switch.sh debian-kvm --user alice --install` reuses this sub-kit
with `KVM_TEMPLATE=1`: Debian 13 amd64 minimal plus
`qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients
bridge-utils virtinst cpu-checker` (`qemu-kvm` is only a virtual
package provided by `qemu-system-x86`), admin user in `libvirt`+`kvm`
groups, `libvirtd` enabled, default NAT network autostart
(`virsh net-autostart default`, symlink fallback in the installer
chroot). Hostname defaults to `debian-kvm`. amd64 only — the target
needs VT-x/AMD-V enabled in firmware; check with `kvm-ok` and
`virsh net-list --all` after install. Nested virtualization and
IOMMU are not enabled by default. `--packages` appends on top; all
other switch options behave as for plain Debian.

## debian-lamp template

`../switch.sh debian-lamp --user alice --install` reuses this sub-kit
with `LAMP_TEMPLATE=1`: Debian minimal plus `apache2 mariadb-server
php php-mysql libapache2-mod-php` (version-tracking metapackages:
PHP 8.4 on Debian 13 amd64, PHP 8.2 on Debian 12 i386 — both arches
work, amd64/13 is the default), `apache2` and `mariadb` enabled at
boot, web root `/var/www/html` with the default page. Hostname
defaults to `debian-lamp`. No firewall is configured: Apache listens
on port 80; MariaDB binds localhost only by default, so 3306 is not
exposed to the LAN. Run `mariadb-secure-installation` after first
boot. `--packages` appends on top; all other switch options behave
as for plain Debian.
