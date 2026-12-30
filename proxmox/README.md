# Proxmox VE PXE install

Proxmox VE automated installation over PXE. dnsmasq proxyDHCP + TFTP
(router stays DHCP server), iPXE loads the installer kernel/initrd plus
the prepared ISO over HTTP on port 8080, the installer fetches
`answer.toml` from this server and installs unattended.

```sh
sudo ../switch.sh proxmox --user alice              # PVE 9.3, probe
sudo ../switch.sh proxmox --user alice --release 9.2 # older release
sudo ../switch.sh proxmox --user alice --install    # unattended, erases disk
sudo ../switch.sh proxmox --user alice --install --ip 192.168.1.50/24  # static IPv4
```

- amd64 only: Proxmox VE has no 32-bit x86 build, `--arch i386` refuses.
  (An official ARM64 ISO exists since 9.x, but this kit does not wire it
  up — `--arch` only knows i386/amd64.)
- `ALLOW_INSTALL=0` (default): interactive installer, no
  `proxmox-start-auto-installer` kernel arg, disk untouched. The
  served `answer.toml`/`first-boot.sh` carry a redacted `!`
  password hash (locked) in probe mode; the real hash is served
  only with `--install` (answer validation is likewise skipped in
  probe mode).
- `ALLOW_INSTALL=1`: automated install from `answer.toml`, ext4 on
  the disk-list: exactly `["<disk>"]` with `--disk sda`/`nvme0n1`/
  `vda` via switch.sh, else the candidate list
  (`sda`/`nvme0n1`/`vda`/`sdb`/`nvme1n1`, first usable wins —
  multi-disk target: probe first and check), then reboot. PXE
  keeps serving until you switch back to probe; keep PXE after
  the disk in the boot order or a PXE-first target reinstalls itself.

## How the PXE files are made

`proxmox-auto-install-assistant prepare-iso --pxe` (PVE 9.2+) splits the
stock ISO into `vmlinuz` + `initrd.img` + a prepared ISO that fetches
the answer file from `http://<server>:8080/answer.toml`. iPXE loads the
ISO as a second initrd named `proxmox.iso`. Prepared files are cached
under `/srv/proxmox-pxe/cache/prepared-<release>-<server-ip>/` (the
answer URL is baked in, so a server IP change reprepares).

The downloaded ISO (fresh or cached) is SHA256-verified against
the `SHA256SUMS` file Proxmox publishes beside the ISOs before it
is prepared; a mismatch is fatal. Prepared-file cache hits skip
the ISO entirely, so files copied in by hand for the ARM-server
route below are not checksum-verified - verify the ISO on the
machine that prepares them.

The assistant is an **amd64-only** Debian package from the Proxmox
repository. On an amd64 Debian server, setup adds the
`pve-no-subscription` repo (trixie for PVE 9, bookworm for PVE 8) and
installs it. On an ARM server (Raspberry Pi) it cannot run: prepare the
files on an amd64 Debian machine and copy `vmlinuz`, `initrd.img` and
the prepared ISO (renamed `proxmox.iso`) into the cache directory named
in the error message, then re-run. Serving from the Pi works fine.

## User / password model

Proxmox's admin is **root**, so the password given to `switch.sh`
becomes the root password (`root-password-hashed`, SHA512-crypt) — that
is what you log in with at `https://<host>:8006` and over SSH. A
first-boot hook additionally creates the `--user` account with the same
password and sudo. There is no separate root password option.

## Network

The proxyDHCP range uses the detected LAN prefix (switch.sh
`PXE_PREFIXLEN`/`PXE_NETMASK`/`PXE_SUBNET`), overriding config.env's
/24 fallback.

Default: `[network] source = "from-dhcp"` — the installer takes the
DHCP lease it received and writes it out as the host's **static**
management config on `vmbr0`; Proxmox does not run a DHCP client
after install. Reserve the address on the router to keep it stable.
IPv6 SLAAC/DHCPv6 seen during install is picked up.

With `--ip A.B.C.D[/NN]` (via switch.sh) the answer file instead uses
`source = "from-answer"` with `cidr = "A.B.C.D/NN"`, `gateway` and
`dns` (from switch.sh) and `filter.ID_NET_NAME = "e*"` to pick the
management NIC (first wired `en*`/`eth*` interface — on a multi-NIC
target, check that is the PXE NIC). The management address is then
exactly the one given, with no dependence on a DHCP lease (the
installer environment still uses DHCP to fetch `answer.toml`).
Caveat: `cidr`/`gateway`/`dns` are single-family, so this sets IPv4
only — unlike `from-dhcp`, IPv6 SLAAC/DHCPv6 seen during install is
not picked up; add an `inet6` stanza for `vmbr0` in
`/etc/network/interfaces` afterwards if you want host IPv6. Setup
runs `proxmox-auto-install-assistant validate-answer` on the rendered
file when the assistant is available. Hostname `proxmox.lan` (or
`<--hostname>.lan`), Europe/London, en-gb keyboard.

Firmware: `--firmware bios|uefi` restricts PXE chainload to that mode;
the installer follows the mode the target booted in (UEFI -> GPT + ESP,
BIOS -> MBR). Boot the target accordingly. Note the ~1.8 GB ISO is
loaded into RAM as an initrd: some UEFI firmware refuses images that
large; BIOS mode or more RAM helps.

Caveats: target wants 4 GB+ RAM to install (8 GB+ to run VMs) and
VT-x/AMD-V; first setup downloads the ~1.8 GB ISO; in install mode
`answer.toml` and `first-boot.sh` are served over plain HTTP on the
LAN and contain the password hash (redacted to `!` in probe; both
files are 0640 root:nginx-user under a 0750 docroot, kernel/initrd/
ISO 0644, TFTP world-readable); enterprise repo is enabled by default in the installed
system (no-subscription repo not configured — add it or a subscription
before `apt update`). Render/syntax checked, not hardware-tested.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
