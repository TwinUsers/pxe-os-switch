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
  Files are cached on the server per release.
- The live environment has **no script auto-run hook**, so install is
  one manual command (above). Two gates stop accidents: in probe mode
  `install.sh` refuses outright, and in install mode it also requires
  the `pxe_install=1` kernel flag that only the `--install` boot
  script sets.
- Install: first disk erased, GPT (ESP on UEFI, bios_grub on BIOS),
  ext4 root, 2 GiB swapfile, `nixos-generate-config` for hardware,
  generated `configuration.nix`: GRUB (efi removable / BIOS device),
  hostname `nixos` (or `--hostname NAME`), DHCP v4+v6 via dhcpcd, Europe/London, en_GB,
  UK keymap, `--user` in wheel with sudo + your password hash,
  root locked (`--no-root-passwd`), sshd on,
  `system.stateVersion` = release (don't change it later).
- `--firmware bios|uefi|auto`: forcing restricts PXE chainload and
  the GRUB block in configuration.nix follows.
- Done-marker: after install the target PXE-boots its local disk.
  Delete `/srv/nixos-pxe/www/done/<mac>` on the server to reinstall.

Caveats: not hardware-tested. Target needs internet
(cache.nixos.org) and 2 GB+ RAM (live system runs from RAM).
`nixos-install` builds from the live image's channel, so the
installed system matches `--release`. configuration.nix + install.sh
contain the password hash over plain HTTP — LAN only.

SSH key: `--ssh-key FILE` (via switch.sh) installs the public key for the admin user; `--ssh-password-auth no` makes SSH key-only (requires --ssh-key).
