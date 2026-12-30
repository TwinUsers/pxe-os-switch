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
4. `i.sh` partitions the target disk (`--disk wd0`/`sd0`/... via
   switch.sh, else the first of sd0/wd0/ld0 auto-detected) (MBR, one
   NetBSD partition, FFSv2 root + swap scaled to the disk:
   min(2 GiB, disk/8), no swap under 4 GiB), extracts the sets over
   HTTP, creates the admin user from
   switch.sh --user/--password (required, no default; bcrypt hash is
   generated at switch time, none baked in), enables sshd/ntpd and
   dhcpcd (DHCP IPv4 + IPv6 autoconfig, DNS from DHCP),
   installs the NetBSD bootloader,
   pings progress to the server, and reboots.

Bootloader note: this uses NetBSD's native bootblocks, not GRUB.
GRUB can chainload the NetBSD partition later if you still want it.

Safety: probe mode (`ALLOW_INSTALL=0`, the default without
`--install`) makes `i.sh` ping the server and exit without touching
the disk. In probe mode the served `i.sh` also carries a redacted
`!` password hash (locked) instead of the real bcrypt hash — so do
not try to install by running it by hand in probe mode; that would
create a locked user. Use `switch.sh netbsd --install ...` for a
real install, which serves the real hash.
Watch progress with `journalctl -u dnsmasq -u netbsd-pxe-watcher -f`.

Network/checksums/permissions: the install-time lease is derived
from the detected LAN prefix (switch.sh passes
`PXE_PREFIXLEN`/`PXE_NETMASK`/`PXE_SUBNET`, overriding config.env's
/24 fallback) as network+201 for prefixes up to /24; on a smaller
subnet (>/24) or if network+201 collides with the server/gateway,
setup refuses and asks for a `TARGET_IP=<free address>` environment
override. Sets are SHA512-verified against the release's
`binary/sets/SHA512` (missing sums/entry is fatal); pxeboot and the
INSTALL kernel are verified against their directories' `SHA512`
when the release publishes one, otherwise TLS-only. Served `i.sh`
is 0640 root:nginx-user under a 0750 docroot; sets/kernels are 0644
and TFTP is world-readable (dnsmasq drops privileges).


After install: SSH to the target's DHCP address (router leases) as the
--user account with the password you gave switch.sh.
Root has the same password as that user (NetBSD base has no doas/sudo),
so `su -` from it works.

Firmware: BIOS only (both arches); `--firmware uefi` is refused. Native bootblocks, not GRUB.

Minimal sets only, sshd enabled at boot with password login for the admin user.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).

Options (via switch.sh env; empty = default): `--packages a,b`
(pkgsrc binary packages via chroot `pkg_add`, PKG_PATH
`https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/<x86_64|i386>/<version>/All`;
failure warns, install continues), `--timezone` (default
Europe/London), `--keymap` (default gb -> wscons `encoding uk` in
/etc/wscons.conf; us/de/fr/... raw), `--locale` (default
en_GB.UTF-8, `LANG` in /etc/profile; NetBSD base locale support is
limited, best-effort), `--domain` (default lan; hostname becomes
host.domain in myname/rc.conf, search domain via dhcpcd.conf
`static domain_search` in DHCP mode or resolv.conf in static mode,
dnsmasq domain-name), `--swap` (MiB exact or `none`; empty = scaled
above). `--filesystem` is refused: FFS only.
