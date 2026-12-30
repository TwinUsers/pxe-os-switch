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
sudo ./switch.sh arch    [--arch amd64]         [--release X] [--install]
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
sshd on, Europe/London. No static IP anywhere on the installed
system — find the machine in your router's lease list to SSH in. (The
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

LAN only: PXE relies on DHCP broadcasts, so server and target must be
on the same subnet. Do not expose port 8080 (80 for OpenBSD) beyond the LAN - the
preseed/answers contain the password hash over plain HTTP.
