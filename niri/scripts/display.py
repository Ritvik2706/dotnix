#!/usr/bin/env python3
"""display.py — the external screen (a TV, a projector): how it is used.

The island's Displays page (Mod+Shift+O) is its face; this does the work, so
the page only reads `status` and sends `set`.

    display.py status            what the page shows, as JSON
    display.py set KEY VALUE     change one thing, apply it, remember it
    display.py hotplug           a screen came or went: put back what it had
    display.py rescue            the laptop panel on, now (Mod+Ctrl+O)

    KEY      VALUE
    layout   laptop | extend | mirror | screen     (laptop only / both / mirrored / big screen only)
    mode     WxH                                   resolution (the best refresh for it)
    rate     HZ                                    refresh for the current resolution (e.g. 50.000)
    scale    1 | 1.25 | 1.5 | 2
    pos      above | left | right | below          where it is, from the laptop
    sound    follow | screen | laptop              read by sound-follows.py
    awake    0 | 1                                 keep awake while connected (the island holds it)
    gpu      intel | nvidia                        render on it: restarts niri (gpu.sh), windows come back
    popup    0 | 1                                 open the page when a screen connects

Every screen is remembered by its EDID name (make model serial), so the
projector gets its own settings back next time and the TV keeps its own.
They are transient niri settings (`niri msg output`): outputs.kdl stays the
default, and `hotplug` re-applies them after a niri restart.

Testing without a screen: put a `niri msg -j outputs` JSON in
$XDG_RUNTIME_DIR/display-fake.json and this reads that instead, and applies
changes to that file only (niri, the mirror and the sound are left alone).
Delete the file to go back.

Safety: whenever no external screen is lit, the laptop panel is turned back on
(otherwise unplugging in "screen only" would leave no screen at all).
"""
import json, os, shutil, subprocess, sys

LAPTOP = "eDP-1"                         # set from niri below: eDP-1 or eDP-2 by GPU load order
LAPTOP_LOGICAL = (1600, 900)             # 2560x1440 at 1.6, if it is off and niri can't say
STATE = os.path.expanduser("~/.local/state/dotnix/displays.json")
RUNTIME = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "display-applied")
SCALES = [1.0, 1.25, 1.5, 2.0]
DEFAULT_PREFS = {"sound": "follow", "awake": False, "popup": True}
MIRROR_RE = "wl-mirror"
HERE = os.path.dirname(os.path.abspath(__file__))
FAKE = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "display-fake.json")


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=8).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def faking():
    return os.path.exists(FAKE)


def laptop_name():
    for name in outputs():
        if name.startswith("eDP"):
            return name
    return LAPTOP


def outputs():
    if faking():
        with open(FAKE) as f:
            return json.load(f)
    try:
        return json.loads(run("niri", "msg", "-j", "outputs")) or {}
    except ValueError:
        return {}


def output_id(o):
    return " ".join(x or "Unknown" for x in (o.get("make"), o.get("model"), o.get("serial")))


def external(outs):
    """The external screen niri sees (lit or not), or None."""
    for name, o in sorted(outs.items()):
        if not name.startswith("eDP"):
            return o
    return None


def load():
    try:
        with open(STATE) as f:
            s = json.load(f)
    except (OSError, ValueError):
        s = {}
    s.setdefault("prefs", {})
    for k, v in DEFAULT_PREFS.items():
        s["prefs"].setdefault(k, v)
    s.setdefault("screens", {})
    return s


def save(s):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f, indent=2)
    os.replace(tmp, STATE)


def screen_cfg(s, ext):
    c = s["screens"].setdefault(output_id(ext), {})
    c.setdefault("layout", "extend")
    c.setdefault("pos", "above")
    return c


def mirror_running():
    return subprocess.run(["pgrep", "-x", MIRROR_RE], capture_output=True).returncode == 0


def mirror(on, ext_name=None):
    if faking():
        return
    if on and not mirror_running() and ext_name:
        # Through niri, so it outlives whoever asked.
        run("niri", "msg", "action", "spawn", "--", "wl-mirror", "--fullscreen-output", ext_name, LAPTOP)
    elif not on and mirror_running():
        run("pkill", "-x", MIRROR_RE)


def niri_out(name, *action):
    if faking():
        return fake_out(name, *action)
    run("niri", "msg", "output", name, *action)


def fake_out(name, what, *args):
    """niri msg output, played out on the fake file: enough to see the page follow."""
    outs = outputs()
    o = outs.get(name)
    if not o:
        return
    lg = o.get("logical") or {"x": 0, "y": 0, "scale": 1}
    if what == "off":
        o["saved_mode"], o["current_mode"], o["logical"] = o.get("current_mode"), None, None
    elif what == "on" and o.get("current_mode") is None:
        o["current_mode"] = o.pop("saved_mode", None) or 0
        o["logical"] = lg
    elif what == "mode":
        res, hz = args[0].split("@")
        w, h = (int(x) for x in res.split("x"))
        for i, m in enumerate(o["modes"]):
            if (m["width"], m["height"]) == (w, h) and abs(m["refresh_rate"] - float(hz) * 1000) < 2:
                o["current_mode"] = i
    elif what == "scale":
        lg["scale"] = float(args[0])
    elif what == "position":
        lg["x"], lg["y"] = int(args[1]), int(args[2])
    if o.get("current_mode") is not None:
        m = o["modes"][o["current_mode"]]
        lg["width"], lg["height"] = round(m["width"] / lg["scale"]), round(m["height"] / lg["scale"])
        o["logical"] = lg
    with open(FAKE, "w") as f:
        json.dump(outs, f)


def fmt_rate(mhz):
    hz = mhz / 1000
    return f"{hz:.0f}" if abs(hz - round(hz)) < 0.005 else f"{hz:.2f}"


def place(pos, outs):
    """Lay the two screens out: the external `pos` of the laptop, centred on it."""
    ext = external(outs)
    if not ext or not ext.get("logical"):
        return
    ew, eh = ext["logical"]["width"], ext["logical"]["height"]
    lap = (outs.get(LAPTOP) or {}).get("logical")
    lw, lh = (lap["width"], lap["height"]) if lap else LAPTOP_LOGICAL
    if pos in ("above", "below"):
        W = max(ew, lw)
        ex, lx = (W - ew) // 2, (W - lw) // 2
        ey, ly = (0, eh) if pos == "above" else (lh, 0)
    else:
        H = max(eh, lh)
        ey, ly = (H - eh) // 2, (H - lh) // 2
        ex, lx = (0, ew) if pos == "left" else (lw, 0)
    # niri refuses a position that overlaps another screen and places that one
    # automatically instead, so the laptop steps out of the way first: going
    # from "above" to "left", the projector's new place crosses the laptop's old one.
    niri_out(LAPTOP, "position", "set", "100000", "100000")
    niri_out(ext["name"], "position", "set", str(ex), str(ey))
    niri_out(LAPTOP, "position", "set", str(lx), str(ly))
    # Never leave the laptop parked out there (a command that failed): the
    # pointer could no longer reach it. niri's own placement is always adjacent.
    lap = (outputs().get(LAPTOP) or {}).get("logical")
    if lap and lap["x"] >= 50000:
        niri_out(LAPTOP, "position", "auto")


def fit_scale(rows):
    """The biggest offered scale that still leaves at least 1080 logical rows."""
    return max([x for x in SCALES if rows / x >= 1080 - 0.5] or [1.0])


def apply_mode(ext, c):
    """The remembered resolution and refresh, if this screen still offers them."""
    want = c.get("mode")
    if not want:
        return
    w, h = (int(x) for x in want.split("x"))
    rates = [m["refresh_rate"] for m in ext.get("modes", []) if (m["width"], m["height"]) == (w, h)]
    if not rates:
        return
    r = c.get("rate")
    mhz = min(rates, key=lambda x: abs(x - r * 1000)) if r else max(rates)
    cur = ext["modes"][ext["current_mode"]] if ext.get("current_mode") is not None else None
    if not cur or (cur["width"], cur["height"], cur["refresh_rate"]) != (w, h, mhz):
        niri_out(ext["name"], "mode", f"{w}x{h}@{mhz / 1000:.3f}")


def apply_layout(ext, c):
    layout = c["layout"]
    name = ext["name"]
    if layout == "laptop":
        mirror(False)
        niri_out(LAPTOP, "on")
        niri_out(name, "off")
        return
    niri_out(name, "on")
    niri_out(LAPTOP, "off" if layout == "screen" else "on")
    mirror(layout == "mirror" and shutil.which("wl-mirror"), name)


def apply_all(s, ext):
    c = screen_cfg(s, ext)
    apply_layout(ext, c)
    if c["layout"] == "laptop":
        return
    apply_mode(ext, c)
    if c.get("scale"):
        niri_out(ext["name"], "scale", str(c["scale"]))
    place(c["pos"], outputs())


def safety(outs=None):
    """No external screen lit: the laptop must be."""
    outs = outs or outputs()
    lit = any(o.get("current_mode") is not None for n, o in outs.items() if not n.startswith("eDP"))
    lap = outs.get(LAPTOP)
    if not lit and lap and lap.get("current_mode") is None:
        niri_out(LAPTOP, "on")
    if not lit:
        mirror(False)


def gpu_now():
    return run(os.path.join(HERE, "gpu.sh"), "now") or "intel"


def sound_now():
    if faking():
        return
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sound-follows.py")
    run(script, "--once")


def status():
    s = load()
    outs = outputs()
    ext = external(outs)
    p = s["prefs"]
    st = {
        "ext": bool(ext), "sound": p["sound"], "awake": bool(p["awake"]), "popup": bool(p["popup"]),
        "mirror_ok": bool(shutil.which("wl-mirror")),
        "laptop_on": (outs.get(LAPTOP) or {}).get("current_mode") is not None,
        "gpu": gpu_now(),
    }
    if not ext:
        return st
    c = screen_cfg(s, ext)
    model = (ext.get("model") or "").strip()
    make = (ext.get("make") or "").split(",")[0].split(" ")[0]
    # The model says it best ("EPSON PJ", "HISENSE"), unless it is only a code ("0x0A67").
    st["name"] = model if model and not model.lower().startswith("0x") else " ".join(x for x in (make, model) if x) or ext["name"]
    st["id"] = output_id(ext)
    st["connector"] = ext["name"]
    st["layout"] = c["layout"]
    st["pos"] = c["pos"]
    modes = ext.get("modes", [])
    cur = modes[ext["current_mode"]] if ext.get("current_mode") is not None else None
    # Resolutions: biggest first, one each; refreshes: those of the current one.
    res, seen = [], set()
    for m in sorted(modes, key=lambda m: (-m["width"] * m["height"], -m["refresh_rate"])):
        k = (m["width"], m["height"])
        if k not in seen:
            seen.add(k)
            res.append({"label": f"{k[0]}×{k[1]}", "value": f"{k[0]}x{k[1]}", "preferred": False,
                        "on": bool(cur) and (cur["width"], cur["height"]) == k})
    for m in modes:
        if m.get("is_preferred"):
            for r in res:
                if r["value"] == f"{m['width']}x{m['height']}":
                    r["preferred"] = True
    # Six at most, the one in use always among them.
    shown = res[:6]
    on = next((r for r in res if r["on"]), None)
    if on and on not in shown:
        shown[-1] = on
    st["modes"] = shown
    rates = []
    if cur:
        for mhz in sorted({m["refresh_rate"] for m in modes if (m["width"], m["height"]) == (cur["width"], cur["height"])}, reverse=True):
            rates.append({"label": f"{fmt_rate(mhz)} Hz", "value": f"{mhz / 1000:.3f}", "on": mhz == cur["refresh_rate"]})
    # Four at most (one row), the one in use always among them.
    shown_r = rates[:4]
    on_r = next((r for r in rates if r["on"]), None)
    if on_r and on_r not in shown_r:
        shown_r[-1] = on_r
    st["rates"] = shown_r
    lg = ext.get("logical") or {}
    sc = lg.get("scale") or c.get("scale") or 1
    st["scale"] = sc
    st["scales"] = [{"label": f"{x:g}×", "value": f"{x:g}", "on": abs(x - sc) < 0.01} for x in SCALES]
    parts = []
    if cur:
        parts.append(f"{cur['width']}×{cur['height']} · {fmt_rate(cur['refresh_rate'])} Hz")
    if lg:
        parts.append(f"looks like {lg['width']}×{lg['height']}")
    st["summary"] = " · ".join(parts) if parts else "off"
    return st


def cmd_set(key, val):
    s = load()
    outs = outputs()
    ext = external(outs)
    if key == "gpu":
        if val in ("intel", "nvidia") and val != gpu_now() and not faking():
            # Through niri, so the restart isn't cut short when the island goes with it.
            run("niri", "msg", "action", "spawn", "--", os.path.join(HERE, "gpu.sh"), "restart", val)
        return
    if key in ("sound", "awake", "popup"):
        s["prefs"][key] = (val in ("1", "true", "on")) if key != "sound" else val
        save(s)
        if key == "sound":
            sound_now()
        return
    if not ext:
        return
    c = screen_cfg(s, ext)
    if key == "layout":
        c["layout"] = val
        save(s)
        apply_all(s, ext)
        sound_now()
    elif key == "mode":
        # A new resolution gets the scale that fits it (about 1080 logical
        # rows, like the laptop and the TV), not the old one: 4K at the HDMI
        # default of 1× was a 3840x2160 desktop with everything half size.
        # Picking a scale afterwards still overrides it.
        c["mode"], c["rate"] = val, None
        c["scale"] = fit_scale(int(val.split("x")[1]))
        save(s)
        apply_mode(ext, c)
        niri_out(ext["name"], "scale", f"{c['scale']:g}")
        place(c["pos"], outputs())
    elif key == "rate":
        cur = ext["modes"][ext["current_mode"]] if ext.get("current_mode") is not None else None
        if cur:
            c["mode"], c["rate"] = f"{cur['width']}x{cur['height']}", float(val)
            save(s)
            apply_mode(ext, c)
    elif key == "scale":
        c["scale"] = float(val)
        save(s)
        niri_out(ext["name"], "scale", val)
        place(c["pos"], outputs())
    elif key == "pos":
        c["pos"] = val
        save(s)
        place(val, outs)


def cmd_hotplug():
    """Put back a screen's settings once per (niri session, screen); keep a screen lit."""
    outs = outputs()
    ext = external(outs)
    key = os.environ.get("NIRI_SOCKET", "") + "|" + (output_id(ext) if ext else "-")
    try:
        with open(RUNTIME) as f:
            last = f.read()
    except OSError:
        last = ""
    if key != last:
        with open(RUNTIME, "w") as f:
            f.write(key)
        if ext:
            s = load()
            c = screen_cfg(s, ext)
            # "Laptop only" is a moment's choice, not what a screen should come back as; and
            # "Screen only" never comes back by itself: a TV switched off with the cable in
            # still looks connected, and the laptop would go dark with nothing to see.
            if c["layout"] in ("laptop", "screen"):
                c["layout"] = "extend"
            save(s)
            apply_all(s, ext)
            sound_now()
        elif gpu_now() == "nvidia" and not faking():
            run("notify-send", "-a", "Displays", "Still on NVIDIA graphics",
                "The screen is gone: Mod+Shift+O → Graphics → Intel saves battery (the desktop restarts).")
    elif ext and ext.get("current_mode") is None:
        # Already put back this session, yet plugged in and dark: something
        # else switched it off (on a replug, an output-management client did,
        # ~0.1 s after niri lit it, and the projector said "No signal"). Light
        # it again unless "Laptop only" was asked for. At most a few times per
        # screen and session, so a client that keeps doing it can't ping-pong.
        c = screen_cfg(load(), ext)
        tries = RUNTIME + "-relit"
        try:
            with open(tries) as f:
                k, n = f.read().rsplit("|", 1)
                n = int(n) if k == key else 0
        except (OSError, ValueError):
            n = 0
        if c["layout"] != "laptop" and n < 3:
            with open(tries, "w") as f:
                f.write(f"{key}|{n + 1}")
            apply_all(load(), ext)
    safety()


def main(argv):
    global LAPTOP
    LAPTOP = laptop_name()
    if len(argv) >= 1 and argv[0] == "status":
        print(json.dumps(status()))
    elif len(argv) == 3 and argv[0] == "set":
        cmd_set(argv[1], argv[2])
        safety()
        print(json.dumps(status()))
    elif argv[:1] == ["rescue"]:
        s, ext = load(), external(outputs())
        if ext:
            c = screen_cfg(s, ext)
            if c["layout"] in ("screen", "laptop"):
                c["layout"] = "extend"
                save(s)
            apply_all(s, ext)
        niri_out(LAPTOP, "on")
    elif argv[:1] == ["hotplug"]:
        cmd_hotplug()
        print(json.dumps(status()))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
