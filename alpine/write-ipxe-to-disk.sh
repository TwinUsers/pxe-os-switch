#!/usr/bin/env bash
# Write iPXE to the GX150's pulled IDE disk so the Dell network-boots
# from its hard disk, bypassing BIOS PXE settings entirely.
# WARNING: overwrites the disk's boot area. The PXE install erases it anyway.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "Disks on this machine:"
lsblk -d -o NAME,SIZE,MODEL,TRAN,TYPE
echo
read -rp "Device for the GX150 disk (e.g. /dev/sdb): " dev
[ -b "$dev" ] || die "$dev is not a block device"
case "$dev" in *[0-9]) die "give the whole disk, not a partition: $dev";; esac

root_src=$(findmnt -no SOURCE / 2>/dev/null || true)
case "$root_src" in "$dev"*) die "$dev contains the running root filesystem";; esac
if lsblk -no MOUNTPOINTS "$dev" | grep -q /; then
    die "$dev has mounted partitions; unmount them first"
fi

echo
lsblk -o NAME,SIZE,MODEL,TRAN "$dev"
read -rp "Type ERASE to write iPXE to $dev: " confirm
[ "$confirm" = ERASE ] || die "aborted"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fL --retry 3 -o "$tmp/ipxe.dsk" https://boot.ipxe.org/ipxe.dsk
dd if="$tmp/ipxe.dsk" of="$dev" bs=512 conv=notrunc status=progress
sync
echo
echo "Done. Put the disk back in the GX150 (jumper: master or cable-select),"
echo "start the PXE server, power on, press F1 after ~5 seconds."
echo "iPXE will DHCP and chain boot.ipxe; installer auto-starts."
