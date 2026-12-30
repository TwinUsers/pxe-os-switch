# NetBSD 11.1 PXE install — target machine

End state: NetBSD 11.1 (i386 default, or amd64 with --arch amd64) on the target's disk, hostname from DHCP (or `--hostname NAME`),
the admin user you pass to switch.sh (`--user`/`--password`, both
required — no default user/password in the kit), sshd + ntpd on, DHCP
IPv4 + IPv6 autoconfig (dhcpcd). Root has the
same password (NetBSD base has no doas/sudo), so `su -` from that user works. Native NetBSD bootloader (not GRUB).

## 1. target BIOS (one time, monitor + keyboard attached)

1. Power on, press **F2** for setup.
2. **Integrated Devices** → **Network Interface Controller** → **On w/MBA**
   (left/right arrows change the value).
3. **Report Keyboard Errors** → **Do Not Report** (so it boots headless later).
4. **Alt+B** to save and reboot.
5. At the target logo press **Ctrl+Alt+B**, select **PXE** as the MBA boot mode.
6. **F2** again → **Boot Sequence** → **MBA UNDI** first, Hard Drive second
   (spacebar enables/disables, +/- moves). **Alt+B** to save.

Also note the target's MAC address — it's on a sticker on the case, or the
PXE screen shows it when it tries to boot (`CLIENT MAC ADDR:`). You need it
in step 3. Format: `aa:bb:cc:dd:ee:ff`.

## 2. Debian server: get the kit

Copy `netbsd-pxe-autoinstall.tar.gz` to the Debian machine (scp, USB, however),
then:

```sh
tar xzf netbsd-pxe-autoinstall.tar.gz
cd netbsd-pxe-autoinstall
ip -4 addr        # note the server's LAN IP and interface name, e.g. 192.168.1.10 / eth0
```

The server must be on the same LAN as the target, wired if possible, with a
static or DHCP-reserved address.

## 3. Edit config.env

```sh
nano config.env
```

Set these to your values (the rest can stay):

```sh
PXE_IP=192.168.1.10          # Debian server's LAN IP
PXE_INTERFACE=eth0           # its interface name from `ip -4 addr`
TARGET_IP=192.168.1.50       # install-time lease dnsmasq hands the target; pick a free one
GATEWAY_IP=192.168.1.1       # your router
DNS_IP=192.168.1.1
ALLOW_INSTALL=0              # leave 0 for the probe run
```

No user/password in config.env: they come from switch.sh
`--user NAME --password PASS` (or PXE_PASSWORD) and are required.

Router note: dnsmasq on the server answers DHCP **only** for the target's MAC
(install-time lease `TARGET_IP`); your router keeps serving everything
else, and serves the installed system afterwards. If your router also
answers the target during PXE, reserve `TARGET_IP` for the target's MAC in the
router so both agree.

## 4. Run the server setup

```sh
sudo ADMIN_USER=alice PASSWORD_HASH_BCRYPT='<bcrypt hash>' ./setup-server.sh
# (or just use ../switch.sh netbsd --user alice, which does this for you)
```

It installs dnsmasq + nginx, downloads NetBSD 11.1 pxeboot (selected arch), the INSTALL
kernel and the sets (SHA512-verified), renders the configs and the install
script, opens firewall ports if ufw is active, and starts everything.
Re-running it is safe; it backs up the old dnsmasq config.

Then watch the logs in a terminal you leave open:

```sh
journalctl -u dnsmasq -u netbsd-pxe-watcher -f
```

## 5. Probe boot (nothing erased)

1. Power the target on. It should PXE-boot: DHCP from the server, then
   `pxeboot_ia32.bin`, then the NetBSD INSTALL kernel. Takes a minute or two
   on the 100 Mbit NIC.
2. sysinst starts. Choose your language, keyboard layout, then
   **Utility menu → Run /bin/sh**.
   (Blind equivalent: Enter, Enter, `e` Enter, `a` Enter.)
3. At the shell prompt type exactly (use your server IP):

   ```sh
   dhcpcd <iface>; ftp http://192.168.1.10:8080/i.sh; sh i.sh
   ```

   `ifconfig -l` lists interfaces (ex0, wm0, re0, ...).
4. With `ALLOW_INSTALL=0` the script pings the server and exits:
   `ERROR: probe only...` on the target, and `installer <mac>: started` /
   `failed` in the watcher log. Disk untouched. That proves the whole chain.
   Note the probe `i.sh` carries a redacted `!` password hash (locked);
   don't install by running it by hand in probe mode — use
   `switch.sh --install` (or `ALLOW_INSTALL=1`) so the real hash is served.

If the target doesn't PXE-boot, see Troubleshooting.

## 6. Real install (erases the target's disk)

On the server:

```sh
sed -i 's/^ALLOW_INSTALL=0/ALLOW_INSTALL=1/' config.env
sudo ./setup-server.sh
```

Reboot the target and repeat step 5 exactly. This time `i.sh`:

- partitions the target disk (`--disk` via switch.sh, else first sd0/wd0/ld0 auto-detected): MBR, one NetBSD partition, FFSv2 root + swap scaled to the disk (min(2 GiB, disk/8); no swap under 4 GiB)
- extracts the sets over HTTP
- creates the --user admin account (wheel) with your password; root gets the same
  password so `su -` works (no doas/sudo in NetBSD base)
- enables sshd, ntpd; sets hostname from DHCP (or `--hostname NAME`), timezone Europe/London
- network: dhcpcd — DHCP IPv4 + IPv6 autoconfig, DNS from DHCP
  (or static IPv4 with `--ip`, dhcpcd then does IPv6 only).
  `TARGET_IP` is only the
  install-time lease dnsmasq hands out during PXE)
- installs the NetBSD bootloader
- pings progress to the server (`started → partitioning → extracting →
  configuring → done`) and reboots after 10 seconds

Expect roughly 10–20 minutes; the disk and NIC are slow.

## 7. First boot and login

The target still PXE-boots first. Either let the PXE attempt time out / press
Esc at the pxeboot prompt to fall through to the hard disk, or go back into
BIOS (**F2** → Boot Sequence) and put Hard Drive first now that it's
installed. The second is cleaner for headless use.

Then from any machine on the LAN:

```sh
ssh alice@<DHCP address>   # from router leases; password you gave switch.sh
su -                       # root shell; same password
```

Post-install basics worth doing:

```sh
pkgin update               # as root, after: pkg_add pkgin
uname -a                   # confirm NetBSD 11.1 and arch
df -h                      # disk layout
```

## Troubleshooting

- **No PXE at all / no network option in boot menu:** NIC isn't On w/MBA,
  or MBA mode isn't PXE. Redo step 1. Check the cable/link light.
  server and target on different LANs/VLANs. Watch the dnsmasq log while the
  target boots; fix config.env and re-run `setup-server.sh`.
- **pxeboot loads but kernel doesn't:** TFTP blocked or wrong PXE_IP.
  Check `journalctl -u dnsmasq -f` for TFTP requests; ufw ports 67/69 UDP
  and 8080 TCP must be open on the server.
- **`ftp` fails in the installer shell:** `dhcpcd <iface>` didn't get an address,
  or wrong server IP in the URL. Run `ifconfig` to check; during
  install the target should have the install-time lease `TARGET_IP`.
- **disk not found / disk errors:** check cabling/controller mode (AHCI vs RAID).
  In the installer shell: `dmesg | grep -E "sd0|wd0|ld0"` and `disklabel sd0` (or wd0).
- **Install done but it PXE-boots into sysinst again:** hard drive isn't
  first in Boot Sequence yet — see step 7. Don't re-run `i.sh` with
  `ALLOW_INSTALL=1` or it will reinstall over your system. Switch
  back to probe on the server once installed (PXE keeps serving
  until you do).
- **Forgot which IP:** check the router's DHCP leases for hostname
  `netbsd` (the installed system is DHCP; `TARGET_IP` was install-time only).
