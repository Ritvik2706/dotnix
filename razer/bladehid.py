"""The Blade's control interface over hidraw, shared by razer-fan.py and razer-fx.py.

No kernel module: the Razer protocol is spoken straight to the keyboard's
hidraw node (interface 0), as feature reports. Fans, charging and the key
lighting all answer on this one interface, so each command (set, then read
the reply) holds a lock that both scripts take: otherwise one reads the
other's reply. Packet layout and the lighting commands follow OpenRazer's
razerkbd driver (razerchromacommon.c) for the Blade 15 Advanced, early 2022.
"""
import fcntl
import glob
import os
import re
import time

VID_PID = "00001532:0000028A"          # Blade 15 (2022), RZ09-0421
SIZE = 91                              # report id + 90-byte Razer report
BUSY, OK, NOT_SUPPORTED = 0x01, 0x02, 0x05
LOCK = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "razer-hid.lock")


class BladeError(Exception):
    """The control interface failed; it may work next time."""


class Refused(BladeError):
    """The firmware answered, and the answer was no."""


def _ioc(nr):
    return (3 << 30) | (SIZE << 16) | (ord("H") << 8) | nr   # _IOC(READ|WRITE, 'H', nr, SIZE)


HIDIOCSFEATURE, HIDIOCGFEATURE = _ioc(0x06), _ioc(0x07)


def packet(cmd_class, cmd_id, args, tx, size=None):
    r = bytearray(90)
    r[1] = tx                          # transaction id
    r[5] = len(args) if size is None else size
    r[6], r[7] = cmd_class, cmd_id
    r[8:8 + len(args)] = bytes(args)
    crc = 0
    for b in r[2:88]:
        crc ^= b
    r[88] = crc
    return bytearray(1) + r            # report id 0 in front


def control_node():
    for path in sorted(glob.glob("/sys/class/hidraw/hidraw*")):
        with open(path + "/device/uevent") as f:
            if VID_PID not in f.read().upper():
                continue
        if re.search(r":\d+\.0/", os.path.realpath(path + "/device") + "/"):
            return "/dev/" + os.path.basename(path)
    raise BladeError("the Blade's control interface isn't here")


class Hid:
    """One open control node. Dropped on any error: a resume can replace it."""

    def __init__(self):
        self.fd = None
        self.lock = None

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def send(self, cmd_class, cmd_id, args, tx, size=None, tries=5):
        """One command and its checked reply (the reply's arguments)."""
        try:
            if self.lock is None:
                self.lock = os.open(LOCK, os.O_RDWR | os.O_CREAT, 0o600)
            if self.fd is None:
                self.fd = os.open(control_node(), os.O_RDWR)
            req = bytes(packet(cmd_class, cmd_id, args, tx, size))
            for _ in range(tries):
                fcntl.flock(self.lock, fcntl.LOCK_EX)
                try:
                    fcntl.ioctl(self.fd, HIDIOCSFEATURE, req)
                    for _ in range(10):
                        time.sleep(0.001)
                        buf = bytearray(SIZE)
                        fcntl.ioctl(self.fd, HIDIOCGFEATURE, buf)
                        r = buf[1:]
                        if r[0] != BUSY:
                            break
                finally:
                    fcntl.flock(self.lock, fcntl.LOCK_UN)
                if (r[6], r[7], r[1]) == (cmd_class, cmd_id, tx):
                    if r[0] == OK:
                        return r[8:]
                    if r[0] == NOT_SUPPORTED:
                        raise Refused(f"the firmware doesn't support 0x{cmd_class:02x}{cmd_id:02x}")
                time.sleep(0.01)
        except OSError as e:
            self.close()
            raise BladeError(f"control interface: {e}") from e
        raise BladeError(f"no good reply to 0x{cmd_class:02x}{cmd_id:02x}")


class Keyboard:
    """The per-key lighting: a 6x16 matrix (column 15 is mostly unwired)."""
    ROWS, COLS = 6, 16
    TX = 0xFF                          # what razerkbd uses for this model

    def __init__(self, hid=None):
        self.hid = hid or Hid()

    def _effect(self, *args):
        self.hid.send(0x03, 0x0A, list(args), self.TX)

    def frame(self, rgb):
        """Show ROWS x COLS (r, g, b) values, 0-255 (nested lists or numpy)."""
        for row in range(self.ROWS):
            data = [int(v) for cell in rgb[row] for v in cell]
            # Frame id 0xFF, row, first and last column, then RGB triples.
            self.hid.send(0x03, 0x0B, [0xFF, row, 0, self.COLS - 1] + data,
                          self.TX, size=0x46)
        self._effect(0x05, 0x00)       # show the custom frame (not stored)

    def blank(self):
        self.frame([[(0, 0, 0)] * self.COLS] * self.ROWS)

    def off(self):
        self._effect(0x00)

    def static(self, r, g, b):
        self._effect(0x06, r, g, b)

    def brightness(self, value=None):
        """Read the backlight brightness (0-255), or set it."""
        if value is None:
            return self.hid.send(0x0E, 0x84, [0x01, 0], self.TX)[1]
        self.hid.send(0x0E, 0x04, [0x01, int(value)], self.TX)
