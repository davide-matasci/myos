#!/bin/sh
# The host's side of the kernel's own tests (docs/testing.md): the launcher
# runs `host.sh <what>` for a `HOST tests <what>` line from the guest, in
# the background (cwd = repo root); the guest test decides from what it sees.
#
#   usb-plug      plug the second memory stick (the launcher's `usbhot`
#                 drive) into root port 2 of the xHCI controller, through
#                 the QEMU monitor (the launcher's socket, $MYOS_QEMU_MONITOR)
#   usb-unplug    pull it out again
#   usb-cycle [n] pull it out and push it back in, [n] times (default 20),
#                 as fast as the monitor allows, to race the kernel's USB
#                 detach against I/O the guest keeps in flight. Starts and
#                 ends plugged (the caller plugs it first).
#   hub-unplug    pull the hub out of root port 1, with the first stick
#                 (the launcher's `usb0` drive) behind it
#   hub-plug      push the hub back in, alone
#   hub-disk      plug the first stick back into the hub's port 1
#   usb-stall     have the first stick take 12 seconds for a 4 KiB request
#                 (QEMU's I/O throttle), longer than usb_storage waits, then
#                 give it its speed back
#
# `device_del` of the usb-storage also drops its `usbhot` drive backend, so a
# re-plug must re-create the drive (`drive_add`) before `device_add`; the
# duplicate-id error on the first plug is harmless and ignored.
set -u

# The QEMU USB bus and the port prefix of the devices besides the hub, as
# the launcher names them (`src/main.rs` `UsbBus`): the virt boards' xHCI
# has root ports for every device, the Raspberry Pi 3 one, with the hub.
BUS="${MYOS_USB_BUS:-xhci.0}"
PORT="${MYOS_USB_PORT:-}"
IMG="target/usb-hot.img"
DRV="drive_add 0 if=none,id=usbhot,format=raw,file=${IMG}"
ADD="device_add usb-storage,bus=${BUS},port=${PORT}2,drive=usbhot,id=usbhot"
DEL="device_del usbhot"
# The hub and the stick behind it, as the launcher defines them.
HUB_ADD="device_add usb-hub,bus=${BUS},port=1,id=usbhub"
HUB_DEL="device_del usbhub"
DISK_DRV="drive_add 0 if=none,id=usb0,format=raw,file=target/usb.img"
DISK_ADD="device_add usb-storage,bus=${BUS},port=1.1,drive=usb0,id=usbdisk"

# Send one or more monitor commands over a single connection; print any
# QEMU error so a flaky command is not mistaken for a kernel fault.
mon() {
  python3 - "${MYOS_QEMU_MONITOR:?no QEMU monitor}" "$@" <<'PY'
import socket, sys, time
sock = sys.argv[1]
cmds = sys.argv[2:]
s = socket.socket(socket.AF_UNIX)
s.connect(sock)
s.settimeout(5)
s.recv(4096)  # banner and prompt
for cmd in cmds:
    s.sendall(f"{cmd}\n".encode())
    time.sleep(0.12)
    try:
        reply = s.recv(65536).decode(errors="replace")
    except Exception:
        reply = ""
    for line in reply.splitlines():
        line = line.strip()
        if line.startswith("Error:"):
            print(f"boot test: monitor error: {line}", file=sys.stderr)
s.close()
PY
}

plug() { mon "$DRV" "$ADD"; echo "boot test: monitor: usb plug" >&2; }
unplug() { mon "$DEL"; echo "boot test: monitor: usb unplug" >&2; }

# Rapid unplug/replug. Each replug re-creates the drive first. Ends plugged.
cycle() (
  n="${1:-20}" i=0
  # The commands: this subshell's arguments.
  set --
  while [ "$i" -lt "$n" ]; do
    set -- "$@" "$DEL" "$DRV" "$ADD"
    i=$((i + 1))
  done
  mon "$@"
  echo "boot test: monitor: usb-cycle $n" >&2
)

hub_unplug() { mon "$HUB_DEL"; echo "boot test: monitor: hub unplug" >&2; }
hub_plug() { mon "$HUB_ADD"; echo "boot test: monitor: hub plug" >&2; }
hub_disk() { mon "$DISK_DRV" "$DISK_ADD"; echo "boot test: monitor: hub disk plug" >&2; }
# block_set_io_throttle DEVICE BPS BPS_RD BPS_WR IOPS IOPS_RD IOPS_WR; the
# launcher's own limit (`add_usb_devices`) is the 400 it goes back to.
usb_stall() {
  mon "block_set_io_throttle usb0 340 0 0 0 0 0"
  echo "boot test: monitor: usb stall" >&2
  sleep 16
  mon "block_set_io_throttle usb0 0 0 0 400 0 0"
  echo "boot test: monitor: usb stall over" >&2
}

case "${1:-}" in
  usb-plug) plug ;;
  usb-unplug) unplug ;;
  usb-cycle) cycle "${2:-20}" ;;
  hub-unplug) hub_unplug ;;
  hub-plug) hub_plug ;;
  hub-disk) hub_disk ;;
  usb-stall) usb_stall ;;
  *) echo "host.sh: unknown request: $*" >&2; exit 2 ;;
esac
