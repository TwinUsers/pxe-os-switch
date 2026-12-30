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
   on 80, not 8080) and installs unattended: whole-disk MBR on the
   root disk (`--disk sd0`/`wd0`/... via switch.sh, default `sd0`),
   autopartition layout (OpenBSD's autopartitioning scales the swap
   partition itself - no fixed swap size in this kit), sets (bsd,
   bsd.mp, base/man + local site set) over HTTP from this server.
   Probe mode boots plain `pxeboot` (no `auto_install`), so you get
   the interactive installer, disk untouched; `install.conf` is
   still served but with the password hash redacted to `!` (locked
   root/user) - do not pick (A)utoinstall by hand in probe mode.
4. Installed system: hostname `openbsd` (or `--hostname NAME`), DHCP IPv4 + IPv6 autoconf,
   sshd on, root ssh login off, admin user (from switch.sh --user,
   required) in wheel with your password (bcrypt hash generated at
   switch time; root gets the same password for console), doas
   `permit persist :wheel` and UK keyboard via the site set,
   Europe/London.

After install, switch back to probe yourself: PXE keeps serving
until you do, and `--install` still armed means a PXE boot
reinstalls and erases again.

Caveats: not hardware-tested. Default root disk is `sd0`
(`--disk NAME` to change); multi-disk targets, probe first and
check. In install mode install.conf contains the password hash
over plain HTTP - LAN only (redacted to `!` in probe).

Network/checksums/permissions: the install-time lease is derived
from the detected LAN prefix (switch.sh passes
`PXE_PREFIXLEN`/`PXE_NETMASK`/`PXE_SUBNET`, overriding config.env's
/24 fallback) as network+201 for prefixes up to /24; on a smaller
subnet (>/24) or if network+201 collides with the server/gateway,
setup refuses and asks for a `TARGET_IP=<free address>` environment
override. Every downloaded file (pxeboot, bsd.rd, bsd, bsd.mp and
the set tarballs) is SHA256-verified on the server against
`SHA256.sig` (a missing entry is fatal); the locally built site set
is unsigned, hence install.conf's "Continue without verification =
yes". Served `install.conf` is 0640 root:nginx-user under a 0750
docroot; sets/kernels are 0644 and TFTP is world-readable (dnsmasq
drops privileges).

Minimal sets only, sshd enabled at boot with password login for the admin user.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).

Options (via switch.sh env; empty = default): `--packages a,b`
(`pkg_add` in install.site, PKG_PATH
`https://cdn.openbsd.org/pub/OpenBSD/<version>/packages/<arch>/`;
failure warns, install continues), `--timezone` (default
Europe/London), `--keymap` (default gb -> `keyboard.encoding=uk`;
us/de/fr/... raw), `--locale` (default en_GB.UTF-8, `LANG` in
/etc/profile; base locale support limited), `--domain` (default
lan; install.conf hostname host.domain, `search` appended to
resolv.conf if absent - dhcpleased may overwrite it from DHCP at
boot - and dnsmasq domain-name), `--swap` (MiB exact or `none`:
serves a disklabel autopartitioning template mirroring the >10GB
default layout with swap exact/omitted, referenced from
install.conf; empty = installer autopartition default untouched).
`--filesystem` is refused: FFS only.
