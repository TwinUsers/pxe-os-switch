# NetBSD PXE autoinstall

NetBSD 11.1, i386 (default) or amd64 (`--arch amd64`). Both boot BIOS PXE
via pxeboot_ia32.bin (shipped in both release trees) and install MBR +
native bootblocks. UEFI is refused: NetBSD UEFI PXE via bootx64.efi is
unverified in this kit - boot amd64 targets in BIOS/CSM mode.

How it works:

1. `dnsmasq` on the PXE server serves DHCP **only to the target's MAC**
   (static-only range, unknown clients ignored), because NetBSD's
   `pxeboot` needs a second DHCP reply naming the kernel, which
   proxyDHCP cannot supply. Your router keeps serving everything else.
   If the router also answers the target, reserve the same fixed IP for
   its MAC on the router so both agree.
2. BIOS PXE loads `pxeboot_ia32.bin` over TFTP; pxeboot then loads
   `netbsd-INSTALL.gz` over TFTP (vendor class `NetBSD:i386:libsa`).
3. sysinst starts. Go to a shell: Utility -> Run /bin/sh
   (or blind: Enter, Enter, `e` Enter, `a` Enter), then type
   `dhcpcd <iface>;ftp http://<server>:8080/i.sh;sh i.sh` and Enter.
   (`ifconfig -l` in the shell lists interfaces, e.g. ex0, wm0, re0.)
4. `i.sh` partitions the first disk (sd0/wd0/ld0, auto-detected) (MBR, one NetBSD partition, FFSv2 root + 1 GB
   swap), extracts the sets over HTTP, creates the admin user from
   switch.sh --user/--password (required, no default; bcrypt hash is
   generated at switch time, none baked in), enables sshd/ntpd and
   dhcpcd (DHCP IPv4 + IPv6 autoconfig, DNS from DHCP),
   installs the NetBSD bootloader,
   pings progress to the server, and reboots.

Bootloader note: this uses NetBSD's native bootblocks, not GRUB.
GRUB can chainload the NetBSD partition later if you still want it.

Safety: `ALLOW_INSTALL=0` in `config.env` makes `i.sh` ping the server
and exit without touching the disk — use that as the probe. Set it to 1,
rerun `setup-server.sh`, and repeat the sequence to really install.
Watch progress with `journalctl -u dnsmasq -u netbsd-pxe-watcher -f`.


After install: SSH to the target's DHCP address (router leases) as the
--user account with the password you gave switch.sh.
Root has the same password as that user (NetBSD base has no doas/sudo),
so `su -` from it works.

Firmware: BIOS only (both arches); `--firmware uefi` is refused. Native bootblocks, not GRUB.

Minimal sets only, sshd enabled at boot with password login for the admin user.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
