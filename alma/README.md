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
- `ALLOW_INSTALL=0` (default): interactive Anaconda, no kickstart,
  disk untouched.
- `ALLOW_INSTALL=1`: kickstart (`ks.cfg`) unattended install,
  `clearpart --all` + autopart, minimal environment + openssh-server
  + sudo, then reboot.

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
reach the AlmaLinux mirrors for packages; kickstart is served over plain
HTTP on the LAN and contains the admin password hash. Render/syntax
checked, not hardware-tested.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
