# NixOS PXE install

```sh
sudo PXE_PASSWORD='yourpass' ./switch.sh nixos --user alice            # probe
sudo PXE_PASSWORD='yourpass' ./switch.sh nixos --user alice --install  # armed
# then on the target, after autologin as 'nixos':
curl http://<server-ip>:8080/install.sh | sudo bash
```

- **amd64 only** (NixOS dropped i686). `--release` is the channel:
  `26.11` default (current stable), `26.05`, `25.11`, `unstable`.
- Netboot kernel/initrd come from the **nix-community/nixos-images**
  project (per-channel GitHub releases — same images netboot.xyz uses);
  NixOS itself publishes no netboot tarball. The `init=/nix/store/...`
  path is parsed from that project's `netboot.ipxe`, not guessed.
  Files are cached on the server per release. Checksum: the release
  publishes no checksum file, but GitHub records a per-asset sha256
  digest; setup verifies fresh downloads against that digest (via
  the GitHub API) before caching and keeps the digest as a sidecar
  so cached files stay verifiable after the rolling channel moves
  on. A pre-existing cache without a sidecar is used with a warning
  - delete it to re-download and verify.
- The live environment has **no script auto-run hook**, so install is
  one manual command (above). Two gates stop accidents: in probe mode
  `install.sh` refuses outright, and in install mode it also requires
  the `pxe_install=1` kernel flag that only the `--install` boot
  script sets.
- Install: target disk erased (`--disk sda`/`nvme0n1`/`vda` via
  switch.sh, else the first non-removable disk - USB sticks are
  skipped), GPT (ESP on UEFI, bios_grub on BIOS),
  ext4 root, swapfile scaled to the disk (min(2 GiB, disk/8); no
  swap under 4 GiB), `nixos-generate-config` for hardware,
  generated `configuration.nix`: GRUB (efi removable / BIOS device),
  hostname `nixos` (or `--hostname NAME`), DHCP v4+v6 via dhcpcd
  (or static IPv4 with `--ip A.B.C.D[/NN]`, below), Europe/London, en_GB,
  UK keymap, `--user` in wheel with sudo + your password hash,
  root locked (`--no-root-passwd`), sshd on,
  `system.stateVersion` = release (don't change it later).
- `--firmware bios|uefi|auto`: forcing restricts PXE chainload and
  the GRUB block in configuration.nix follows.
- `--ip A.B.C.D[/NN]` (via switch.sh): static IPv4 instead of DHCP.
  configuration.nix then sets `networking.useDHCP = false`,
  `networking.useNetworkd = true` and a `systemd.network.networks."10-pxe"`
  unit matching `Name = "e*"` (the interface name is unknown when the
  file is rendered) with `Address`, `Gateway`, `DNS` from switch.sh,
  plus `IPv6AcceptRA = true` and `DHCP = "ipv6"` so IPv6 autoconfig +
  DHCPv6 still work; dhcpcd is off in this mode. Single-NIC
  assumption: several `e*` interfaces would each get the address —
  narrow the match in `/etc/nixos/configuration.nix` after install if
  so. SSH to the static address.
- Done-marker: after install the target PXE-boots its local disk.
  Delete `/srv/nixos-pxe/www/done/<mac>` on the server to reinstall.

Caveats: not hardware-tested. Target needs internet
(cache.nixos.org) and 2 GB+ RAM (live system runs from RAM).
`nixos-install` builds from the live image's channel, so the
installed system matches `--release`. In install mode
configuration.nix contains the password hash over plain HTTP — LAN
only; in probe mode the served hash is redacted to `!` (locked) in
both install.sh/configuration.nix. Served install.sh and
configuration.nix are 0640 root:nginx-user under a 0750 docroot
(kernel/initrd/boot.ipxe 0644, TFTP world-readable); the done/
markers are written by the root watcher service and read by nginx,
so no group-write is needed there. The proxyDHCP range uses the
detected LAN prefix (switch.sh `PXE_PREFIXLEN`/`PXE_NETMASK`/
`PXE_SUBNET`), overriding config.env's /24 fallback.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
