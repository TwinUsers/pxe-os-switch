# Slackware PXE install

Slackware 15.0 (current stable) over PXE from the Debian/Pi server.
dnsmasq runs proxyDHCP + TFTP (router stays DHCP server), iPXE loads
the `huge.s` kernel + installer initrd over HTTP on port 8080.

Slackware's setup is dialog-based with no unattended mode, so this
kit does a scripted install instead (like Arch): the setup appends a
small hook (`/etc/profile.d/pxe-os-switch.sh`, second cpio archive;
original initrd bytes untouched) to the installer initrd. The hook is
inert unless the kernel command line carries `pxeinstall=1`, which
only install mode passes.

```sh
# via switch.sh (sets user/password hash for you):
sudo ../switch.sh slackware --user alice             # 15.0 amd64, probe
sudo ../switch.sh slackware --user alice --install   # erases first non-removable disk
sudo ../switch.sh slackware --user alice --arch i386 --install  # 32-bit (i586)
sudo ../switch.sh slackware --user alice --release current --install  # rolling tree
sudo ../switch.sh slackware --user alice --install --disk nvme0n1
sudo ../switch.sh slackware --user alice --install --ip 192.168.1.50/24
```

- **amd64 and i386.** 32-bit Slackware packages are i586 and the
  `huge.s` kernel is built for i586 (no SSE2 needed), so this suits
  old 32-bit hardware. i386 is BIOS only; amd64 does BIOS or UEFI
  (GRUB either way, GPT, ESP or bios_grub partition).
- `RELEASE=15.0` (default) or `current`. Kernel (~11 MB) + initrd
  (~49 MB) are cached in `/srv/slackware-pxe/cache/`, MD5-verified
  against the tree `CHECKSUMS.md5`, whose GPG signature is verified
  against the tree `GPG-KEY`.
- Probe (default): stock Slackware installer boots, disk untouched;
  don't run `setup` unless you mean it. Served `install.sh` carries
  `!` instead of the real password hash.
- `--install`: hook DHCPs, fetches `install.sh`, which partitions
  (GPT, ext4/xfs/btrfs root per `--filesystem`, scaled swapfile),
  downloads a minimal package set one at a time from
  mirrors.slackware.com — each MD5-verified against `CHECKSUMS.md5` —
  and `installpkg`s it: curated `a/` base (kernel-huge + modules +
  firmware, no X/desktop), `ap/` sudo + slackpkg, `n/` dhcpcd,
  network-scripts, openssh, curl/wget. Slackware has no dependency
  resolution; `aaa_libraries` carries the shared libraries. Status
  pings go to the watcher; on `done` the MAC is marked and later PXE
  boots go to the local disk. Delete
  `/srv/slackware-pxe/www/done/<mac>` to reinstall. The installer
  also phones home for the auto-revert to probe (unless
  `--keep-installing`).

Installed system: hostname `slackware` (or `--hostname NAME`), admin
user in wheel + sudo (**root password is the same as the user's**),
Europe/London, en_GB locale, uk keymap, networking via
`rc.inet1.conf` for the PXE interface (DHCPv4 + SLAAC + DHCPv6, DNS
from DHCP; `--ip` for static IPv4 + static resolv.conf, IPv6 stays
autoconf), sshd on at boot (`rc.sshd` executable) with password
login. `--ssh-key FILE` installs a key; `--ssh-password-auth no`
makes SSH key-only. `--packages a,b` adds Slackware package names
(resolved in the tree index, MD5-verified, non-fatal if missing).

Caveats:

- Untested on hardware; syntax/render-checked only, plus initrd
  contents, package names, and checksum/hook mechanics verified
  against the real 15.0 tree. Scripted install, so more moving parts
  than preseed/autoinstall.
- Target needs internet during install (packages from the mirror,
  several hundred MB) and enough RAM for the installer initrd
  (~100 MB unpacked) plus package downloads — 512 MB+ recommended,
  more on amd64.
- Packages are the 15.0 release tree, not `patches/`; run
  `slackpkg update && slackpkg upgrade-all` after first boot
  (mirror preconfigured). `--release current` installs the rolling
  tree instead and can break without notice.
- The install script contains the password hash (install mode only;
  `!` in probe) over plain HTTP on the LAN, `0640 root:<nginx user>`
  on the server, docroot `0750`. LAN only.
- Default disk is first non-removable disk; probe first, check
  `lsblk`, use `--disk` to be sure.
