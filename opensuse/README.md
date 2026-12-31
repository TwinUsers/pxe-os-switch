# openSUSE PXE

openSUSE Leap 16.1 (default), 16.0, or Tumbleweed, amd64 only, via the
Agama installer. Leap <16 used YaST/AutoYaST and is refused; Tumbleweed
i586 exists upstream but is not served here.

```sh
sudo PXE_PASSWORD='yourpass' ./switch.sh opensuse --user alice            # probe
sudo PXE_PASSWORD='yourpass' ./switch.sh opensuse --user alice --install  # erase + install
sudo PXE_PASSWORD='yourpass' ./switch.sh opensuse --user alice --release tumbleweed --install
```

## How it works

Setup downloads the Agama installer ISO (~750 MB) from
download.opensuse.org, verifies the published `.sha256` (mandatory;
Tumbleweed's ISO name is stable but content rolls, so the hash is
re-checked every run), extracts `boot/x86_64/loader/linux`,
`.../initrd` and `LiveOS/squashfs.img` with bsdtar (no mounting), and
serves them over HTTP. iPXE boots:

```
root=live:http://<server>:8080/squashfs.img ip=dhcp rd.neednet=1
inst.auto=http://<server>:8080/profile.json    # install mode only
```

Probe mode omits `inst.auto`: interactive Agama, web UI on the
target's IP, disk untouched, served profile hash redacted to `!`.

## Installed system

- `minimal_base` pattern + `openssh-server`, `sudo`, plus `--packages`
  (zypper names). No desktop.
- Admin user in `wheel` with sudo; root locked (no root password set).
- sshd enabled, password login by default; `--ssh-key` installs the
  key, `--ssh-password-auth no` makes it key-only.
- NetworkManager connection matching `e*`: DHCPv4 + IPv6 auto, or
  static IPv4 with `--ip`. `--domain` sets FQDN + DNS search list.
- Root filesystem ext4 by default (minimal, no snapper — openSUSE's
  own default is btrfs; `--filesystem btrfs|xfs` to change). Swap
  partition 2 GiB default, `--swap SIZE|none` overrides. Existing
  partitions on the target disk are deleted as needed.
- `--disk NAME` restricts the erase to that disk; without it Agama
  uses the first disk by name. `--firmware uefi|bios` forces the
  partition table type (GPT/msdos) and PXE chainload; `auto` lets
  Agama follow the boot mode. GRUB either way.
- Timezone/keymap/locale via the profile `l10n` section.
- On completion the post-install script phones home
  (`/pxe-done/<token>`) and PXE reverts to probe, unless
  `--keep-installing`.

Target needs internet (packages from download.opensuse.org) and
2 GB+ RAM. Not hardware-tested; probe first.
