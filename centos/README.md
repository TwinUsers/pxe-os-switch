# CentOS Stream PXE install

Anaconda installer over PXE. dnsmasq proxyDHCP + TFTP
(router stays DHCP server), iPXE chainloads the pxeboot kernel/initrd
over HTTP on port 8080, packages install from the CentOS Stream BaseOS+AppStream mirror
(mirror.stream.centos.org).

```sh
sudo ../switch.sh centos --user alice              # CentOS Stream 10, probe
sudo ../switch.sh centos --user alice --release 9  # Stream 9 instead
sudo ../switch.sh centos --user alice --install    # unattended, erases disk
```

- amd64 only: the RHEL family dropped i686, `--arch i386` refuses.
- `--release` takes the Stream major: 10 (default) or 9. Stream is
  rolling, so you always get the current compose.
- `ALLOW_INSTALL=0` (default): interactive Anaconda, no kickstart,
  disk untouched.
- `ALLOW_INSTALL=1`: kickstart (`ks.cfg`) unattended install,
  `clearpart --all` + autopart, minimal environment + openssh-server
  + sudo, then reboot.

Installed system: hostname `centos` (or `--hostname NAME`), the --user admin account in wheel
(sudo; root locked), Europe/London, gb keymap, DHCP IPv4 + IPv6
autoconfig, sshd on, SELinux enforcing, firewall with ssh allowed.
SSH to the DHCP address from your router's leases.

Firmware: `--firmware bios|uefi` restricts PXE chainload to that mode;
kickstart autopart follows the mode the target booted in (UEFI -> GPT +
ESP, BIOS -> MBR). Boot the target accordingly.

Note: CentOS Stream 10 / RHEL 10 requires x86-64-v3 CPU; use --release 9 for older
64-bit hardware.

Caveats: Anaconda wants ~2 GB+ RAM; the target needs internet access to
reach the CentOS Stream mirrors for packages; kickstart is served over plain
HTTP on the LAN and contains the admin password hash. Render/syntax
checked, not hardware-tested.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
