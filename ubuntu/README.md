# Ubuntu 24.04 PXE autoinstall (amd64 only)

**amd64 only.** Ubuntu dropped i386 after 18.04, so there is no i386
netboot/autoinstall for 24.04 — `ARCH=i386` makes setup refuse with that
message. The target (old 32-bit CPU, 32-bit) **cannot run this**; use it on a
64-bit machine. For the target use the NetBSD or Alpine kits.

How it works:

1. `dnsmasq` proxyDHCP + TFTP on the Debian server :
   router keeps handing out IPs, dnsmasq adds PXE info and serves iPXE
   (`undionly.kpxe` BIOS / `ipxe.efi` UEFI).
2. iPXE fetches `boot.ipxe` over HTTP :8080, loads the Ubuntu 24.04
   netboot `linux` + `initrd` from nginx.
3. Subiquity fetches the live-server ISO (`ISO_URL` in config.env,
   currently ubuntu-24.04.5-live-server-amd64.iso — bump it when a newer
   point release replaces it) and cloud-init `user-data`/`meta-data`
   from the same HTTP root (`ds=nocloud-net`).

```sh
sudo ../switch.sh ubuntu --user alice             # probe: interactive
sudo ../switch.sh ubuntu --user alice --install   # autoinstall: erases disk
# direct setup also works but needs ADMIN_USER + PASSWORD_HASH_SHA512 env.
```

Probe mode omits `autoinstall` from the kernel cmdline, so the installer
is interactive and the disk is untouched until confirmed there.
Autoinstall mode is fully unattended whole-disk install.

Installed system: hostname `ubuntu` (or `--hostname NAME`), the --user admin account,
Europe/London, gb keyboard, DHCP IPv4 + IPv6 (netplan dhcp4/dhcp6,
machine; or static IPv4 with `--ip`), openssh-server with password login. SSH to the
DHCP address from your router's leases. User/password via switch.sh
`--user`/`--password` (required, no defaults).

Note: the target needs enough RAM for the live installer (~2 GB+) and
internet access to fetch the ISO, or point `ISO_URL` at a local copy
served by nginx.

Firmware: `--firmware` non-auto is refused — subiquity cannot force it.
Boot the target in UEFI (GPT) or BIOS (MBR) mode; auto detects.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
