# Blind BIOS attempt: enable NIC On w/MBA (keyboard only)

No other PC, no monitor, no floppy/CD. This navigates GX150 BIOS setup
by counting arrow keys. Menu order below is from the GX150 A11 setup
listing; counts can shift by one between BIOS revisions, so try the
variants in order and check the PXE server logs after each.

Main setup screen order:
System Time, System Date, Diskette A, Diskette B, Zip Floppy Support,
Primary Drive 0, Primary Drive 1, Secondary Drive 0, Secondary Drive 1,
Boot Sequence, Installed System Memory, CPU Information,
**Integrated Devices**, PCI IRQ Assignments, IRQ Reservations,
System Security, Keyboard NumLock, Report Keyboard Errors,
Auto Power On, Remote Wake Up, Power Recovery, Asset Tag.

Integrated Devices order: **Sound, Network Interface Controller**,
Mouse Port, USB Emulation, USB Controller, Serial Port 1, Serial Port 2,
Parallel Port, IDE Drive Interface, Diskette Interface, PC Speaker,
Primary Video Controller, Video DAC Snoop.

NIC values cycle: On -> Off -> On w/MBA. Default is On.

## Attempt (repeat with Down-count 12, then 11, then 13)

1. PXE server running, `ALLOW_GENERIC_INSTALL=0`, watch
   `journalctl -u dnsmasq -u alpine-pxe-watcher -f`.
2. Power on, tap **F2** once a second for 10 seconds (enter setup).
3. Press **Alt+F** (factory defaults: known starting state).
4. Press **Down** 12 times, then **Enter** (Integrated Devices).
5. Press **Down** once (Sound -> Network Interface Controller).
6. Press **Right** twice (On -> Off -> On w/MBA).
7. Press **Esc**, then **Alt+B** (save and reboot).
8. At the Dell logo, press **Ctrl+Alt+B**, wait 3 seconds, press
   **Enter** (MBA menu, PXE is first/default).
9. Let it reboot, press **F1**, then **F12** (network boot).
10. Watch the server for 2 minutes.

PXE requests = success. Then set your SSH key, flip
`ALLOW_GENERIC_INSTALL=1`, power-cycle, F1+F12, and it installs.

No requests = wrong count or wrong value cycle. Power off and repeat
from step 2 with the next Down-count (11, then 13), and if those fail,
try Right once instead of twice in step 6.

Recovery: if anything gets worse, F2 then **Alt+F** restores factory
defaults, then Alt+B. Defaults boot the hard disk normally.
