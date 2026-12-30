# Forcing the GX150 to network-boot (keyboard, no monitor)

Try in this order. Watch the server the whole time:
`journalctl -u dnsmasq -u alpine-pxe-watcher -f`
Keep `ALLOW_GENERIC_INSTALL=0` until you have seen a probe hit the server.

## 1. Blind F12 network boot (30 seconds)

F3/F12 on the GX150 boots from the managed boot agent (MBA) network
environment, bypassing the boot sequence. It only works if the NIC is
already set to **On w/MBA** in BIOS setup.

Power on, wait ~5 s, press **F1** (past any POST error), then **F12**.
Wait 2 minutes. PXE requests in the dnsmasq log = it worked.

## 2. iPXE boot floppy or CD (bypasses BIOS PXE entirely)

This is the reliable force. iPXE on local media does its own DHCP;
dnsmasq recognises the iPXE user class and hands it `boot.ipxe`, so the
rest of the install is identical. BIOS PXE settings do not matter.

`setup-server.sh` downloads both images to the server:

- Floppy: `http://<PXE_IP>:8080/boot-media/ipxe.dsk`
  Write it raw: `dd if=ipxe.dsk of=/dev/fd0` (or a USB floppy drive).
  GX150 default boot order tries diskette before hard drive.
- CD: `http://<PXE_IP>:8080/boot-media/ipxe.iso`
  Burn it to a CD-R. Default boot order tries IDE CD-ROM before hard drive.

Insert the media, power on, press **F1** after ~5 s. iPXE loads, DHCPs,
chains `boot.ipxe`, and the installer auto-starts after 10 s.
Remove the media after install so it boots from disk (the one-shot
done-marker also protects against reinstall loops if you forget).

USB sticks are not in the GX150 boot sequence, so do not rely on those.

## 3. Wake-on-LAN

`./wake-dell.sh <dell-mac>` sends magic packets. Only works if
**Remote Wake Up** is enabled in BIOS (often off by default), and it
wakes the machine into its normal boot sequence, so combine it with
option 1 or 2. Harmless to try.

## 3b. No floppy, no CD

- **Try a USB stick anyway.** Write `ipxe.usb` (https://boot.ipxe.org/ipxe.usb)
  raw to a stick and boot with it inserted, F1 after ~5 s. USB is not in
  the documented GX150 boot sequence, so this probably fails, but it
  costs two minutes to find out.
- **iPXE in the hard disk MBR.** Pull the IDE disk, attach it to another
  machine, write an iPXE boot image to it (`dd if=ipxe.dsk of=/dev/sdX`
  overwrites the MBR/boot area; the PXE install erases the disk anyway),
  put it back. The BIOS boots the hard disk as usual, iPXE starts,
  DHCPs, and chains `boot.ipxe`. This forces network boot with no BIOS
  changes and no boot media. If the disk is already out, installing
  Alpine onto it directly is equally valid.
- **PCI NIC with a PXE boot ROM** (e.g. 3Com 3C905C, Intel PRO/100):
  appears as a BEV device and can network-boot without onboard MBA.
  Only worth it if one is already in a drawer.

## 4. Last resorts

- Borrow a VGA monitor for one BIOS session: NIC **On w/MBA**, Ctrl+Alt+B
  select PXE, **MBA UNDI** first in Boot Sequence, **Report Keyboard
  Errors = Do Not Report**. See `HEADLESS-BIOS.md`.
- Pull the IDE disk and install onto it from another machine.
- Blind-navigating F2 setup is not recommended: menu positions vary by
  BIOS revision and you cannot see what you changed.
