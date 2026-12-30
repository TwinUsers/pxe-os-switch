# NetBSD PXE autoinstall for target machine (512 MB)

NetBSD 11.1 i386 instead of Alpine. The target is well within NetBSD/i386
support (i486 and up), and 512 MB is plenty — no RAM tuning needed.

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
   `dhcpcd ex0;ftp http://<server>:8080/i.sh;sh i.sh` and Enter.
   (`ex0` is the 3Com 3C920.)
4. `i.sh` partitions wd0 (MBR, one NetBSD partition, FFSv2 root + 1 GB
   swap), extracts the sets over HTTP, creates the admin user from
   switch.sh --user/--password (required, no default; bcrypt hash is
   generated at switch time, none baked in), enables sshd/ntpd and
   dhcpcd on ex0 (DHCP IPv4 + IPv6 autoconfig, DNS from DHCP),
   installs the NetBSD bootloader,
   pings progress to the server, and reboots.

Bootloader note: this uses NetBSD's native bootblocks, not GRUB.
GRUB can chainload the NetBSD partition later if you still want it.

Safety: `ALLOW_INSTALL=0` in `config.env` makes `i.sh` ping the server
and exit without touching the disk — use that as the probe. Set it to 1,
rerun `setup-server.sh`, and repeat the sequence to really install.
Watch progress with `journalctl -u dnsmasq -u netbsd-pxe-watcher -f`.

BIOS: see `HEADLESS-BIOS.md` (NIC On w/MBA + PXE mode, MBA first in boot
sequence, or blind F1+F12 with the keyboard plugged in).

After install: SSH to the target's DHCP address (router leases) as the
--user account with the password you gave switch.sh.
Root has the same password as that user (NetBSD base has no doas/sudo),
so `su -` from it works.

Firmware: BIOS only; `--firmware uefi` is refused. Native bootblocks, not GRUB.
