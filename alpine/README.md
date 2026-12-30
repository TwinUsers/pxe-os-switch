# Alpine Linux PXE autoinstall

Unattended Alpine install over the network for 32-bit x86 BIOS machines,
with GRUB as the installed bootloader. (Set `ALPINE_ARCH=x86_64` in
`config.env` for a 64-bit BIOS/UEFI target instead.)

How it works:

1. Your router keeps doing DHCP. `dnsmasq` on the PXE server runs as
   proxyDHCP + TFTP and chainloads iPXE (`undionly.kpxe` / `ipxe.efi`).
2. iPXE fetches `boot.ipxe` over HTTP and loads Alpine's netboot kernel,
   initramfs and modloop, plus `autoinstall.apkovl.tar.gz`.
3. The overlay's OpenRC `local` script downloads an answer file from the PXE
   server and runs `setup-alpine -e -f answers`, which partitions and installs
   to disk (`sys` mode), creates the admin user with your SSH key, enables
   OpenSSH, then reboots.

Defaults in the answer file: hostname `alpine` (or `--hostname NAME`), UK keymap, Europe/London,
DHCP IPv4 + IPv6 autoconfig on eth0 (or static IPv4 with `--ip`), main+community
repos, chrony, admin user/password from switch.sh `--user`/`--password`
(both required, no default user or baked-in hash),
extra packages `curl vim`, passwordless `doas` for `wheel`, root password
locked. Edit to taste.

## 1. Configure the PXE server

Use a Debian/Ubuntu machine on the same LAN/VLAN as the target, with a
static or DHCP-reserved address. Edit `config.env`:

```sh
PXE_IP=192.168.1.10        # this server's LAN address
PXE_INTERFACE=eth0         # interface facing the target
```

Then run:

```sh
sudo ./setup-server.sh
```

That installs dnsmasq/nginx/ipxe, downloads and checksum-verifies the Alpine
3.18.12 netboot tarball, renders the configs, builds the overlay, opens ufw
ports if ufw is active, and starts the services.

## 2. Configure the install

Edit the served answer file (path printed by the setup script, default
`/srv/alpine-pxe/www/answers/default.answers`):

- Replace `REPLACE_WITH_SSH_PUBLIC_KEY` with your SSH public key.
- Check `TARGET_DISK`, `DISKOPTS` and `ERASE_DISKS`. **That disk is erased
  completely.** Use `/dev/nvme0n1` etc. if needed; all three must agree.
- Set `ALLOW_GENERIC_INSTALL=1` to let any PXE-booted machine use this file,
  or leave it `0` and copy the file to `answers/<target-mac>.answers`
  (lowercase, e.g. `aa:bb:cc:dd:ee:ff.answers`) so only that machine installs.

The installer refuses to run if a placeholder remains, the disk fields
disagree, the target is a partition, is mounted, or is under 1 GB. It prints
the target disk and waits 10 seconds before starting.

Answer-file edits are served immediately; no service restart needed. Rerun
`setup-server.sh` only after changing `config.env` or the overlay.

## 3. Boot the target

PXE-boot it and choose **Install Alpine** in the menu. The menu defaults to
local disk after 10 seconds so a machine left PXE-first does not reinstall
itself; set `AUTO_START_INSTALL=1` in `config.env` (and rerun setup) for a
fully hands-free default. After the install reboots, boot from the local disk
and SSH in as the admin user.

Notes:

- 32-bit means BIOS PXE + GRUB `i386-pc` on a DOS-labelled disk
  (`BOOTLOADER=grub`, `DISKLABEL=dos` in the answer file). The packaged
  `ipxe.efi` is x86_64-only, so it is not offered to 32-bit targets.
  A rare 32-bit UEFI (IA32) machine needs a `bin-i386-efi/ipxe.efi` build
  and EFI answer-file settings instead.
- Tuned for 512 MB RAM (e.g. target machine, old 32-bit CPU/Celeron,
  3Com 3C920 NIC, IDE disk): the kernel line sets `rootflags=size=448M`
  because Alpine's diskless rootfs defaults to 50% of RAM, which is too
  small for the ~250 MB x86 modloop. The answer file uses `mdev` instead
  of udev, installs no extra packages, and creates 1 GB swap. It will be
  tight and slow, but the installed system itself is light. Enable PXE /
  network boot for the integrated NIC in the BIOS (F12 boot menu).
- The answer file travels over plain HTTP on the LAN. It contains only a
  public key by default; do not put passwords/hashes in it on an untrusted LAN.
- 32-bit x86 netboot only ships the `lts` kernel (no `virt` flavour).
- Troubleshooting: `journalctl -u dnsmasq -f` on the server shows PXE requests;
  the boot menu also has a live-only option that boots Alpine without installing.

## Headless target (no monitor/keyboard)

The kit is set up for this: the PXE menu auto-starts the installer after
10 seconds, the installer pings progress to the server
(`journalctl -u alpine-pxe-watcher -f` shows started/installing/done/failed),
and on success the server marks that MAC done so later PXE boots go straight
to the local disk. Delete `/srv/alpine-pxe/www/done/<mac>` to reinstall.
GRUB, the kernel and a login prompt are also on serial COM1 at 115200.

The one thing software cannot fix is the target BIOS. For a target to PXE-boot
headless, these must already be set (borrow a keyboard/monitor once if not):

- Integrated Devices: Network Interface Controller = **On w/MBA**, with the
  MBA boot mode set to **PXE** (Ctrl+Alt+B menu). Default is plain On, which
  does not network-boot.
- Boot Sequence: **MBA UNDI** first, hard drive second.
- **Report Keyboard Errors = Do Not Report**, or it halts at
  "keyboard failure, strike F1" with nobody to strike it.

After install, find the machine by its DHCP lease (hostname `alpine` (or `--hostname NAME`)) and
SSH in with the key from the answer file.

Firmware: `--firmware bios|uefi` via switch.sh (amd64 only for uefi) sets
`BOOTLOADER=grub`/`DISKLABEL=dos` or `BOOTLOADER=grub-efi`/`DISKLABEL=gpt`
in the served answers; auto keeps grub/dos. i386 is BIOS only.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
