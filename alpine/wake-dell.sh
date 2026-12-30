#!/usr/bin/env bash
# Send Wake-on-LAN magic packets to the Dell. Works only if Remote Wake Up
# is enabled in its BIOS; harmless to try. Usage: ./wake-dell.sh AA:BB:CC:DD:EE:FF
set -euo pipefail
mac=${1:?usage: wake-dell.sh AA:BB:CC:DD:EE:FF}
python3 - "$mac" <<'PY'
import socket, sys, time
mac = bytes.fromhex(sys.argv[1].replace(":", "").replace("-", ""))
packet = b"\xff" * 6 + mac * 16
for port in (9, 7):
    for _ in range(5):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(packet, ("255.255.255.255", port))
        s.close()
        time.sleep(0.2)
print("magic packets sent to", sys.argv[1])
PY
