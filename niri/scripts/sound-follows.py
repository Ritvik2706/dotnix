#!/usr/bin/env python3
"""sound-follows.py — the sound goes where you are.

Focus on the laptop: its speakers. Focus on the TV: the TV. A fullscreen window
on the TV (a game, a film) keeps the sound there while you work on the laptop.

It follows focus rather than the HDMI port because a TV that's switched off or
unpowered, with the cable still in, keeps reporting itself as connected: waiting
for it to go left the sound on a dead screen.

It only acts when the place changes, so choosing an output by hand sticks until
then, and it leaves anything else alone (Bluetooth headphones). Waits on niri's
and PipeWire's events: no polling.

The island's Displays page can pin it (display.py writes `sound` in
~/.local/state/dotnix/displays.json): "screen" keeps the sound on the TV or
projector while one is up, "laptop" keeps it here, "follow" is the above.
`sound-follows.py --once` places it now and exits (display.py, after a change).
"""
import fcntl, json, os, select, subprocess, sys, time

TV_OUTPUT = "HDMI-A-1"
CARD = "alsa_card.pci-0000_01_00.1"            # the NVIDIA card's HDMI audio
TV_SINK = "alsa_output.pci-0000_01_00.1."
# The laptop's own sound: the internal card's sink that isn't HDMI. Found, not
# named: since the SOF driver (IPC4) it is …skl_hda_dsp_generic.HiFi__Speaker__sink
# (…Headphones__sink with the jack in), where it was …analog-stereo before, and
# the fixed name had quietly stopped this script from ever moving the sound.
LAPTOP_SINK = "alsa_output.pci-0000_00_1f.3"
PREFS = os.path.expanduser("~/.local/state/dotnix/displays.json")
SETTLE = 0.8                 # a burst of events, or the pointer crossing: judge where it lands
NIRI_EVENTS = (b'{"WorkspaceActivated"', b'{"WindowFocusChanged"', b'{"WindowOpenedOrChanged"',
               b'{"WindowClosed"', b'{"WindowLayoutsChanged"')


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def niri(what):
    try:
        return json.loads(run("niri", "msg", "-j", what))
    except ValueError:
        return None


def sinks():
    return [l.split()[1] for l in run("pactl", "list", "short", "sinks").splitlines() if len(l.split()) > 1]


def is_laptop(sink):
    return sink.startswith(LAPTOP_SINK) and "HDMI" not in sink


def ours(sink):
    """A sink this script moves between (not Bluetooth, not something chosen elsewhere)."""
    return is_laptop(sink) or sink.startswith(TV_SINK)


def tv_port():
    """Which of the NVIDIA card's HDMI ports has a screen that takes sound, or None."""
    try:
        cards = json.loads(run("pactl", "-f", "json", "list", "cards"))
    except ValueError:
        return None
    for card in cards:
        if card["name"] == CARD:
            for k, p in sorted(card["ports"].items()):
                if k.startswith("hdmi-output-") and p.get("availability") == "available":
                    return int(k.rsplit("-", 1)[1])
    return None


def tv_profile(n):
    return "hdmi-stereo" if n == 0 else f"hdmi-stereo-extra{n}"


def fullscreen_on_tv(outputs, spaces):
    tv = outputs[TV_OUTPUT].get("logical") or {}
    shown = [s["id"] for s in spaces if s["output"] == TV_OUTPUT and s["is_active"]]
    for w in niri("windows") or []:
        size = (w.get("layout") or {}).get("window_size") or [0, 0]
        if w.get("workspace_id") in shown and size[0] >= tv.get("width", 1 << 30) and size[1] >= tv.get("height", 1 << 30):
            return True
    return False


def pinned():
    try:
        with open(PREFS) as f:
            return json.load(f).get("prefs", {}).get("sound", "follow")
    except (OSError, ValueError, AttributeError):
        return "follow"


def where():
    """Where the sound belongs now, "tv" or "laptop", or None if niri can't say."""
    outputs, spaces = niri("outputs"), niri("workspaces")
    if outputs is None or spaces is None:
        return None
    lit = TV_OUTPUT in outputs and outputs[TV_OUTPUT].get("current_mode") is not None
    if not lit or tv_port() is None:
        return "laptop"
    pin = pinned()
    if pin in ("screen", "laptop"):
        return "tv" if pin == "screen" else "laptop"
    focused = next((s["output"] for s in spaces if s["is_focused"]), None)
    return "tv" if focused == TV_OUTPUT or fullscreen_on_tv(outputs, spaces) else "laptop"


def send_to(place):
    if place == "tv":
        n = tv_port()
        if n is None:
            return
        sink = TV_SINK + tv_profile(n)
        if sink not in sinks():
            run("pactl", "set-card-profile", CARD, "output:" + tv_profile(n))
            time.sleep(0.6)
    else:
        sink = next((x for x in sinks() if is_laptop(x)), None)
        if not sink:
            return
    run("pactl", "set-default-sink", sink)
    for line in run("pactl", "list", "short", "sink-inputs").splitlines():
        run("pactl", "move-sink-input", line.split()[0], sink)


def main():
    if sys.argv[1:] == ["--once"]:
        want = where()
        if want and ours(run("pactl", "get-default-sink")):
            send_to(want)
        return
    lock = open(os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "sound-follows.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return
    place = None

    def apply():
        nonlocal place
        want = where()
        if want is None or want == place:
            return
        place = want
        if ours(run("pactl", "get-default-sink")):
            send_to(want)

    while True:
        procs = [subprocess.Popen(c, stdout=subprocess.PIPE) for c in
                 (["niri", "msg", "-j", "event-stream"], ["pactl", "subscribe"])]
        fds = [p.stdout.fileno() for p in procs]
        apply()
        due, alive = None, True
        while alive:
            wait = None if due is None else max(0, due - time.monotonic())
            ready, _, _ = select.select(fds, [], [], wait)
            for fd in ready:
                data = os.read(fd, 65536)
                if not data:
                    alive = False
                elif b"on card" in data or any(e in data for e in NIRI_EVENTS):
                    due = time.monotonic() + SETTLE
            if due is not None and time.monotonic() >= due:
                due = None
                apply()
        for p in procs:
            p.kill()
            p.wait()
        time.sleep(2)            # niri or PipeWire restarted: listen again


if __name__ == "__main__":
    main()
