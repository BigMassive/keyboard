#!/bin/sh
# Run this on the Proxmox host, as root:
#   sudo sh fix-key-repeat-on-host.sh
#
# Bluetooth Enhanced Retransmission Mode replays the same key when a
# packet is late, and the kernel then auto-repeats it. This turns that
# replay off and waits 700ms before a Bluetooth key starts repeating.

set -eu

if [ "$(id -u)" -ne 0 ]; then
  echo "Run this on the Proxmox host as root: sudo sh $0" >&2
  exit 1
fi

mkdir -p /etc/modprobe.d /usr/local/sbin /etc/udev/rules.d

printf '%s\n' 'options bluetooth disable_ertm=1' > /etc/modprobe.d/bluetooth.conf
echo "Saved /etc/modprobe.d/bluetooth.conf (disable_ertm=1)"

if [ -e /sys/module/bluetooth/parameters/disable_ertm ]; then
  printf '%s\n' 1 > /sys/module/bluetooth/parameters/disable_ertm || true
  echo "Bluetooth disable_ertm is now: $(cat /sys/module/bluetooth/parameters/disable_ertm)"
else
  echo "The Bluetooth module is not loaded yet. The setting applies when it loads."
fi

cat > /usr/local/sbin/slow-bt-keyboard-repeat << 'PY'
#!/usr/bin/python3
"""Lengthen auto-repeat on Bluetooth keyboards. Other keyboards stay as they are."""

import ctypes
import fcntl
import glob
import os
import struct
import sys

# EVIOCSREP = _IOW('E', 0x03, unsigned int[2])
_SIZE = ctypes.sizeof(ctypes.c_uint * 2)
EVIOCSREP = (1 << 30) | (_SIZE << 16) | (ord("E") << 8) | 0x03
DELAY_MS = 700
PERIOD_MS = 80
BUS_BLUETOOTH = 0x0005
EV_KEY = 0x01
EV_REP = 0x14


def read_text(path):
    try:
        with open(path) as handle:
            return handle.read().strip()
    except OSError:
        return ""


def event_bits(event_path):
    name = os.path.basename(event_path)
    text = read_text("/sys/class/input/%s/device/capabilities/ev" % name)
    if not text:
        return 0
    # Kernel prints unsigned longs, highest word first. EV_KEY and EV_REP
    # both sit in the lowest word.
    try:
        return int(text.split()[-1], 16)
    except ValueError:
        return 0


def is_bluetooth(event_path):
    name = os.path.basename(event_path)
    text = read_text("/sys/class/input/%s/device/id/bustype" % name)
    try:
        return int(text, 16) == BUS_BLUETOOTH
    except ValueError:
        return False


def device_name(event_path):
    name = os.path.basename(event_path)
    return read_text("/sys/class/input/%s/device/name" % name) or name


def slow(event_path):
    bits = event_bits(event_path)
    if not (bits & (1 << EV_KEY) and bits & (1 << EV_REP)):
        return False
    if not is_bluetooth(event_path):
        return False
    try:
        fd = os.open(event_path, os.O_RDWR)
    except OSError as exc:
        print("could not open %s: %s" % (event_path, exc), file=sys.stderr)
        return False
    try:
        fcntl.ioctl(fd, EVIOCSREP, struct.pack("II", DELAY_MS, PERIOD_MS))
    except OSError as exc:
        print("repeat ioctl failed for %s: %s" % (event_path, exc), file=sys.stderr)
        return False
    finally:
        os.close(fd)
    print(
        "slowed %s (%s): repeat starts after %dms, then every %dms"
        % (event_path, device_name(event_path), DELAY_MS, PERIOD_MS)
    )
    return True


def main(argv):
    paths = argv[1:] or sorted(glob.glob("/dev/input/event*"))
    changed = 0
    for path in paths:
        if slow(path):
            changed += 1
    if changed == 0 and len(argv) == 1:
        print("No Bluetooth keyboard is connected to this host right now.")
        print("If the dongle is passed through to a VM, run fix-key-repeat-locally.sh in that VM.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PY
chmod 755 /usr/local/sbin/slow-bt-keyboard-repeat

cat > /etc/udev/rules.d/90-bt-keyboard-repeat.rules << 'EOF'
# Bluetooth keyboards only. The program ignores every other input device.
ACTION=="add", SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}=="1", RUN+="/usr/local/sbin/slow-bt-keyboard-repeat /dev/input/%k"
EOF

if command -v udevadm >/dev/null 2>&1; then
  udevadm control --reload || true
fi

echo "Applying the slower repeat to keyboards connected now..."
/usr/local/sbin/slow-bt-keyboard-repeat || true

if command -v bluetoothctl >/dev/null 2>&1; then
  echo "Reconnecting Bluetooth so the new link mode is used..."
  bluetoothctl power off || true
  bluetoothctl power on || true
  echo "Press a key on the keyboard so it wakes and reconnects."
else
  echo "bluetoothctl is not installed. Reconnect the keyboard by toggling its power switch."
fi

echo
echo "Done on the host."
echo "A tap should be one character. Holding a key repeats only after 700ms."
echo "Reboot the Proxmox host when you can, so disable_ertm is set before Bluetooth starts."
