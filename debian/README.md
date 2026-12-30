# Debian PXE install

Debian installer over PXE from the Debian server .
dnsmasq runs proxyDHCP + TFTP (router stays DHCP server), iPXE chainloads
the installer kernel/initrd and preseed over HTTP on port 8080.

```sh
# via switch.sh (sets user/password hashes for you):
sudo ../switch.sh debian --user alice --arch amd64            # trixie, probe
sudo ../switch.sh debian --user alice --arch i386             # bookworm, probe
sudo ../switch.sh debian --user alice --arch i386 --install   # erases /dev/sda
# direct setup also works but needs ADMIN_USER + PASSWORD_HASH_SHA512 env.
```

- `ARCH=i386` = Debian 12 bookworm, the last release with an i386
  kernel/installer. `ARCH=amd64` = Debian 13 trixie.
- `ALLOW_INSTALL=0` (default): probe preseed, interactive installer,
  no partitioning answers, disk untouched.
- `ALLOW_INSTALL=1`: `auto=true priority=critical`, full unattended
  install, whole-disk guided partitioning on `/dev/sda`, GRUB to /dev/sda.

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
