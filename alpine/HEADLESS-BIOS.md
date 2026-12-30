# GX150 headless PXE: test first, BIOS checklist if needed

## 1. Safe probe (no disk touched)

Leave `ALLOW_GENERIC_INSTALL=0` in the served answer file. Start the PXE
server, power the Dell on, and watch on the server:

```sh
journalctl -u dnsmasq -u alpine-pxe-watcher -f
```

- PXE requests in dnsmasq + `installer <mac>: started` then `failed`
  (generic install disabled) = BIOS is already set for headless PXE.
  Nothing was erased. Put your SSH key in the answer file, set
  `ALLOW_GENERIC_INSTALL=1`, power-cycle the Dell, and it installs.
- Nothing at all after a couple of minutes = BIOS is not set for PXE,
  or it is halted on the missing keyboard. Do the one-time setup below.

## 1b. Keyboard but no monitor

A keyboard alone is often enough. It stops the keyboard-error halt, and
the boot-time keys work blind:

1. Plug the keyboard in (PS/2 safest), start the PXE server with
   `ALLOW_GENERIC_INSTALL=0`, and watch the logs as in the probe above.
2. Power the Dell on. Wait ~10 seconds, press **F1** (continue past any
   keyboard/POST error), then **F12** (or **F3**) for network boot.
3. If PXE requests appear in the logs, you are done: no monitor needed.
   Add your SSH key, set `ALLOW_GENERIC_INSTALL=1`, repeat the same
   blind F1 + F12 sequence, and it installs.
4. If nothing appears, the NIC is probably not set to On w/MBA yet.
   Blind-navigating F2 setup is possible but risky (menu positions vary
   by BIOS revision); borrowing a VGA monitor/TV for five minutes, or
   the disk-transplant fallback below, is safer.

Once installed, the keyboard also lets you interrupt GRUB or the
installer (Ctrl-C) blind, and SSH/serial are the real consoles.

## 2. One-time BIOS setup (borrow PS/2 keyboard + VGA monitor)

1. Power on, press **F2** for System Setup.
2. **Integrated Devices** -> **Network Interface Controller** -> **On w/MBA**.
   Save and reboot (**Alt+B**).
3. At the Dell logo press **Ctrl+Alt+B**, select **PXE** as the MBA boot mode.
4. **F2** again -> **Boot Sequence**: **MBA UNDI** first, **Hard Drive**
   second. Disable floppy/CD if you like.
5. **Report Keyboard Errors** -> **Do Not Report**.
6. Optional: **Power Recovery** -> **On** (boots after power cut),
   **Remote Wake Up** -> **On** (Wake-on-LAN).
7. Save and exit, shut down, unplug keyboard/monitor.

From then on it PXE-boots headless, installs once, and boots from disk.

## 3. No keyboard/monitor available at all?

Pull the IDE disk, attach it to another machine (USB-IDE adapter or spare
PC), run the same installer against it there as `/dev/sda`, then put the
disk back. GRUB BIOS + DOS label + serial console are already configured,
so the GX150 should boot it headless. PXE is only the delivery method;
the installed system does not depend on it.
