# PXE OS Switch

Install eighteen different operating systems over PXE from one small Debian
server — pick an OS, PXE-boot the target, get a minimal system with SSH.

`switch.sh` points the server at one OS installer at a time. Switching
disables the other OSes' dnsmasq/nginx/watcher config so nothing fights
over DHCP, TFTP, or the HTTP port, then runs the chosen OS's setup.
Nothing is baked in: no default user, password, MAC address, hostname,
or server IP. You supply the admin user and password on every run.

> **Warning:** `--install` erases the target's disk unattended on the
> next PXE boot. The default is probe mode — the installer boots and the
> disk is untouched. Always probe first after a switch.

## Features

- **Eighteen OSes** from one server: NetBSD, Alpine, Debian, Debian+KVM
  (`debian-kvm` template), Debian+LAMP (`debian-lamp` template),
  Ubuntu, Ubuntu+KVM (`ubuntu-kvm` template), Ubuntu+LAMP
  (`ubuntu-lamp` template), Arch, Fedora, Proxmox VE, Rocky,
  AlmaLinux, CentOS Stream, OpenBSD, NixOS, Slackware, openSUSE
- **Probe / install modes** — probe boots the installer with the disk
  untouched; `--install` makes the next PXE boot erase and install
- **Auto-revert to probe** — by default `--install` arms a completion
  callback: when the installer finishes it phones home, and the server
  switches itself back to probe (same OS and parameters, disk
  untouched on the next PXE boot) so a PXE-first target does not
  reinstall itself. `--keep-installing` opts out for multi-machine
  installs
- **Minimal + SSH** — base/core packages only, no desktop, openssh
  enabled at boot with password login (key optional, key-only possible)
- **Networking guaranteed** — interface up at boot, DHCPv4 + IPv6
  autoconfig (SLAAC/DHCPv6), DNS from DHCP, no post-install steps
- **Options that map to every OS** — `--hostname`, `--ip` (static IPv4),
  `--ssh-key`, `--arch`, `--release`, `--firmware`
- **BIOS and UEFI** — GRUB either way; partition scheme follows firmware
  (UEFI → GPT+ESP, BIOS → MBR)
- **Runs on a Raspberry Pi** — the server side is architecture-agnostic
  (32-bit ARM is fine); x86 iPXE binaries are downloaded if the distro
  package doesn't ship them
- **LAN-only by design** — PXE is broadcast-based; install configs
  (including the password hash) are served over plain HTTP on your LAN

## Supported operating systems

| OS | i386 | amd64 | Default | Method | Notes |
|---|---|---|---|---|---|
| NetBSD | 11.1 | 11.1 | i386 11.1 | pxeboot + TFTP kernel, sysinst script | Needs `--mac`, BIOS only |
| Alpine | 3.18.12 (EOL) | 3.25.1 | amd64 3.25.1 | iPXE + answer file, GRUB | i386 pinned to 3.18: newer needs SSE2 |
| Debian | 12 bookworm | 13 trixie (13.8) | i386 12 | iPXE + preseed | 12 is the last i386 release |
| Debian+KVM | — (amd64 only) | 13 trixie | amd64 13 | iPXE + preseed (debian template) | KVM/libvirt host; needs VT-x/AMD-V |
| Debian+LAMP | 12 bookworm | 13 trixie | amd64 13 | iPXE + preseed (debian template) | Apache/MariaDB/PHP web server |
| Ubuntu | dropped after 18.04 | 26.04 LTS | amd64 26.04 | iPXE + autoinstall | Needs 2 GB+ RAM, fetches ISO |
| Ubuntu+KVM | — (amd64 only) | 26.04 LTS | amd64 26.04 | iPXE + autoinstall (ubuntu template) | KVM/libvirt host; needs VT-x/AMD-V |
| Ubuntu+LAMP | — (amd64 only) | 26.04 LTS | amd64 26.04 | iPXE + autoinstall (ubuntu template) | Apache/MariaDB/PHP web server |
| Arch | dropped 2017 | latest (rolling) | amd64 latest | iPXE + archiso script | Needs internet + 2 GB+ RAM |
| Fedora | dropped after 30 | 45 | amd64 45 | iPXE + kickstart | Anaconda, 2 GB+ RAM |
| Proxmox VE | — | 9.3 | amd64 9.3 | iPXE + answer.toml | Full hypervisor stack, 4 GB+ RAM |
| Rocky | dropped | 10.3 (9/8 avail.) | amd64 10 | iPXE + kickstart | 10 needs x86-64-v3 |
| AlmaLinux | dropped | 10.3 (9/8 avail.) | amd64 10 | iPXE + kickstart | Standard x86_64 build |
| CentOS Stream | dropped | 10 (9 avail.) | amd64 10 | iPXE + kickstart | 10 needs x86-64-v3 |
| OpenBSD | 8.0 | 8.0 | amd64 8.0 | pxeboot + autoinstall | Needs `--mac`, BIOS only, HTTP port 80 |
| NixOS | dropped | 26.11 | amd64 26.11 | iPXE + netboot script | One manual `curl` step on target |
| Slackware | 15.0 (i586) | 15.0 | amd64 15.0 | iPXE + installer initrd script | i586: no SSE2 needed; packages from mirror |
| openSUSE | — (Tumbleweed i586 not served) | Leap 16.1 / Tumbleweed | amd64 16.1 | iPXE + Agama JSON profile | Leap <16 (YaST) refused; 2 GB+ RAM |

NetBSD and Debian default to i386, which suits old 32-bit hardware;
everything else defaults to amd64. Unsupported arch/firmware
combinations refuse before anything on the server is touched.

Only the NetBSD i386 path is proven on hardware. The rest are
syntax/render-checked, not hardware-tested — probe first.

## Requirements

### Server

- Debian or Raspberry Pi OS (any architecture, including 32-bit ARM),
  with root/sudo. Setups install `dnsmasq`, `nginx`, and fetch tools
  via apt as needed.
- Wired ethernet on the same subnet as the target. PXE relies on DHCP
  broadcasts, so server and target must share a broadcast domain.
- Server IP/interface auto-detect from the default route and are
  printed on each run; override with `--server-ip` / `--interface`
  (see [Troubleshooting](#troubleshooting)).
- One exception: Proxmox ISO preparation needs an amd64 machine. On a
  Pi, prepare the files on amd64 and copy them over; serving from the
  Pi works once prepared (see `proxmox/README.md`).

### Router / DHCP

For sixteen of the eighteen OSes the kit's dnsmasq runs in **proxyDHCP**
mode: your router stays the DHCP server and hands out addresses as
usual, while the kit only adds PXE boot information. They coexist
without configuration changes.

NetBSD and OpenBSD are different: their `pxeboot` needs bootfile and
next-server information that proxyDHCP cannot supply, so for those two
the kit's dnsmasq is a full DHCP server — but only for the one target
MAC you pass with `--mac`; all other clients are ignored. Your router
may still race it for that one machine (see
[Troubleshooting](#troubleshooting)).

### Target

- PXE-capable NIC (BIOS PXE or UEFI PXE), set to boot from network
  before disk — or use the firmware boot menu each time.
- amd64 installs need a 64-bit CPU; Rocky 10 / CentOS Stream 10 need
  x86-64-v3 (use `--release 9` for older hardware).
- RAM minimums: Ubuntu, Arch, Fedora/Rocky/Alma/CentOS (Anaconda), and
  NixOS installers want 2 GB+; Proxmox wants 4 GB+ to install.
  NetBSD/OpenBSD/Alpine/Debian i386 suit much smaller/older machines.
- Internet access from the target for Arch (pacstrap), the kickstart
  family, NixOS, Slackware, and Ubuntu (ISO fetch) — packages come
  from mirrors.
- The install targets the first/only disk - except Fedora/Rocky/Alma/
  CentOS kickstarts, whose `clearpart --all` erases **all** disks. On multi-disk machines,
  probe first and check which disk the installer sees.

## Quick start

Extract the kit on the server, then:

```sh
tar xzf pxe-os-switch.tar.gz
cd pxe-os-switch

# 1. Probe — installer boots, disk untouched
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice

# 2. PXE-boot the target and confirm the installer comes up

# 3. Arm the real install — next PXE boot erases the disk
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice --install

# 4. PXE-boot the target again; it installs unattended and reboots

# 5. Find it in your router's DHCP leases and log in
ssh alice@<target-ip>
```

`--user NAME` and a password are required on every run — there is no
default user and no baked-in password or hash. Prefer the
`PXE_PASSWORD` environment variable over `--password`, which lands in
your shell history and the process list.

When the install completes, the installer phones home and the server
reverts to probe automatically (see How it works), so a PXE-first
target does not reinstall itself; PXE stays up, serving the probe
installer. Pass `--keep-installing` with `--install` to stay armed
instead, e.g. to install several machines one after another.
Alpine/Arch/NixOS/Slackware also keep a done-marker per MAC that boots the
local disk instead; delete it to reinstall.

## Setup variables

All options go to `./switch.sh <os> ...`. Nothing is baked in:
no default user, password, MAC, hostname (except OS name), or server IP.

| Variable | Values | Default | Meaning |
|---|---|---|---|
| `<os>` | `netbsd` `alpine` `debian` `ubuntu` `arch` `fedora` `proxmox` `rocky` `alma` `centos` `openbsd` `nixos` `slackware` `opensuse` `debian-kvm` `debian-lamp` `ubuntu-kvm` `ubuntu-lamp` | — (required) | Installer to serve |
| `--user NAME` | username | — (required) | Admin user created on the installed system (sudo/doas via wheel) |
| `--password PASS` | password | — (required*) | That user's password. Prefer `PXE_PASSWORD` env (below) |
| `PXE_PASSWORD` (env) | password | — (required*) | Same as `--password`, kept out of shell history: `sudo PXE_PASSWORD='...' ./switch.sh ...` |
| `--install` | flag | off (probe) | Off: installer boots, disk untouched. On: next PXE boot erases disk and installs unattended, then auto-reverts to probe on completion (unless `--keep-installing`) |
| `--keep-installing` | flag | off | With `--install`: do not arm the completion callback; PXE stays armed for install after the first machine finishes (multi-machine installs). Switch back to probe manually when done |
| `--arch` | `i386` \| `amd64` | per OS (see matrix) | Target CPU architecture; unsupported combos refuse |
| `--release X` | version | latest/current per OS | OS release to install (e.g. debian `12`, fedora `45`, nixos `26.11`, arch `latest`) |
| `--firmware` | `auto` \| `bios` \| `uefi` | `auto` | Boot firmware / GRUB mode; partition scheme follows (UEFI=GPT+ESP, BIOS=MBR). NetBSD/OpenBSD/i386: BIOS only. Ubuntu: auto only |
| `--hostname NAME` | DNS label | OS name (NetBSD: from DHCP) | Installed system hostname |
| `--ip A.B.C.D[/NN]` | IPv4 / CIDR | DHCP | Static IPv4 for installed system (default /24); IPv6 stays autoconf. Keep outside router DHCP pool or reserve it |
| `--gateway A.B.C.D` | IPv4 | detected default route | Gateway/DNS for static `--ip` installs |
| `--ssh-key FILE` | public key file | none | Key installed in admin user's `~/.ssh/authorized_keys` |
| `--ssh-password-auth` | `yes` \| `no` | `yes` | `no` = key-only SSH login (requires `--ssh-key`) |
| `--packages a,b` | comma list | none | Extra packages on top of minimal (names are per-OS: apt/dnf/apk/pacman/nixpkgs/pkgsrc/OpenBSD/Slackware/zypper/emerge) |
| `--timezone ZONE` | zoneinfo name | `Europe/London` | Installed system timezone |
| `--keymap MAP` | `gb` `us` `de` ... | `gb` | Console keyboard map (`gb` maps to `uk` on Arch/NixOS/NetBSD/OpenBSD/Slackware, `en-gb` on Proxmox) |
| `--locale LOC` | `en_GB.UTF-8` style | `en_GB.UTF-8` | Installed system locale (Alpine/NetBSD/OpenBSD: `LANG` only, limited) |
| `--domain NAME` | DNS domain | `lan` | DNS search domain / FQDN suffix (Proxmox FQDN, kickstart hostname FQDN) |
| `--swap SIZE\|none` | `512M` `2G` `none` | scaled to disk/RAM | Swap size override; `none`/`0` = no swap |
| `--filesystem FS` | `ext4` \| `xfs` \| `btrfs` | per OS (ext4) | Root filesystem. NetBSD/OpenBSD FFS/UFS only, Alpine/Ubuntu ext4 only, no btrfs on Rocky/CentOS/Alma<10 — refused there |
| `--disk NAME` | `sda` `nvme0n1` `vda` (NetBSD/OpenBSD: `wd0` `sd0`) | per OS (see below) | Disk to erase/install to. Kickstart OSes erase **all** disks unless `--disk` restricts them |
| `--mac AA:BB:CC:DD:EE:FF` | MAC address | none | Target MAC. Required for NetBSD/OpenBSD (their dnsmasq serves DHCP only to that machine); ignored by other OSes |
| `--server-ip A.B.C.D` | IPv4 | auto-detected | PXE server address (override detection, e.g. on a Pi) |
| `--interface NAME` | interface | auto-detected | PXE server network interface (e.g. `eth0`) |
| `PXE_IP` / `PXE_INTERFACE` (env) | IPv4 / interface | auto-detected | Env equivalents of `--server-ip` / `--interface` |

\* Password is required one way or the other: `--password` or `PXE_PASSWORD`.

Notes on the install options: `--packages` names are per-OS
(apt/dnf/apk/pacman/nixpkgs attr/pkgsrc/OpenBSD); NetBSD/OpenBSD/
Alpine/Proxmox install them non-fatally (warning only), the rest fail
the install on a bad name. `--domain` only changes search/FQDN when
given (default `lan` where it already applied). `--swap` is exact
MiB where the installer allows (Debian partman rounds to alignment;
Proxmox `lvm.swapsize` GiB float, btrfs via first-boot swapfile;
OpenBSD via a served autopartitioning template that replaces the
builtin layout; kickstarts via `--noswap` + %post swapfile).
`--filesystem btrfs` swapfiles use `btrfs filesystem mkswapfile`.
Alpine/NetBSD/OpenBSD locale is a `LANG` export only.

Disk defaults without `--disk`: Debian/Alpine `sda`, Ubuntu subiquity's
default disk, Arch/NixOS/Slackware first non-removable disk, NetBSD autodetect
(`sd0`/`wd0`/`ld0`), OpenBSD `sd0`, Proxmox candidate disk list. Fedora /
Rocky / Alma / CentOS kickstarts erase **every** disk unless `--disk`
restricts them to one — the switch warns when arming those without it.
On NVMe/virtio targets pass `--disk nvme0n1` / `--disk vda`.

`--release` accepts the versions each sub-kit supports, e.g. NetBSD
`11.1`/`10.1`, Debian `12`/`13` or `bookworm`/`trixie`, Ubuntu
`26.04`/`24.04`, Fedora `45`/`44`, Rocky/Alma `10`/`9`/`8`, CentOS
Stream `10`/`9`, Proxmox `9.3`/`9.2`, NixOS `26.11`/`26.05`/`unstable`,
Arch `latest`, Slackware `15.0`/`current`, openSUSE Leap
`16.1`/`16.0` or `tumbleweed`.

## Examples

Password SSH login is on by default; `--ssh-key FILE` is optional
(add `--ssh-password-auth no` for key-only). Probe mode is the default
(installer boots, disk untouched); add `--install` to erase and install.

```sh
# Alpine (amd64 latest; --arch i386 for old hardware)
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice --install

# Debian 12 i386 / 13 amd64
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch i386 --release 12 --install
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch amd64 --install

# Debian+KVM host template (amd64, VT-x/AMD-V; libvirt NAT autostart)
sudo PXE_PASSWORD='yourpass' ./switch.sh debian-kvm --user alice --install

# Debian+LAMP template (Apache/MariaDB/PHP; --arch i386 for Debian 12)
sudo PXE_PASSWORD='yourpass' ./switch.sh debian-lamp --user alice --install

# Ubuntu 26.04 amd64
sudo PXE_PASSWORD='yourpass' ./switch.sh ubuntu --user alice --arch amd64 --install

# Ubuntu+KVM host template (amd64, VT-x/AMD-V; libvirt NAT autostart)
sudo PXE_PASSWORD='yourpass' ./switch.sh ubuntu-kvm --user alice --install

# Ubuntu+LAMP template (Apache/MariaDB/PHP)
sudo PXE_PASSWORD='yourpass' ./switch.sh ubuntu-lamp --user alice --install

# Arch (latest)
sudo PXE_PASSWORD='yourpass' ./switch.sh arch --user alice --install

# Slackware 15.0 (amd64; --arch i386 for 32-bit i586)
sudo PXE_PASSWORD='yourpass' ./switch.sh slackware --user alice --install

# openSUSE Leap 16.1 (Agama; --release tumbleweed for rolling)
sudo PXE_PASSWORD='yourpass' ./switch.sh opensuse --user alice --install

# Fedora 45 / Rocky 10 / AlmaLinux 10 / CentOS Stream 10
sudo PXE_PASSWORD='yourpass' ./switch.sh fedora --user alice --install
sudo PXE_PASSWORD='yourpass' ./switch.sh rocky --user alice --install
sudo PXE_PASSWORD='yourpass' ./switch.sh alma --user alice --release 9 --install
sudo PXE_PASSWORD='yourpass' ./switch.sh centos --user alice --install

# NetBSD 11.1 (needs target MAC; --arch amd64 for 64-bit)
sudo PXE_PASSWORD='yourpass' ./switch.sh netbsd --user alice --mac aa:bb:cc:dd:ee:ff --install

# OpenBSD 8.0 (needs target MAC)
sudo PXE_PASSWORD='yourpass' ./switch.sh openbsd --user alice --mac aa:bb:cc:dd:ee:ff --install


# NixOS 26.11 (then run the curl command it prints on the target)
sudo PXE_PASSWORD='yourpass' ./switch.sh nixos --user alice --install

# Proxmox VE 9.3 (password becomes root password too)
sudo PXE_PASSWORD='yourpass' ./switch.sh proxmox --user alice --install

# NVMe/virtio target disk (kickstart OSes: also restricts the erase to it)
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch amd64 --disk nvme0n1 --install
sudo PXE_PASSWORD='yourpass' ./switch.sh fedora --user alice --disk vda --install

# With SSH key, hostname, UEFI forced
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch amd64 \
  --ssh-key ~/.ssh/id_ed25519.pub --hostname myhost --firmware uefi --install

# Extra packages, timezone/keymap/locale/domain, swap, filesystem
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch amd64 \
  --packages htop,curl --timezone America/New_York --keymap us \
  --locale en_US.UTF-8 --domain home.example --swap 2G --filesystem xfs --install
sudo PXE_PASSWORD='yourpass' ./switch.sh arch --user alice --packages htop,git --swap none --filesystem btrfs --install

# Static IPv4 (default /24; gateway/DNS auto-detected, --gateway to override)
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice --ip 192.168.1.50 --install
sudo PXE_PASSWORD='yourpass' ./switch.sh arch --user alice --ip 192.168.1.50/24 --install
```

After installing, find the target in your router's DHCP leases and
`ssh alice@<target-ip>`. By default the server reverts to probe by
itself once the installer reports completion, with PXE staying up
serving the probe installer; with `--keep-installing` it stays armed
until you switch back to probe manually.

## How it works

1. `switch.sh` validates the option combination, generates the
   password hash (bcrypt for NetBSD/OpenBSD, SHA512-crypt for Linux),
   disables every other OS's dnsmasq/nginx/watcher config, and runs
   the chosen OS's `setup-server.sh`.
2. The setup renders that OS's dnsmasq config, iPXE boot script, and
   unattended-install answers (preseed / kickstart / autoinstall /
   answer file / install script) with your user, hash, hostname, and
   network choices, and serves them via TFTP + HTTP (port 8080;
   OpenBSD uses port 80 because its autoinstall hardcodes it).
3. The target PXE-boots. For the sixteen proxyDHCP OSes, dnsmasq matches
   the client architecture and chainloads iPXE — `undionly.kpxe` for
   BIOS, `ipxe.efi` for UEFI — and iPXE fetches the installer kernel
   and answers over HTTP. For NetBSD/OpenBSD, dnsmasq answers DHCP
   only for the `--mac` target and serves `pxeboot` plus the install
   kernel/ramdisk over TFTP.
4. In probe mode the answers tell the installer to stop short of
   touching the disk. With `--install`, the same boot partitions,
   installs, and reboots into the new system.
5. By default `--install` also arms a completion callback: at the end
   of the install the installer requests
   `http://<server>:8080/pxe-done/<token>` (OpenBSD: port 80), where
   `<token>` is a one-off token generated at switch time.
   `pxe-probe-watcher` sees the request in the HTTP log and re-runs
   the same OS setup in probe mode with the parameters saved at
   switch time (state file `/etc/pxe-os-switch/state`, mode `0600`,
   holding the password hash, never the plaintext; probe mode redacts
   the hash in the served configs), then disarms itself. PXE stays
   up, now serving the probe installer — the next PXE boot leaves the
   disk untouched. Proxmox is the exception in timing: it phones
   home on first boot of the installed system, not from the
   installer. `--keep-installing` opts out of all of this: no
   callback is armed and PXE stays armed for the next machine. If
   the callback never arrives (installer died, network dropped),
   PXE likewise stays armed — switch back to probe manually
   (re-run without `--install`) once you have checked the target.

`--firmware bios|uefi` forces the mode: it restricts the PXE chainload
to that firmware and picks the matching GRUB and partition scheme.
`auto` (default) serves both chainloads and lets the installer detect
how it was booted. NetBSD, OpenBSD, and all i386 builds are BIOS-only;
Ubuntu refuses an explicit mode because subiquity auto-detects — boot
the target in the mode you want and leave `auto`.

## What every install lands with

- **Minimal packages.** Base/core only, no desktop or extra groups:
  NetBSD sets `base etc kern-GENERIC modules`; OpenBSD `base man`;
  Debian no tasksel, `openssh-server` + `sudo` only; Ubuntu
  `openssh-server` only; Arch pacstrap `base linux linux-firmware
  grub dhcpcd openssh sudo`; Fedora/Rocky/Alma/CentOS kickstart
  `@core` + `openssh-server` + `sudo`; Alpine base sys install +
  openssh; NixOS base config + openssh, no extra packages; Slackware
  curated `a/` base + `ap/` sudo/slackpkg + `n/` networking/openssh.
  Proxmox VE is the exception — a full hypervisor stack by design.
  `debian-kvm`/`ubuntu-kvm` are Debian/Ubuntu minimal plus the KVM
  host packages (`qemu-system-x86 qemu-utils libvirt-daemon-system
  libvirt-clients bridge-utils virtinst cpu-checker`) and
  `debian-lamp`/`ubuntu-lamp` are Debian/Ubuntu minimal plus
  `apache2 mariadb-server php php-mysql libapache2-mod-php`;
  `--packages` appends on top of any template.
- **SSH access.** sshd installed and enabled at boot, password login
  for the admin user (plus your key if `--ssh-key` given), sudo/doas
  via the wheel group, and ssh explicitly allowed where a firewall is
  configured (RHEL family).
- **Networking enabled.** Interface up automatically at boot, DHCPv4 +
  IPv6 autoconfig (SLAAC/DHCPv6), DNS from DHCP — dhcpcd on
  NetBSD/Arch/NixOS, `hostname.<if>` dhcp+autoconf on OpenBSD, ifupdown
  on Alpine/Debian, netplan/networkd on Ubuntu, NetworkManager on
  Fedora/Rocky/Alma/CentOS, rc.inet1/dhcpcd on Slackware.
  `--ip` swaps DHCPv4 for a static address
  (gateway/DNS from the detected route); IPv6 stays autoconf.
- **Hostname and timezone.** OS name by default (`--hostname` to
  override; NetBSD defaults to none and takes it from DHCP; Proxmox
  gets `<name>.lan`), Europe/London timezone, GB keymap/locale where
  the installer supports it. All overridable: `--hostname`,
  `--domain`, `--timezone`, `--keymap`, `--locale`; plus
  `--packages`, `--swap`, `--filesystem` (see Setup variables).

## UEFI VMs

UEFI targets never get pxelinux.0 (BIOS-only). dnsmasq matches the
client architecture and serves `ipxe.efi` (x86_64 EFI) for UEFI PXE,
`undionly.kpxe` for BIOS PXE; iPXE then loads the installer kernel over
HTTP. The installed system gets GRUB EFI (with the distro's
shimx64.efi where it ships one). Note the served `ipxe.efi` is unsigned,
so disable Secure Boot in the VM firmware (or supply a signed
iPXE/shim build) — installed-system Secure Boot is separate and handled
by the distro's shim.

## Security

- **LAN only.** Server and target must be on the same subnet, and the
  HTTP port (8080, or 80 for OpenBSD) must not be exposed beyond the
  LAN: preseeds/answers/kickstarts contain your password hash over
  plain HTTP, as does the SSH public key if you pass one.
- **No baked-in credentials.** The password is required on every run
  and hashed at switch time; the plaintext is not stored in the kit.
  Prefer `PXE_PASSWORD` over `--password` (shell history, process
  list), and treat any password you paste into a chat or ticket as
  burned.
- **Key-only SSH** is available with `--ssh-key FILE
  --ssh-password-auth no`; the switch refuses `no` without a key so
  you cannot lock yourself out.
- **Probe mode redacts the hash.** Served install configs contain a
  locked placeholder instead of your password hash until you arm
  `--install`; hash-bearing files are `0640 root:<nginx-user>` on the
  server and the HTTP docroot is `0750`, so other local users cannot
  read them. TFTP boot files stay world-readable (dnsmasq drops
  privileges) and contain no secrets.
- **Download checksums** are verified where upstream publishes them:
  Alpine tarball, NetBSD sets, OpenBSD sets, Arch airootfs (CMS),
  Debian netboot files, Fedora/Rocky/Alma/CentOS pxeboot files
  (`.treeinfo` sha256), NixOS images (GitHub release asset digest),
  Proxmox ISO (`SHA256SUMS`), Slackware kernel/initrd/packages
  (`CHECKSUMS.md5`, GPG-verified on the server). TLS-only: iPXE binaries (no published
  hashes) and Ubuntu's loose netboot kernel/initrd (no published sums
  for those files; the ISO it points at is checked against the
  release `SHA256SUMS`).
- **Probe before install.** `--install` arms an unattended disk erase
  for whatever PXE-boots next (any machine, for the proxyDHCP OSes).
  Arm it only when the intended target is about to boot.
- **Completion token.** The auto-revert token travels in the served
  install config and the callback URL, both plain HTTP on the LAN.
  Anyone on the LAN who learns it can request the callback URL early
  and revert the server to probe before the install finishes — a
  denial of service only: it cannot arm an install, change the
  parameters, or touch any disk. The saved state used for the revert
  is `/etc/pxe-os-switch/state` (mode `0600`) and holds the password
  hash, not the plaintext; the probe configs it renders redact the
  hash again.

## Per-OS notes

- **NetBSD / OpenBSD** — need `--mac`; BIOS only. Their dnsmasq is a
  full DHCP server for that one MAC, so the router can race it (see
  Troubleshooting). NetBSD base has no sudo/doas: the admin user is in
  wheel and root shares the password, so `su -` works. OpenBSD serves
  HTTP on port 80 and root SSH login is off.
- **Alpine** — amd64 tracks latest; i386 defaults to 3.18.12 because
  Alpine ≥ 3.19 i386 needs SSE2. 3.18 is end-of-life: LAN only, don't
  expose it.
- **Debian** — 12 bookworm is the last i386 installer (13 dropped it);
  bookworm i386 has no SSE2 requirement, so it runs on very old CPUs.
- **Ubuntu** — amd64 only, 2 GB+ RAM, fetches its ISO. `--firmware`
  must stay `auto`; boot the target in the mode you want.
- **Arch** — rolling latest; pacstrap needs target internet and 2 GB+
  RAM. A done-marker stops reinstall loops.
- **Fedora / Rocky / Alma / CentOS** — Anaconda kickstart, `@core`,
  SELinux enforcing, root locked, admin in wheel. Rocky 10 and CentOS
  Stream 10 need x86-64-v3; Alma's standard build does not. Use
  `--release 9` for pre-v3 hardware.
- **Debian+KVM** (`debian-kvm`) — a template on the Debian sub-kit,
  not a separate installer: Debian 13 minimal + KVM/libvirt host
  packages, admin user in `libvirt` + `kvm` groups, `libvirtd`
  enabled, default NAT network autostart. amd64 only; the target CPU
  needs VT-x/AMD-V enabled in firmware (verify with `kvm-ok` after
  install). Nested virtualization and IOMMU are not enabled by
  default. Hostname defaults to `debian-kvm`. All other options
  (`--disk`, `--ip`, `--ssh-key`, `--swap`, `--filesystem`, ...) work
  as for Debian.
- **Debian+LAMP** (`debian-lamp`) — a template on the Debian sub-kit,
  not a separate installer: Debian minimal + `apache2`,
  `mariadb-server`, `php`, `php-mysql`, `libapache2-mod-php`
  (mod_php; PHP 8.4 on Debian 13 amd64, 8.2 on Debian 12 i386 — both
  arches work, amd64 is the default). `apache2` and `mariadb` are
  enabled at boot; web root is `/var/www/html` with the default page,
  so `http://<target-ip>/` answers after install. No firewall is
  configured: Apache listens on port 80, while MariaDB binds
  localhost only by default (3306 is not exposed to the LAN). Run
  `mariadb-secure-installation` after first boot. Hostname defaults
  to `debian-lamp`. All other options work as for Debian.
- **Ubuntu+KVM** (`ubuntu-kvm`) — a template on the Ubuntu sub-kit:
  Ubuntu 26.04 minimal + KVM/libvirt host packages, admin user in
  `libvirt` + `kvm` groups, `libvirtd` enabled, default NAT network
  autostart. amd64 only (as Ubuntu); target needs VT-x/AMD-V in
  firmware (verify with `kvm-ok`). Nested virtualization and IOMMU
  not enabled by default. Hostname defaults to `ubuntu-kvm`.
  `--firmware` must stay `auto`, as for Ubuntu.
- **Ubuntu+LAMP** (`ubuntu-lamp`) — a template on the Ubuntu sub-kit:
  Ubuntu minimal + `apache2`, `mariadb-server`, `php`, `php-mysql`,
  `libapache2-mod-php` (mod_php; PHP 8.5 on Ubuntu 26.04).
  `apache2`/`mariadb` enabled at boot, web root `/var/www/html`, no
  firewall configured, MariaDB localhost-only by default. Run
  `mariadb-secure-installation` after first boot. Hostname defaults
  to `ubuntu-lamp`. All other options work as for Ubuntu.
- **Proxmox VE** — the password becomes the **root** password (web UI
  on :8006 and SSH); `--user` is also created with sudo. The installer
  writes its DHCP lease out as static management config on `vmbr0`
  instead of running DHCP, so reserve the address on your router.
  Static `--ip` mode is IPv4-only on the host. ISO prep needs amd64
  (see Requirements). Its completion callback fires on first boot of
  the installed system rather than from the installer, so keep PXE
  after the disk in the boot order until that first boot has
  happened, or the target PXE-boots the still-armed installer again
  (with `--keep-installing`, switch back to probe manually as usual).
- **Slackware** — 15.0 stable (or `--release current`); scripted
  installpkg install from the official mirror, no dialog setup.
  i386 is i586 (no SSE2), BIOS only; amd64 BIOS/UEFI with GRUB.
  Packages are the release tree — `slackpkg upgrade-all` after
  first boot for patches. Done-marker stops reinstall loops.
- **openSUSE** — Leap 16.1 default (16.0 and `tumbleweed` also work),
  Agama installer: setup downloads the ~750 MB Agama ISO, verifies its
  published sha256, extracts kernel/initrd/squashfs and serves them over
  HTTP; unattended via JSON profile (`inst.auto=`). Leap <16 used
  YaST/AutoYaST and is refused. Minimal = `minimal_base` pattern +
  openssh-server/sudo, ext4 root by default (openSUSE's own default is
  btrfs; `--filesystem btrfs` for that), root locked, admin in wheel.
  Probe boots interactive Agama (web UI on the target's IP).
- **NixOS** — there is no official netboot tarball, so the kit uses
  the nix-community netboot images (the same ones netboot.xyz uses).
  The live environment has no auto-run hook: after PXE boot, run the
  one command the switch prints on the target console:
  `curl http://<server-ip>:8080/install.sh | sudo bash`. Probe mode's
  script refuses to install.

Per-OS details and caveats live in each subfolder's `README.md`
(NetBSD also has `INSTRUCTIONS.md`).

## Troubleshooting

**Target gets an address but no boot file (NetBSD/OpenBSD).** Your
router's DHCP answered before the kit's dnsmasq, and its offer has no
PXE information. Fix by telling the router to ignore the target's MAC
so only the kit answers it. On OpenWrt:

```sh
uci add dhcp host
uci set dhcp.@host[-1].mac='aa:bb:cc:dd:ee:ff'
uci set dhcp.@host[-1].ignore='1'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

Also check the router isn't serving PXE boot options of its own, which
would fight the kit for every OS.

**UEFI target refuses to boot / security violation.** The served
`ipxe.efi` is unsigned. Disable Secure Boot in the target/VM firmware
for the install; the installed system's shim handles Secure Boot
afterwards where the distro ships one.

**Machine reinstalls itself.** `--install` is still armed and the
target is PXE-first — the completion callback never arrived, or you
used `--keep-installing`. Re-run the switch without `--install`
(probe) to revert manually, or remove PXE from the boot order.
Alpine/Arch/NixOS/Slackware done-markers already boot the local disk for known
MACs; delete `/srv/<os>-pxe/www/done/<mac>` on the server to
reinstall those.

**Install finished but PXE did not revert to probe.** The callback
failed or never fired, so the server is still armed. Check the
watcher on the server with `journalctl -u pxe-probe-watcher`, confirm
the target actually completed and could reach the server's HTTP port
(8080; 80 for OpenBSD) at the end of the install, and revert manually
by re-running the switch without `--install` (same OS and options).
For Proxmox, remember the callback fires on first boot of the
installed system, not at the end of the installer.

**Wrong server IP/interface detected.** Multi-homed servers and VPN
default routes can fool auto-detection. Check the line the switch
prints (`PXE server: <ip> on <iface>`) and override with
`--server-ip A.B.C.D --interface eth0` (or `PXE_IP` / `PXE_INTERFACE`).

**Installer dies or hangs early.** Usually RAM: Ubuntu/Arch/Anaconda/
NixOS installers want 2 GB+, Proxmox 4 GB+. On old hardware prefer
NetBSD, OpenBSD, Alpine i386, or Debian 12 i386. Also confirm the
target can reach the internet for mirror-based installs.

**Can't find the installed machine.** Check the router's DHCP lease
list for the hostname (OS name or your `--hostname`). With `--ip`,
SSH to that address — and make sure it's outside the router's DHCP
pool or reserved there, or another machine may hold the same address.

## Development

```sh
./tests/run.sh
```

No sudo, no network, and no setup is run for real. The tests check
shell syntax (`bash -n` / `sh -n` on scripts and templates), ShellCheck
at warning level when installed, `switch.sh` refusal cases (unknown OS,
missing `--user`/password, bad hostname/`--ip`, key-only SSH without a
key, unsupported arch/firmware combos, NetBSD/OpenBSD without `--mac`,
`--keep-installing` accepted), a simulated completion callback
(wrong token ignored, correct token triggers the revert; the revert
re-runs the setup in probe mode with the saved parameters and removes
the token/state),
that every template placeholder is substituted by its setup script,
that README examples/options match `switch.sh`, and that no personal
or machine-specific values are baked into the kit.

GitHub Actions (`.github/workflows/test.yml`) runs the same script on
every push and pull request, with ShellCheck installed, and uploads a
tarball of the kit as a build artifact.

## Repository layout

```text
pxe-os-switch/
├── switch.sh            # entry point: validate, hash, disable others, dispatch
├── pxe-probe-watcher.sh # watches for the install-complete callback
├── pxe-revert-probe.sh  # re-runs the armed OS setup in probe mode, disarms
├── README.md            # this file
├── tests/run.sh         # local + CI tests (no sudo, no network)
├── .github/workflows/   # GitHub Actions: run tests, upload tarball
├── netbsd/              # one folder per OS, each with:
├── alpine/              #   README.md       per-OS notes and caveats
├── debian/              #   config.env      defaults (release, timezone, ...)
│                        #   (debian-kvm/debian-lamp templates reuse this folder)
├── ubuntu/              #   setup-server.sh renders + installs server config
│                        #   (ubuntu-kvm/ubuntu-lamp templates reuse this folder)
├── arch/                #   templates/      dnsmasq / iPXE / answer templates
├── fedora/              #   *-pxe-watcher.sh (some OSes) install-state watcher
├── proxmox/
├── rocky/
├── alma/
├── centos/
├── openbsd/
├── nixos/
├── slackware/
└── opensuse/
```

Each sub-kit's `setup-server.sh` can also be run directly, but
`switch.sh` is the supported interface: it validates option
combinations, generates hashes, and makes sure only one OS is armed
at a time.
