# Fedora PXE install

Fedora Server installer (Anaconda) over PXE. dnsmasq proxyDHCP + TFTP
(router stays DHCP server), iPXE chainloads the pxeboot kernel/initrd
over HTTP on port 8080, packages install from the Fedora mirror.

```sh
sudo ../switch.sh fedora --user alice              # Fedora 45, probe
sudo ../switch.sh fedora --user alice --release 44 # older release
sudo ../switch.sh fedora --user alice --install    # unattended, erases disk
```

- amd64 only: Fedora dropped i686 after Fedora 30, `--arch i386` refuses.
- `ALLOW_INSTALL=0` (default): interactive Anaconda, no kickstart,
  disk untouched.
- `ALLOW_INSTALL=1`: kickstart (`ks.cfg`) unattended install,
  `clearpart --all` + autopart, minimal environment + openssh-server
  + sudo, then reboot.

Installed system: hostname `fedora` (or `--hostname NAME`), the --user admin account in wheel
(sudo; root locked), Europe/London, gb keymap, DHCP IPv4 + IPv6
autoconfig, sshd on, SELinux enforcing, firewall with ssh allowed.
SSH to the DHCP address from your router's leases.

Firmware: `--firmware bios|uefi` restricts PXE chainload to that mode;
kickstart autopart follows the mode the target booted in (UEFI -> GPT +
ESP, BIOS -> MBR). Boot the target accordingly.

Caveats: Anaconda wants ~2 GB+ RAM; the target needs internet access to
reach the Fedora mirror for packages; kickstart is served over plain
HTTP on the LAN and contains the admin password hash. Render/syntax
checked, not hardware-tested.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
