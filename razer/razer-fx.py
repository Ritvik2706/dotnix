#!/usr/bin/env python3
"""Layered software lighting effects for the Blade's keyboard, over hidraw.

Hardware runs only one effect at a time; this renders frames on the CPU and
streams them to the per-key matrix, compositing a stack of layers (bottom ->
top). Each layer returns an (rows, cols, 3) RGB grid plus an (rows, cols)
alpha mask in [0, 1]; upper layers blend over lower ones by their alpha, so
gaps (e.g. between starlight twinkles) let the layer below show through.

All per-frame math is vectorised with numpy to keep CPU/battery cost minimal.

Usage:
    ./razer-fx.py wave                  # rainbow wave only
    ./razer-fx.py wave starlight        # wave with starlight twinkles on top
    ./razer-fx.py static:8000ff breath  # purple base, breathing overlay
    ./razer-fx.py --fps 20 wave starlight
    ./razer-fx.py aurora reactive --battery wallpaper reactive
                                        # on battery: the wallpaper, still

Auto-pauses (blanks keys, ~0 CPU) while the lid is closed; resumes on open.
With --battery, switches to that layer stack while unplugged and back on AC.
A frame that hasn't changed is never re-sent, and when nothing on the
keyboard moves (only still layers + reactive with no key fading) the loop
sleeps with no timer at all. It is woken only by events: a key press, the
lid switch, a power-supply change (udev), a signal — SIGHUP means "the
wallpaper changed" (wallpaper-theme.py sends it). So a still stack costs
nothing between keystrokes. Stop with Ctrl-C (restores the keyboard to off).

Frames go straight to the keyboard through bladehid.py (no OpenRazer daemon or
kernel module), so this works on any kernel, the signed EAC one included.
"""
import os
import sys
import time
import signal
import argparse
import threading
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import bladehid  # noqa: E402

LID_STATE = "/proc/acpi/button/lid/LID0/state"
AC_ONLINE = "/sys/class/power_supply/AC0/online"
PIDFILE = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "razer-fx.pid")
# wallpaper-theme.py writes this (only when the theme changes); its "source"
# is the wallpaper on screen. awww's own cache is the fallback.
THEME_STATE = os.path.expanduser("~/.cache/lumen/theme.json")
AWWW_CACHE_DIR = os.path.expanduser("~/.cache/awww")

# Toggled by signals so an idle daemon (hypridle) can pause us when the screen
# blanks: SIGUSR1 = pause (blank keys, ~0 CPU), SIGUSR2 = resume.
_paused = {"on": False}

# Wakes the main loop out of its idle wait: a key press (reactive), the lid
# switch, a power-supply change, a signal.
_wake = threading.Event()

# Bumped by SIGHUP ("the wallpaper changed"); the wallpaper layer reloads
# when it sees a new number.
_wall_gen = {"n": 0}


class _Stop(Exception):
    """Raised on SIGTERM so the main loop can blank the keyboard and exit."""


def _on_term(*_):
    raise _Stop()


def _set_paused(on):
    _paused["on"] = on
    _wake.set()


def _on_hup(*_):
    _wall_gen["n"] += 1
    _wake.set()


def _install_signal_pause():
    signal.signal(signal.SIGUSR1, lambda *_: _set_paused(True))
    signal.signal(signal.SIGUSR2, lambda *_: _set_paused(False))
    signal.signal(signal.SIGHUP, _on_hup)
    signal.signal(signal.SIGTERM, _on_term)


def _watch_events():
    """Wake the loop on the lid switch and on power-supply changes, so it
    never has to poll for them. Both are best-effort: without them the loop
    still re-reads lid and power on every other wake (keys, signals)."""
    try:
        import evdev
        for path in evdev.list_devices():
            try:
                d = evdev.InputDevice(path)
            except OSError:
                continue
            if evdev.ecodes.SW_LID in d.capabilities().get(evdev.ecodes.EV_SW, []):
                def lid_reader(dev=d):
                    try:
                        for ev in dev.read_loop():
                            if ev.type == evdev.ecodes.EV_SW:
                                _wake.set()
                    except OSError:
                        pass
                threading.Thread(target=lid_reader, daemon=True).start()
    except ImportError:
        pass
    try:
        import pyudev
        mon = pyudev.Monitor.from_netlink(pyudev.Context())
        mon.filter_by("power_supply")
        pyudev.MonitorObserver(mon, callback=lambda _dev: _wake.set(), daemon=True).start()
    except Exception:
        pass


def on_ac():
    try:
        with open(AC_ONLINE) as f:
            return f.read().strip() == "1"
    except OSError:
        return True   # no adapter info -> treat as plugged in


def lid_is_open():
    try:
        with open(LID_STATE) as f:
            return "open" in f.read()
    except OSError:
        return True   # no lid sensor -> never pause


def hsv_to_rgb(h, s, v):
    """Vectorised HSV->RGB. h,s,v are arrays in [0,1]; returns float [...,3] 0-255."""
    h = (h % 1.0) * 6.0
    i = np.floor(h).astype(int)
    f = h - i
    p = v * (1 - s)
    q = v * (1 - s * f)
    t = v * (1 - s * (1 - f))
    i = i % 6
    r = np.choose(i, [v, q, p, p, t, v])
    g = np.choose(i, [t, v, v, q, p, p])
    b = np.choose(i, [p, p, t, v, v, q])
    return np.stack([r, g, b], axis=-1) * 255.0


# ---- Layers -------------------------------------------------------------
# A layer is a callable: layer(t, R, C) -> (rgb[R,C,3] float, alpha[R,C] float)
# where R, C are precomputed row/col index grids.

# A layer that changes on its own every frame sets `layer.animated = True`;
# the main loop only idles when no active layer is animated.

def animated(layer):
    layer.animated = True
    return layer


def make_wave(speed=0.25, spread=0.07, sat=1.0, val=1.0):
    def layer(t, R, C):
        hue = (R + C) * spread - t * speed
        rgb = hsv_to_rgb(hue, np.full_like(hue, sat), np.full_like(hue, val))
        return rgb, np.ones(R.shape)
    return animated(layer)


# Vivid, saturated anchors (each has a near-zero channel so it doesn't wash
# out to pastel on the keyboard LEDs). mint green -> purple -> pink.
AURORA_PALETTE = np.array([
    [0x7A, 0x00, 0xFF],   # violet
    [0xFF, 0x00, 0x99],   # hot pink
    [0xFF, 0x33, 0x66],   # watermelon rose
], dtype=float)


def make_aurora(speed=0.16, spread=0.05, val=0.65, hold=0.25, palette=AURORA_PALETTE):
    """Slow wave through an aurora palette (mint green -> purple -> pink),
    looping. `hold` (0..0.5) keeps each color solid for longer and squeezes
    the blend into a shorter, harder transition band."""

    def sample(phase):
        n = len(palette)
        x = (phase % 1.0) * n
        i = np.floor(x).astype(int)
        f = (x - i)
        # harden transitions: hold pure color at the ends, blend in the middle
        f = np.clip((f - hold) / (1 - 2 * hold), 0.0, 1.0)[..., None]
        a = palette[i % n]
        b = palette[(i + 1) % n]
        return a * (1 - f) + b * f

    def layer(t, R, C):
        phase = (R + C) * spread - t * speed
        return sample(phase) * val, np.ones(R.shape)
    return animated(layer)


def make_bands(palette=AURORA_PALETTE):
    """Static diagnostic: show each palette color as a side-by-side vertical
    band, left -> right, so you can see which colors render distinctly."""
    def layer(t, R, C):
        cols = R.shape[1]
        idx = np.clip((C / cols * len(palette)).astype(int), 0, len(palette) - 1)
        return palette[idx], np.ones(R.shape)
    return layer


def make_static(hexcol):
    col = np.array([int(hexcol[i:i+2], 16) for i in (0, 2, 4)], dtype=float)
    def layer(t, R, C):
        rgb = np.broadcast_to(col, R.shape + (3,)).astype(float)
        return rgb, np.ones(R.shape)
    return layer


def make_breath(period=4.0, sat=1.0):
    def layer(t, R, C):
        v = (np.sin(t * 2 * np.pi / period) + 1) / 2
        hue = np.full(R.shape, t * 0.03)
        rgb = hsv_to_rgb(hue, np.full(R.shape, sat), np.full(R.shape, v))
        return rgb, np.ones(R.shape)
    return animated(layer)


def _current_wallpaper():
    """Path of the wallpaper on screen: wallpaper-theme's state, else awww's
    cache (its last line is the image path)."""
    import json
    try:
        with open(THEME_STATE) as f:
            src = json.load(f).get("source")
        if src and os.path.isfile(src):
            return src
    except (OSError, ValueError):
        pass
    try:
        for root, _, files in os.walk(AWWW_CACHE_DIR):
            for name in sorted(files):
                with open(os.path.join(root, name), "rb") as f:
                    lines = [l for l in f.read().split(b"\n") if l.startswith(b"/")]
                if lines and os.path.isfile(lines[-1].decode(errors="ignore")):
                    return lines[-1].decode()
    except OSError:
        pass
    return None


def make_wallpaper(sat=1.4, val=0.65, floor=0.22):
    """The wallpaper, still: the image averaged down to one colour per key and
    flipped top-to-bottom, so the keyboard reads like a mirror lying below the
    screen — the bottom of the wallpaper lands on the top row (the keys
    nearest the screen), the sky on the bottom row; left/right unchanged.
    LEDs wash colours out,
    so saturation is pushed up, and brightness is evened out (dark corners of
    the picture still glow a little) and capped like the aurora's. Follows
    wallpaper changes on SIGHUP (sent by wallpaper-theme.py) — no polling."""
    state = {"gen": None, "grid": None}

    def load(shape):
        from PIL import Image
        path = _current_wallpaper()
        if path is None:
            return np.full(shape + (3,), 255.0 * val)
        rows, cols = shape
        im = (Image.open(path).convert("RGB").resize((cols, rows), Image.BOX)
              .transpose(Image.Transpose.FLIP_TOP_BOTTOM))
        hsv = np.asarray(im.convert("HSV"), dtype=float) / 255.0
        h, s, v = hsv[..., 0], hsv[..., 1], hsv[..., 2]
        s = np.clip(s * sat, 0.0, 1.0)
        v = val * (floor + (1.0 - floor) * np.clip(v, 0.0, 1.0) ** 0.7)
        return hsv_to_rgb(h, s, v)

    def layer(t, R, C):
        if state["grid"] is None or state["gen"] != _wall_gen["n"]:
            state["gen"] = _wall_gen["n"]
            state["grid"] = load(R.shape)
        return state["grid"], np.ones(R.shape)
    return layer


def make_starlight(rate=5.0, life=2.8, color=None):
    """Random keys flash and fade; transparent (alpha 0) elsewhere."""
    born = np.full((6, 16), -1e9)          # birth time per key (resized on first call)
    rgb = np.zeros((6, 16, 3))
    state = {"last": None, "init": False}

    def layer(t, R, C):
        nonlocal born, rgb
        if not state["init"]:
            born = np.full(R.shape, -1e9)
            rgb = np.zeros(R.shape + (3,))
            state["last"] = t
            state["init"] = True
        dt = t - state["last"]; state["last"] = t
        n = int(rate * dt) + (1 if np.random.random() < (rate * dt) % 1 else 0)
        rows, cols = R.shape
        for _ in range(n):
            r, c = np.random.randint(rows), np.random.randint(cols)
            born[r, c] = t
            if color:
                rgb[r, c] = [int(color[i:i+2], 16) for i in (0, 2, 4)]
            else:
                hue = np.random.random()
                rgb[r, c] = hsv_to_rgb(np.array(hue), np.array(0.2), np.array(1.0))
        # normalized 0..1 age over the twinkle's lifetime
        age = np.clip((t - born) / life, 0.0, 1.0)
        # smooth ease-in then ease-out: a gentle bell instead of an instant
        # pop. sin(pi*age) rises and falls softly so twinkles breathe rather
        # than flicker, which reads as far less distracting.
        alpha = np.sin(np.pi * age) ** 1.5
        alpha[age >= 1.0] = 0.0
        return rgb * alpha[..., None], alpha
    return animated(layer)


# evdev keycode -> (row, col), copied from OpenRazer's keyboard tables
# (openrazer_daemon.keyboard EVENT_MAPPING + KEY_MAPPING) so the daemon isn't
# needed. Cells outside the 6x16 matrix are ignored at runtime.
KEYCODE_CELLS = {
    1: (0, 1), 2: (1, 2), 3: (1, 3), 4: (1, 4), 5: (1, 5), 6: (1, 6), 7: (1, 7),
    8: (1, 8), 9: (1, 9), 10: (1, 10), 11: (1, 11), 12: (1, 12), 13: (1, 13),
    14: (1, 14), 15: (2, 1), 16: (2, 2), 17: (2, 3), 18: (2, 4), 19: (2, 5),
    20: (2, 6), 21: (2, 7), 22: (2, 8), 23: (2, 9), 24: (2, 10), 25: (2, 11),
    26: (2, 12), 27: (2, 13), 28: (3, 14), 29: (5, 1), 30: (3, 2), 31: (3, 3),
    32: (3, 4), 33: (3, 5), 34: (3, 6), 35: (3, 7), 36: (3, 8), 37: (3, 9),
    38: (3, 10), 39: (3, 11), 40: (3, 12), 41: (1, 1), 42: (4, 1), 43: (3, 13),
    44: (4, 3), 45: (4, 4), 46: (4, 5), 47: (4, 6), 48: (4, 7), 49: (4, 8), 50: (4, 9),
    51: (4, 10), 52: (4, 11), 53: (4, 12), 54: (4, 14), 55: (1, 20), 56: (5, 3),
    57: (5, 7), 58: (3, 1), 59: (0, 3), 60: (0, 4), 61: (0, 5), 62: (0, 6), 63: (0, 7),
    64: (0, 8), 65: (0, 9), 66: (0, 10), 67: (0, 11), 68: (0, 12), 69: (1, 18),
    70: (0, 16), 71: (2, 18), 72: (2, 19), 73: (2, 20), 74: (1, 21), 75: (3, 18),
    76: (3, 19), 77: (3, 20), 78: (2, 21), 79: (4, 18), 80: (4, 19), 81: (4, 20),
    82: (5, 19), 83: (5, 20), 86: (4, 2), 87: (0, 13), 88: (0, 14), 96: (4, 21),
    97: (5, 14), 98: (1, 19), 99: (0, 15), 100: (5, 11), 102: (1, 16), 103: (4, 16),
    104: (1, 17), 105: (5, 15), 106: (5, 17), 107: (2, 16), 108: (5, 16), 109: (2, 17),
    110: (1, 15), 111: (2, 15), 113: (0, 3), 114: (0, 4), 115: (0, 5), 119: (0, 17),
    125: (5, 2), 127: (5, 13), 163: (0, 9), 164: (0, 8), 165: (0, 7), 183: (1, 0),
    184: (2, 0), 185: (3, 0), 186: (4, 0), 187: (5, 0), 188: (0, 0), 682: (0, 14),
    683: (0, 13), 684: (0, 12), 685: (0, 11),
}


def _reactive_keycode_map():
    """evdev keycode -> (row, col) for this keyboard."""
    return dict(KEYCODE_CELLS)


def make_reactive(color="44FF00", life=3.0):
    """Keys light up when pressed and fade out over `life` seconds. Reads
    physical key events via evdev and maps them with OpenRazer's key table.
    Default colour is Razer green. Transparent where no recent press."""
    import threading
    import glob
    try:
        import evdev
    except ImportError:
        sys.exit("reactive needs python-evdev: sudo pacman -S python-evdev (Arch) / sudo dnf install python3-evdev (Fedora)")

    rgb_on = np.array([int(color[i:i+2], 16) for i in (0, 2, 4)], dtype=float)
    code_map = _reactive_keycode_map()
    born = {"arr": None}                 # set lazily once we know matrix size

    # keyd remaps the bottom-row modifiers (see /etc/keyd/default.conf) and
    # re-emits the *target* code, so the event we read no longer matches the
    # physical key pressed. We map each emitted code straight to the physical
    # key's matrix cell. We can't use OpenRazer's code_map for these: its
    # bottom-row labels don't account for the Fn key between Ctrl and Win, so
    # everything from Win rightward is shifted one column. These cells are the
    # *physical* LED positions (Ctrl,Fn,Super,Alt = cols 1,2,3,4 on row 5).
    # Cells below are verified physical LED positions (probed one-by-one):
    #   physical Ctrl  (keyd emits Alt)   -> Ctrl LED   (5,1)
    #   physical Win   (keyd emits Ctrl)  -> Super LED  (5,3)
    #   physical Alt   (keyd emits Meta)  -> Alt LED    (5,5)
    e = evdev.ecodes
    CELL_OVERRIDE = {
        e.KEY_LEFTALT:  (5, 1),   # physical Ctrl
        e.KEY_LEFTCTRL: (5, 3),   # physical Win/Super
        e.KEY_LEFTMETA: (5, 5),   # physical Alt
    }

    # Find the device that actually emits keystrokes. A remapper like keyd
    # grabs the physical keyboard and re-emits via a virtual device, so prefer
    # that; otherwise fall back to any readable keyboard (incl. the Razer node).
    kbds, virt = [], []
    for path in evdev.list_devices():
        try:
            d = evdev.InputDevice(path)
        except OSError:
            continue                     # no permission (need 'input' group)
        if evdev.ecodes.KEY_A in d.capabilities().get(evdev.ecodes.EV_KEY, []):
            (virt if "keyd" in d.name.lower() else kbds).append(path)
    paths = virt or kbds
    if not paths:
        sys.exit("no readable keyboard found — is your user in the 'input' group?")

    def reader(path):
        try:
            dev = evdev.InputDevice(path)
        except OSError:
            return                       # missing perms or unplugged
        for ev in dev.read_loop():       # blocks; runs in a daemon thread
            if ev.type == evdev.ecodes.EV_KEY and ev.value == 1:  # key down
                rc = CELL_OVERRIDE.get(ev.code) or code_map.get(ev.code)
                if rc and born["arr"] is not None:
                    r, c = rc
                    if r < born["arr"].shape[0] and c < born["arr"].shape[1]:
                        born["arr"][r, c] = time.time()
                        _wake.set()          # light it now, even from idle

    for p in paths:
        threading.Thread(target=reader, args=(p,), daemon=True).start()

    def layer(t, R, C):
        if born["arr"] is None:
            born["arr"] = np.full(R.shape, -1e9)
        alpha = np.clip(1.0 - (time.time() - born["arr"]) / life, 0.0, 1.0)
        return rgb_on * alpha[..., None], alpha
    return layer


LAYER_FACTORIES = {
    "wave": lambda a: make_wave(),
    "aurora": lambda a: make_aurora(),
    "bands": lambda a: make_bands(),
    "breath": lambda a: make_breath(),
    "reactive": lambda a: make_reactive(color=a or "44FF00"),
    "starlight": lambda a: make_starlight(color=a or None),
    "static": lambda a: make_static(a or "ffffff"),
    "wallpaper": lambda a: make_wallpaper(),
}


def build_layer(spec):
    name, _, arg = spec.partition(":")
    if name not in LAYER_FACTORIES:
        sys.exit(f"unknown layer '{name}'. choices: {', '.join(LAYER_FACTORIES)}")
    return LAYER_FACTORIES[name](arg)


def _show(kbd, out, rows, cols):
    """Send a frame (None = all off). False if the keyboard didn't take it."""
    if out is None:
        out = np.zeros((rows, cols, 3), dtype=int)
    try:
        kbd.frame(out)
        return True
    except bladehid.BladeError as e:
        print(f"keyboard: {e}", file=sys.stderr, flush=True)
        kbd.hid.close()
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("layers", nargs="+", help="layers bottom->top, e.g. wave starlight")
    ap.add_argument("--fps", type=float, default=15.0)
    ap.add_argument("--battery", nargs="+", metavar="LAYER",
                    help="layer stack to use while on battery, e.g. wallpaper reactive")
    args = ap.parse_args()

    # One at a time: two copies fight over the matrix and the keys flicker
    # (a nested niri started from a terminal runs the autostart again).
    try:
        with open(PIDFILE) as f:
            other = int(f.read().strip())
        with open(f"/proc/{other}/cmdline", "rb") as f:
            if b"razer-fx" in f.read() and other != os.getpid():
                sys.exit(f"razer-fx already running (pid {other})")
    except (OSError, ValueError):
        pass

    kbd = bladehid.Keyboard()
    try:
        bladehid.control_node()
    except bladehid.BladeError as e:
        sys.exit(str(e))
    rows, cols = kbd.ROWS, kbd.COLS
    R, C = np.meshgrid(np.arange(rows), np.arange(cols), indexing="ij")
    R, C = R.astype(float), C.astype(float)
    # Built once per spec, so a layer in both stacks (reactive) is one
    # instance: one set of key readers, and its fade carries across a switch.
    built = {}

    def stack(specs):
        for s in specs:
            if s not in built:
                built[s] = build_layer(s)
        return [built[s] for s in specs]

    ac_layers = stack(args.layers)
    bat_layers = stack(args.battery) if args.battery else ac_layers
    _install_signal_pause()
    _watch_events()
    with open(PIDFILE, "w") as f:           # so hypridle can signal us by PID
        f.write(str(os.getpid()))
    print(f"Blade keyboard: {rows}x{cols}, layers={args.layers}, "
          f"battery={args.battery or args.layers}, {args.fps:g} fps. "
          f"pid {os.getpid()} -> {PIDFILE}. Ctrl-C to stop.")

    frame = 1.0 / args.fps
    t0 = time.time()
    blanked = False
    last = None                              # the frame on the keys now
    try:
        while True:
            _wake.clear()
            # Pause (blank, ~0 CPU) while the lid is shut or an idle daemon
            # has signalled SIGUSR1 (e.g. screen blanked). Resume on open/SIGUSR2.
            if not lid_is_open() or _paused["on"]:
                if not blanked:
                    _show(kbd, None, rows, cols); blanked = True
                    last = None
                # Lid-open (the lid switch) and SIGUSR2 both wake us.
                _wake.wait()
                continue
            blanked = False
            layers = ac_layers if on_ac() else bat_layers
            t = time.time() - t0
            out = np.zeros((rows, cols, 3))
            for layer in layers:
                rgb, alpha = layer(t, R, C)
                a = alpha[..., None]
                out = out * (1 - a) + rgb * a
            out = np.clip(out, 0, 255).astype(int)
            if last is None or not np.array_equal(out, last):
                # A failed send (e.g. mid-resume) leaves `last` stale, so
                # the frame is simply sent again next time round.
                if _show(kbd, out, rows, cols):
                    last = out
                time.sleep(frame)
            elif any(getattr(l, "animated", False) for l in layers):
                time.sleep(frame)
            else:
                # Still: nothing to draw until a key, the lid, a power
                # change or a signal (incl. SIGHUP = new wallpaper).
                _wake.wait()
    except (KeyboardInterrupt, _Stop):
        _show(kbd, None, rows, cols)
        try:
            kbd.static(0, 0, 0)
        except bladehid.BladeError:
            pass
        print("\nstopped.")
    finally:
        try:
            os.remove(PIDFILE)
        except OSError:
            pass


if __name__ == "__main__":
    main()
