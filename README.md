# PXE OS switch

One Debian PXE server , twelve installers. Switching
disables the other OSes' dnsmasq/nginx/watcher config and runs the chosen
setup. Default is probe mode (installer boots, disk untouched);
`--install` makes the next PXE boot erase and install.

```sh
sudo ./switch.sh netbsd  --user alice [--arch i386|amd64]       [--release X] [--install]
sudo ./switch.sh alpine  --user alice [--arch amd64|i386] [--release X] [--install]
sudo ./switch.sh debian  --user alice [--arch i386|amd64] [--release X] [--install]
sudo ./switch.sh ubuntu  --user alice [--arch amd64]      [--release X] [--install]
sudo ./switch.sh arch    --user alice [--arch amd64]         [--release X] [--install]
sudo ./switch.sh fedora  --user alice [--arch amd64]      [--release X] [--install]
sudo ./switch.sh proxmox --user alice [--arch amd64]      [--release X] [--install]
sudo ./switch.sh rocky   [--arch amd64]         [--release X] [--install]
sudo ./switch.sh alma    [--arch amd64]         [--release X] [--install]
sudo ./switch.sh centos  [--arch amd64]         [--release X] [--install]
sudo ./switch.sh openbsd --user alice [--arch amd64|i386] [--release X] --mac aa:bb:cc:dd:ee:ff [--install]
sudo ./switch.sh nixos   --user alice [--arch amd64]      [--release X] [--install]
```

`--user NAME` and a password (`--password PASS` or the `PXE_PASSWORD`
environment variable) are **required** — there is no default user and no
baked-in password/hash anywhere in the kit.

| OS | i386 | amd64 | Method |
|---|---|---|---|
| NetBSD | 11.1 | 11.1 | pxeboot + TFTP kernel, sysinst shell script |
| Alpine | 3.18.12 (EOL) | 3.25.1 (latest) | iPXE + answer file, GRUB |
| Debian | 12 bookworm | 13 trixie | iPXE + preseed |
| Ubuntu | dropped after 18.04 | 24.04 LTS | iPXE + autoinstall |
| Arch | dropped 2017 | latest (rolling) | iPXE + archiso script |
| Fedora | dropped after 30 | 45 | iPXE + kickstart |
| Proxmox VE | — | 9.3 | iPXE + answer.toml (auto-install) |
| Rocky | dropped | 10 (9/8 avail.) | iPXE + kickstart |
| AlmaLinux | dropped | 10 (9/8 avail.) | iPXE + kickstart |
| CentOS Stream | dropped | 10 (9 avail.) | iPXE + kickstart |
| OpenBSD | 8.0 | 8.0 | pxeboot + autoinstall (needs --mac, BIOS) |
| NixOS | dropped | 26.11 | iPXE + netboot script |

i386 builds suit old 32-bit hardware; amd64 needs a 64-bit CPU.
Debian 12 i386 has no SSE2 requirement. Alpine current needs SSE2, hence 3.18 (end-of-life, LAN
only). Ubuntu's installer needs 2 GB+ RAM and fetches its ISO.

Every install is **minimal packages with SSH access**: base/core system
only (no desktop, no tasksel/extra groups), plus openssh server enabled
at boot with password login for the admin user, sudo/doas, and a DHCP
client. Per OS: NetBSD sets base/etc/kern/modules; OpenBSD base+man;
Debian no tasksel, openssh-server+sudo only; Ubuntu openssh-server only;
Arch pacstrap base+kernel+firmware+grub+dhcpcd+openssh+sudo; Fedora/
Rocky/Alma/CentOS kickstart @core+openssh-server+sudo, firewall ssh-only;
Alpine base sys install + openssh, no NTP daemon; NixOS base config +
openssh, no extra packages. Proxmox VE is the exception: it installs the
full hypervisor stack by design. Where a firewall is configured
(RHEL family), ssh is explicitly allowed.

Every install lands the same: the `--user` admin account with the
password you gave, **networking enabled at boot** (interface up
automatically, DHCP IPv4 + IPv6 autoconfig SLAAC/DHCPv6, DNS from DHCP,
no manual steps — dhcpcd on NetBSD/Arch/NixOS, hostname.if dhcp+autoconf
on OpenBSD, ifupdown networking service on Alpine/Debian, netplan/
networkd on Ubuntu, NetworkManager on Fedora/Rocky/Alma/CentOS),
sshd on, Europe/London. Default is DHCP — find the machine in your
router's lease list to SSH in — or pass `--ip A.B.C.D[/NN]` for a static
IPv4 (see below). (The
NetBSD kit's dnsmasq still hands the target a fixed lease *during* PXE
install; that's install-time addressing only.) For an amd64 target that
matches its NIC.

Prefer `PXE_PASSWORD` over `--password`: a command-line password ends up
in your shell history and the process list. Example:

```sh
sudo PXE_PASSWORD='s3cret' ./switch.sh netbsd --user alice --install
```

`--release` picks the version (defaults in the table): NetBSD `11.1`/`10.1`,
Alpine `3.25.1` amd64 / `3.18.12` i386 (newer i386 needs SSE2, target can't), Debian `12`/`13` or
`bookworm`/`trixie`, Ubuntu `24.04`/`22.04`, Fedora `45`/`44`, Arch `latest`, Proxmox `9.3`/`9.2`, OpenBSD `8.0`, NixOS `26.11`/`26.05`/`unstable`.

`--firmware auto|bios|uefi` (default `auto`) forces the boot mode;
GRUB is the bootloader either way and the partition scheme follows
firmware (UEFI->GPT+ESP, BIOS->MBR/dos or the kit's existing BIOS
layout). Forcing a mode also restricts PXE chainload to that mode, so
boot the target accordingly. Support:

| OS | bios | uefi | auto |
|---|---|---|---|
| NetBSD i386/amd64 | yes (only mode) | refused | BIOS |
| OpenBSD i386/amd64 | yes (only mode) | refused | BIOS |
| Alpine i386 | yes (only mode) | refused | BIOS, grub/dos |
| Alpine amd64 | grub + dos | grub-efi + gpt | grub + dos (as before) |
| Debian i386 | grub-pc + msdos | refused | BIOS |
| Debian amd64 | grub-pc + msdos | grub-efi + gpt + ESP | installer detects |
| Ubuntu amd64 | refused* | refused* | subiquity detects |
| Arch amd64 | grub i386-pc, GPT+bios_grub | grub x86_64-efi, GPT+ESP | detects, GPT |
| NixOS amd64 | GRUB, GPT+bios_grub | GRUB, GPT+ESP | detects, GPT |
| Fedora amd64 | GRUB, MBR | GRUB, GPT+ESP | autopart follows boot mode |
| Proxmox VE amd64 | GRUB, MBR | GRUB, GPT+ESP | installer detects |
| Rocky amd64 | GRUB, MBR | GRUB, GPT+ESP | autopart follows boot mode |
| AlmaLinux amd64 | GRUB, MBR | GRUB, GPT+ESP | autopart follows boot mode |
| CentOS Stream amd64 | GRUB, MBR | GRUB, GPT+ESP | autopart follows boot mode |
| OpenBSD | 8.0 | 8.0 | pxeboot + autoinstall (needs --mac, BIOS) |
| NixOS | dropped | 26.11 | iPXE + netboot script |

*Ubuntu: subiquity autoinstall cannot force firmware mode — boot the
target in the mode you want and leave `--firmware auto`.

Server IP/interface auto-detect from the default route; override with
`--server-ip A.B.C.D --interface eth0` (gateway likewise `--gateway`).

`--hostname NAME` sets the installed hostname on every OS (DNS label:
lowercase/digits/hyphens, max 63). Default is the OS name, except NetBSD
where the default is none (DHCP provides it). Proxmox gets `<name>.lan`.
`--ip A.B.C.D[/NN]` gives the installed system a static IPv4 address
(default prefix /24; gateway/DNS = detected gateway or `--gateway`).
IPv6 stays autoconf/DHCPv6 (except Proxmox static mode, IPv4-only host
config). **The address must be outside your router's DHCP pool or
reserved there**, or another machine may be leased the same address.
Install-time PXE addressing is unchanged.

`--ssh-key FILE` installs that public key in the admin user's
`~/.ssh/authorized_keys` (0700/0600, correct owner) on every OS, via each
installer's native mechanism where one exists (kickstart `sshkey`,
autoinstall `authorized-keys`, OpenBSD `Public ssh key for user`, NixOS
`authorizedKeys.keys`) and a post-install write elsewhere.
`--ssh-password-auth no` additionally disables SSH password login
(key-only); it requires `--ssh-key` so you cannot lock yourself out.
Default is password auth on, key optional. The public key is not secret,
but it is served to the target over plain HTTP like the rest of the
install config — LAN only, as with everything here.


NetBSD and OpenBSD need the target's MAC (their dnsmasq serves DHCP
only to that machine): `--mac aa:bb:cc:dd:ee:ff`. The other OSes use proxyDHCP and
install on whatever PXE-boots, no MAC needed.

Probe first after every switch, then re-run with `--install`. 
Proxmox is the exception to the paragraph above: root is the admin
(the password you gave is the root password; `--user` is created too,
with sudo), and the installer writes the DHCP lease out as static
management config instead of running DHCP. See proxmox/README.md.

Per-OS details and caveats: each subfolder's README.md
(netbsd also has INSTRUCTIONS.md). Only the NetBSD i386 path is proven on
hardware; NetBSD amd64 uses the same BIOS pxeboot (shipped in the amd64
release tree) with amd64 kernel/sets, render-checked only; the rest are syntax/render-checked, not hardware-tested.

## Setup variables

All options go to `./switch.sh <os> ...`. Nothing is baked in:
no default user, password, MAC, hostname (except OS name), or server IP.

| Variable | Values | Default | Meaning |
|---|---|---|---|
| `<os>` | `netbsd` `alpine` `debian` `ubuntu` `arch` `fedora` `proxmox` `rocky` `alma` `centos` `openbsd` `nixos` | — (required) | Installer to serve |
| `--user NAME` | username | — (required) | Admin user created on the installed system (sudo/doas via wheel) |
| `--password PASS` | password | — (required*) | That user's password. Prefer `PXE_PASSWORD` env (below) |
| `PXE_PASSWORD` (env) | password | — (required*) | Same as `--password`, kept out of shell history: `sudo PXE_PASSWORD='...' ./switch.sh ...` |
| `--install` | flag | off (probe) | Off: installer boots, disk untouched. On: next PXE boot erases disk and installs unattended |
| `--arch` | `i386` \| `amd64` | per OS (see matrix) | Target CPU architecture; unsupported combos refuse |
| `--release X` | version | latest/current per OS | OS release to install (e.g. debian `12`, fedora `45`, nixos `26.11`, arch `latest`) |
| `--firmware` | `auto` \| `bios` \| `uefi` | `auto` | Boot firmware / GRUB mode; partition scheme follows (UEFI=GPT+ESP, BIOS=MBR). NetBSD/OpenBSD/i386: BIOS only. Ubuntu: auto only |
| `--hostname NAME` | DNS label | OS name (NetBSD: from DHCP) | Installed system hostname |
| `--ip A.B.C.D[/NN]` | IPv4 / CIDR | DHCP | Static IPv4 for installed system (default /24); IPv6 stays autoconf. Keep outside router DHCP pool or reserve it |
| `--gateway A.B.C.D` | IPv4 | detected default route | Gateway/DNS for static `--ip` installs |
| `--ssh-key FILE` | public key file | none | Key installed in admin user's `~/.ssh/authorized_keys` |
| `--ssh-password-auth` | `yes` \| `no` | `yes` | `no` = key-only SSH login (requires `--ssh-key`) |
| `--mac AA:BB:CC:DD:EE:FF` | MAC address | none | Target MAC. Required for NetBSD/OpenBSD (their dnsmasq serves DHCP only to that machine); ignored by other OSes |
| `--server-ip A.B.C.D` | IPv4 | auto-detected | PXE server address (override detection, e.g. on a Pi) |
| `--interface NAME` | interface | auto-detected | PXE server network interface (e.g. `eth0`) |
| `PXE_IP` / `PXE_INTERFACE` (env) | IPv4 / interface | auto-detected | Env equivalents of `--server-ip` / `--interface` |

\* Password is required one way or the other: `--password` or `PXE_PASSWORD`.

## UEFI VMs

UEFI targets never get pxelinux.0 (BIOS-only). dnsmasq matches the
client architecture and serves `ipxe.efi` (x86_64 EFI) for UEFI PXE,
`undionly.kpxe` for BIOS PXE; iPXE then loads the installer kernel over
HTTP. The installed system gets GRUB EFI (with the distro's
shimx64.efi where it ships one). Note the served `ipxe.efi` is unsigned,
so disable Secure Boot in the VM firmware (or supply a signed
iPXE/shim build) - installed-system Secure Boot is separate and handled
by the distro's shim.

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

# Ubuntu 24.04 amd64
sudo PXE_PASSWORD='yourpass' ./switch.sh ubuntu --user alice --arch amd64 --install

# Arch (latest)
sudo PXE_PASSWORD='yourpass' ./switch.sh arch --user alice --install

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

# With SSH key, hostname, UEFI forced
sudo PXE_PASSWORD='yourpass' ./switch.sh debian --user alice --arch amd64 \
  --ssh-key ~/.ssh/id_ed25519.pub --hostname myhost --firmware uefi --install

# Static IPv4 (default /24; gateway/DNS auto-detected, --gateway to override)
sudo PXE_PASSWORD='yourpass' ./switch.sh alpine --user alice --ip 192.168.1.50 --install
sudo PXE_PASSWORD='yourpass' ./switch.sh arch --user alice --ip 192.168.1.50/24 --install
```

After installing, find the target in your router's DHCP leases and
`ssh alice@<target-ip>`.

LAN only: PXE relies on DHCP broadcasts, so server and target must be
on the same subnet. Do not expose port 8080 (80 for OpenBSD) beyond the LAN - the
preseed/answers contain the password hash over plain HTTP.
