# AlmaLinux PXE install

Anaconda installer over PXE. dnsmasq proxyDHCP + TFTP
(router stays DHCP server), iPXE chainloads the pxeboot kernel/initrd
over HTTP on port 8080, packages install from the AlmaLinux BaseOS+AppStream mirrors.

```sh
sudo ../switch.sh alma --user alice              # AlmaLinux 10 (latest point), probe
sudo ../switch.sh alma --user alice --release 9  # 9.x instead (or pin 10.3)
sudo ../switch.sh alma --user alice --install    # unattended, erases disk
```

- amd64 only: RHEL clones dropped i686, `--arch i386` refuses.
- `--release` takes a major (10, 9, 8 = latest point release via the
  mirror symlink) or a pinned point release (10.3, 9.9).
- `ALLOW_INSTALL=0` (default, probe): interactive Anaconda, no
  kickstart passed (`inst.ks` omitted), disk untouched. The served
  `ks.cfg` has its admin password hash redacted to a `!` placeholder;
  the real hash is only rendered in install mode.
- `ALLOW_INSTALL=1`: kickstart (`ks.cfg`) unattended install,
  `clearpart --all` + autopart, minimal environment + openssh-server
  + sudo, then reboot.
- `--disk NAME` (e.g. `sda`, `nvme0n1`, `vda`; no `/dev/`): kickstart
  is restricted to that disk (`ignoredisk --only-use=NAME`,
  `clearpart --all --drives=NAME`, `bootloader --boot-drive=NAME`;
  autopart follows `ignoredisk`). Without `--disk` the kickstart
  erases **ALL** disks and setup prints
  `WARNING: no --disk: kickstart erases ALL disks`.
- Swap: no fixed-size swap partition; `autopart --type=plain` sizes
  swap from the target's RAM/disk (Anaconda's swap suggestion).
- The dnsmasq proxyDHCP range uses the LAN subnet/netmask detected by
  switch.sh (`PXE_SUBNET`/`PXE_NETMASK`/`PXE_PREFIXLEN` env, which
  overrides `config.env`), not an assumed /24.
- Served files: `ks.cfg` is `0640 root:<nginx user>` and the HTTP
  docroot `0750 root:<nginx user>`; kernel/initrd/`boot.ipxe` stay
  `0644`, TFTP files world-readable.
- Installer integrity: the pxeboot `vmlinuz`/`initrd.img` are verified
  against the sha256 in the install tree's `.treeinfo`
  (`images/pxeboot/...` entries) before serving; a stale cached copy
  (point release / rolling compose moved) is re-downloaded, and a
  mismatch aborts setup. `.treeinfo` is unsigned and fetched from the
  same TLS mirror, so this catches corruption/stale cache - the trust
  root is still TLS to the mirror, not a signature.

Installed system: hostname `alma` (or `--hostname NAME`), the --user admin account in wheel
(sudo; root locked), Europe/London, gb keymap, DHCP IPv4 + IPv6
autoconfig, sshd on, SELinux enforcing, firewall with ssh allowed.
SSH to the DHCP address from your router's leases.

Firmware: `--firmware bios|uefi` restricts PXE chainload to that mode;
kickstart autopart follows the mode the target booted in (UEFI -> GPT +
ESP, BIOS -> MBR). Boot the target accordingly.

Note: AlmaLinux also publishes x86_64_v2 builds for older CPUs
(pre-x86-64-v3); this kit uses the standard x86_64 build. Rocky/RHEL 10
requires x86-64-v3 - use --release 9 for older hardware.

Caveats: Anaconda wants ~2 GB+ RAM; the target needs internet access to
reach the AlmaLinux mirrors for packages; in install mode the kickstart is served over plain
HTTP on the LAN and contains the admin password hash (probe mode:
hash redacted to `!`, kickstart unused). Render/syntax
checked, not hardware-tested.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
