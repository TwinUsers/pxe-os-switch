# Arch Linux PXE install

Arch live environment over PXE from the Debian/Pi server. dnsmasq runs
proxyDHCP + TFTP (router stays DHCP server), iPXE chainloads the archiso
kernel/initramfs over HTTP on port 8080, and the live env downloads
`airootfs.sfs` (~1.1 GB) into RAM via `archiso_http_srv`.

```sh
# via switch.sh (sets user/password hash for you):
sudo ../switch.sh arch --user alice --arch amd64            # latest ISO, probe
sudo ../switch.sh arch --user alice --arch amd64 --install  # erases first non-removable disk
sudo ../switch.sh arch --user alice --install --disk nvme0n1  # erases /dev/nvme0n1
sudo ../switch.sh arch --user alice --release 2026.12.01    # pinned ISO
sudo ../switch.sh arch --user alice --install --ip 192.168.1.50/24  # static IPv4
# direct setup also works but needs ADMIN_USER + PASSWORD_HASH_SHA512 env.
```

- **amd64 only.** Official Arch dropped i686 in 2017; Arch32 is a
  separate project and not supported here. `--arch i386` refuses.
- `RELEASE=latest` (default) or an ISO version `YYYY.MM.01` from
  geo.mirror.pkgbuild.com. The ~1.3 GB ISO is cached in
  `/srv/arch-pxe/cache/` so re-runs don't re-download it.
- `ALLOW_INSTALL=0` (default): probe. Live shell boots, no install
  script on the cmdline, disk untouched. The served `install.sh`
  carries `!` (locked) instead of the real password hash in probe
  mode; the real hash is rendered only with `--install`.
- `ALLOW_INSTALL=1`: kernel cmdline gets
  `script=http://<server>:8080/install.sh`; archiso's automated-script
  hook fetches and runs it on login. It **erases `--disk NAME`**, or
  by default the first **non-removable** disk (`lsblk` `TYPE=disk`,
  `RM=0`, so loop/rom/USB are skipped; if none is non-removable it
  falls back to the first disk with a warning). GPT + ext4 root +
  scaled swapfile (`min(2 GiB, disk/8)`, skipped with a warning on
  disks under 4 GiB), ESP on UEFI /
  bios_grub partition on BIOS, `pacstrap base linux linux-firmware grub
  dhcpcd openssh sudo` (+efibootmgr on UEFI), GRUB either way. Status
  pings (`started/partitioning/pacstrap/configuring/done/failed`) go to
  the watcher; on `done` the MAC is marked and later PXE boots go to the
  local disk. Delete `/srv/arch-pxe/www/done/<mac>` to reinstall.

Installed system: hostname `arch` (or `--hostname NAME`), the --user admin account (wheel +
sudo; **root password is the same as the user's**), Europe/London,
en_GB locale, uk keymap, DHCP IPv4 + IPv6 autoconfig via dhcpcd,
sshd on. SSH to the DHCP address from your router's leases. With
`--ip A.B.C.D[/NN]` the install script instead appends a static block
to the installed system's `/etc/dhcpcd.conf` for the interface that
carried the live env's default route (the PXE NIC):
`interface <iface>` + `static ip_address=.../NN`, `static routers=`
and `static domain_name_servers=` (gateway/DNS from switch.sh).
dhcpcd stays enabled and still does IPv6 RA autoconfig + DHCPv6; only
DHCPv4 on that interface is replaced. SSH to the static address.
User/password via switch.sh `--user`/`--password` (required, no
defaults).

Caveats:

- Untested on hardware; syntax/render-checked only. Arch has no real
  unattended installer - this is a scripted manual install, so more
  moving parts than preseed/autoinstall.
- Target needs internet during install (pacstrap downloads packages
  from Arch mirrors) and 2 GB+ RAM (airootfs is copied to RAM).
- The install script contains the password hash (install mode only;
  `!` in probe) and is served over plain HTTP on the LAN, same as
  the other kits. LAN only. On the server, `install.sh` is
  `0640 root:<nginx user>` and the HTTP docroot
  `0750 root:<nginx user>`; kernel/initramfs/airootfs/`boot.ipxe`
  stay `0644`/`a+rX`, TFTP `a+rX`. The done-marker watcher runs as
  root and nginx only reads `done/<mac>`, so no group-write is needed.
- `checksum=y cms_verify=y` are on: the live env verifies airootfs
  against the sha512 + CMS signature extracted from the ISO. If a
  future ISO changes layout (e.g. airootfs.erofs), setup extracts the
  whole `arch/x86_64/` tree either way, but this is unproven.
- Default disk detection is first non-removable disk in `lsblk`
  order; a target with several internal disks may not pick the one
  you expect. Probe first, check `lsblk`, and use `--disk` to be sure.

Firmware: `--firmware bios|uefi` via switch.sh forces GRUB i386-pc
(bios_grub partition) or x86_64-efi (ESP), GPT either way; auto detects
from the boot mode. Forcing uefi on a BIOS-booted target aborts the install.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
