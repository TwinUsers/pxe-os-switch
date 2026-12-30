# OpenBSD PXE autoinstall

OpenBSD 8.0 (default; `--release` to pin), amd64 (default) or i386.
BIOS PXE only; `--firmware uefi` is refused (UEFI autoinstall via
BOOTX64.EFI is unverified in this kit - boot in BIOS/CSM mode).
Needs `--mac`: like NetBSD, dnsmasq here is a full DHCP server for
that one MAC (pxeboot/autoinstall need DHCP filename + next-server),
router keeps serving everything else. If the router also answers the
target, exclude/reserve that MAC on the router.

How it works:

1. DHCP gives the target a fixed install-time lease, next-server =
   this server, filename = `pxeboot` (probe) or `auto_install`
   (install; a symlink to pxeboot - that name is what triggers
   autoinstall(8)).
2. TFTP loads pxeboot, `etc/boot.conf` loads `bsd.rd`.
3. Install mode: autoinstall fetches `http://<server>/install.conf`
   (port 80 - autoinstall hardcodes it, so this kit's nginx listens
   on 80, not 8080) and installs unattended: whole-disk MBR,
   autopartition layout, sets (bsd, bsd.mp, base/man +
   local site set) over HTTP from this server, verified against
   SHA256.sig by the installer. Probe mode serves no install.conf,
   so you get the interactive installer, disk untouched.
4. Installed system: hostname `openbsd` (or `--hostname NAME`), DHCP IPv4 + IPv6 autoconf,
   sshd on, root ssh login off, admin user (from switch.sh --user,
   required) in wheel with your password (bcrypt hash generated at
   switch time; root gets the same password for console), doas
   `permit persist :wheel` and UK keyboard via the site set,
   Europe/London.

After install, switch back to probe (or disable PXE-first boot):
with `--install` still armed, a PXE boot reinstalls and erases again.

Caveats: not hardware-tested. First disk is the installer's default
root disk; multi-disk targets, probe first and check. install.conf
contains the password hash over plain HTTP - LAN only.

Minimal sets only, sshd enabled at boot with password login for the admin user.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
