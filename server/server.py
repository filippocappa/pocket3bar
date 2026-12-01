#!/usr/bin/env python3
"""Pocket 3 webcam-mode control panel.

Talks to the camera's standard UVC controls over USB (via the small IOKit helper
`uvcctl`), so it works while the camera is plugged in as a webcam.

  python3 server.py            then open http://localhost:8765

Gimbal note: the Pocket 3 only holds a commanded pan/tilt while it keeps
receiving it, so a background thread re-sends the target ~6x/second while
"hold" is on. Releasing lets the camera return to its own follow behaviour.
"""

import base64
import json
import math
import os
import re
import select
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
UVCCTL = os.environ.get("POCKET3_UVCCTL", os.path.join(HERE, "uvcctl"))   # tests swap in a fake
# Presets live outside the code folder (which may be inside the signed app bundle).
DATA_DIR = os.environ.get("POCKET3_DATA",
                          os.path.expanduser("~/Library/Application Support/Pocket3Bar"))
PRESETS_FILE = os.path.join(DATA_DIR, "presets.json")
SHOTS_DIR = os.path.join(DATA_DIR, "shots")   # a small picture of each saved shot
PORT = int(os.environ.get("PORT", "8765"))

CT, XU = 1, 6                    # camera terminal / extension unit entity ids
ZOOM, PANTILT, ROLL = 11, 13, 15  # UVC selectors
FOCUS, AUTOFOCUS = 6, 8           # focus distance (about mm, as UVC defines it: 0 = closest, max = far), autofocus on/off
ARCSEC = 3600
# Pan covers the whole range the camera reports (-35 to 215 on firmware 0504), so one
# move can swing between front (about 0) and selfie (about 180).
DRIFT_LIMIT = 60      # deg: farther than this from the target, after DRIFT_GRACE...
DRIFT_GRACE = 3.0     # s: ...means the camera was turned by hand; stop holding
GLIDE_TIMEOUT = 0.5   # s: a glide speed lapses (eases to a stop) if the page stops renewing it
GLIDE_EASE = 0.25
LENS_SETTLE = 2.0     # s: the camera reports the old zoom/roll for up to ~1 s after a change
MOVE_MIN, MOVE_MAX = 0.6, 3.0   # s: a move to a saved shot takes longer the further it goes
SLOW_MAX = 1800       # s: a cinematic move can take up to half an hour
SLOW_PAUSE = 1.0      # s: still at the first shot before a cinematic move from it sets off

# What Pocket3Bar was tested against. None of the camera's webcam behaviour is documented
# by DJI, so if a firmware update changes the USB release number or the control ranges,
# the menu says so instead of quietly misbehaving. Add a release here once it's tested.
TESTED_FIRMWARE = {"0504"}   # USB bcdDevice, as `uvcctl info` prints it
TESTED_RANGES = {"pan": [-35.0, 215.0], "tilt": [-90.0, 90.0], "zoom": [1.0, 4.0], "roll": [-30, 30]}

_lock = threading.Lock()


class CameraError(Exception):
    pass


HELPER_TIMEOUT = 3   # s: a helper that takes longer is restarted
_helper = None   # a long-running `uvcctl serve`: one request per line, one reply per line


def _stop_helper():
    global _helper
    if _helper:
        _helper.kill()
        _helper.wait()
        for pipe in (_helper.stdin, _helper.stdout):
            try:
                pipe.close()
            except OSError:   # the write side may still hold unflushed bytes for a dead helper
                pass
        _helper = None


def _run(*args):
    """Send one request to the uvcctl helper. Tracking sends ~25 a second, so the helper
    stays running instead of starting a process (and finding the camera) for each one."""
    global _helper
    with _lock:
        if _helper is None or _helper.poll() is not None:
            _stop_helper()
            _helper = subprocess.Popen([UVCCTL, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       text=True, bufsize=1)
        try:
            _helper.stdin.write(" ".join(map(str, args)) + "\n")
            _helper.stdin.flush()
            if not select.select([_helper.stdout], [], [], HELPER_TIMEOUT)[0]:
                raise TimeoutError
            out = _helper.stdout.readline().strip()
            if not out and _helper.poll() is not None:
                raise BrokenPipeError
        except (OSError, TimeoutError):
            _stop_helper()   # hung or died: start a fresh one next time
            raise CameraError("camera not responding")
    if out.startswith("ERR"):
        raise CameraError(out[4:] or "camera not responding")
    return bytes.fromhex(out)


def get(req, sel, n):
    return _run("get", req, CT, sel, n)


def set_ctrl(sel, data: bytes):
    _run("set", CT, sel, data.hex())


def read_ranges():
    pt_min = struct.unpack("<ii", get("82", PANTILT, 8))
    pt_max = struct.unpack("<ii", get("83", PANTILT, 8))
    return {
        "pan": [pt_min[0] / ARCSEC, pt_max[0] / ARCSEC],
        "tilt": [pt_min[1] / ARCSEC, pt_max[1] / ARCSEC],
        "zoom": [struct.unpack("<H", get("82", ZOOM, 2))[0] / 100,
                 struct.unpack("<H", get("83", ZOOM, 2))[0] / 100],
        "roll": [struct.unpack("<h", get("82", ROLL, 2))[0],
                 struct.unpack("<h", get("83", ROLL, 2))[0]],
    }


def untested(firmware, ranges):
    """A warning if this camera doesn't look like the one Pocket3Bar was tested with."""
    if ranges != TESTED_RANGES:
        return ("The camera reports different control ranges than Pocket3Bar was tested with "
                "(a firmware update?). Moves may not behave as expected.")
    if firmware not in TESTED_FIRMWARE:
        return (f"Camera firmware {firmware} hasn't been tested with Pocket3Bar. "
                "If something misbehaves, that's the likely reason.")
    return None


def clamp(v, lo, hi):
    return max(lo, min(hi, v))


def note(msg):
    """One line in Pocket3Bar-server.log, written at once (stdout is a file, so buffered)."""
    import sys
    sys.stderr.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")
    sys.stderr.flush()


class Gimbal:
    def __init__(self):
        self.ranges = None
        self.firmware = None
        self.warning = None   # set when the camera differs from the tested one
        self.target = None   # (pan, tilt) degrees, or None when released
        self.target_time = 0.0
        self.hold = False
        # Glide mode (face tracking): the page sends a speed; the loop eases toward it
        # and moves the target a little on every tick instead of jumping.
        self.cmd_vel = (0.0, 0.0)   # deg/s requested by the page
        self.vel = (0.0, 0.0)       # deg/s actually applied (eased)
        self.vel_time = 0.0         # when the page last sent a speed
        self.ease = GLIDE_EASE
        # Travel (saved shots): pan, tilt, zoom and horizon ease together along a path.
        self.path = None
        # Follow me: where the person was last seen, (pan, tilt, when), to turn back to
        # once they've been out of sight for a moment.
        self.seen = None
        threading.Thread(target=self._loop, daemon=True).start()

    def ensure(self):
        if self.ranges is None:
            ranges, firmware = read_ranges(), _run("info").hex()   # both, or retry next time
            self.firmware, self.warning = firmware, untested(firmware, ranges)
            self.ranges = ranges

    def position(self):
        p, t = struct.unpack("<ii", get("81", PANTILT, 8))
        return p / ARCSEC, t / ARCSEC

    def _send(self, pan, tilt):
        set_ctrl(PANTILT, struct.pack("<ii", round(pan * ARCSEC), round(tilt * ARCSEC)))

    def goto(self, pan, tilt):
        self.ensure()
        pan = clamp(pan, *self.ranges["pan"])
        tilt = clamp(tilt, *self.ranges["tilt"])
        if self.target and abs(pan - self.target[0]) > 90:
            note(f"big turn: pan {self.target[0]:.0f} -> {pan:.0f}, tilt {tilt:.0f}")
        self.target, self.target_time = (pan, tilt), time.time()
        self.cmd_vel = self.vel = (0.0, 0.0)   # a direct move cancels any glide
        self.path = None
        self.hold = True
        self._send(pan, tilt)
        return self.target

    def nudge(self, dpan, dtilt):
        base = self.target or self.position()
        return self.goto(base[0] + dpan, base[1] + dtilt)

    def flip(self):
        """Turn round: front to selfie or back, keeping the tilt."""
        pan, tilt = self.target or self.position()
        return self.goto(pan + 180 if pan <= 90 else pan - 180, tilt)

    def glide(self, vpan, vtilt, ease=None):
        """Set a pan/tilt speed in deg/s; it lapses if not renewed within GLIDE_TIMEOUT.
        `ease` (s) is how gently speed changes: the face tracker asks for a quicker one
        than the joystick, so it keeps up."""
        if self.target is None:
            self.ensure()
            p, t = self.position()
            self.target, self.target_time = (p, t), time.time()
            self.hold = True
        self.path = None
        self.cmd_vel = (vpan, vtilt)
        self.ease = clamp(ease, 0.05, 1.0) if ease else GLIDE_EASE
        self.vel_time = time.time()

    def release(self):
        self.hold = False
        self.target = None
        self.path = None
        self.cmd_vel = self.vel = (0.0, 0.0)

    def _end(self, pan=None, tilt=None, zoom=None, roll=None):
        """Where a move ends, clamped to the camera; anything not given stays as it is now."""
        self.ensure()
        r = self.ranges
        p0, t0 = self.target or self.position()
        return {"pan": clamp(p0 if pan is None else pan, *r["pan"]),
                "tilt": clamp(t0 if tilt is None else tilt, *r["tilt"]),
                "zoom": clamp(zoom_now() if zoom is None else zoom, *r["zoom"]),
                "roll": clamp(int(roll_now() if roll is None else roll), *r["roll"])}

    def travel(self, pan=None, tilt=None, zoom=None, roll=None, dur=None, then=None):
        """Ease to a saved shot: slow to start, quicker in the middle, slow to arrive,
        with zoom and horizon changing along the way instead of jumping. `dur` (s) makes
        it a cinematic move that takes that long; `then` = (end, dur) is a second move
        that sets off from there after a short pause (a slow move from one shot to another)."""
        end = self._end(pan, tilt, zoom, roll)
        p0, t0 = self.target or self.position()
        start = {"pan": p0, "tilt": t0, "zoom": zoom_now(), "roll": roll_now()}
        if dur is None:
            dur = clamp(MOVE_MIN + math.hypot(end["pan"] - p0, end["tilt"] - t0) / 70
                        + abs(end["zoom"] - start["zoom"]) * 0.3, MOVE_MIN, MOVE_MAX)
        else:
            dur = clamp(float(dur), MOVE_MIN, SLOW_MAX)
        self.cmd_vel = self.vel = (0.0, 0.0)
        self.target, self.target_time = (p0, t0), time.time()
        self.hold = True
        self.path = {"from": start, "to": end, "t0": time.time(), "dur": dur, "zoom": None, "roll": None,
                     "then": then, "slow": dur > MOVE_MAX}
        if dur > MOVE_MAX:
            note(f"cinematic move over {dur:.0f} s to pan {end['pan']:.0f} tilt {end['tilt']:.0f} zoom {end['zoom']:.1f}")
        return end

    def _next_leg(self, path, now):
        """The first move of a shot-to-shot cinematic move arrived: hold still a moment, then go."""
        end, dur = path["then"]
        start = {"pan": path["to"]["pan"], "tilt": path["to"]["tilt"], "zoom": zoom_now(), "roll": roll_now()}
        self.path = {"from": start, "to": end, "t0": now + SLOW_PAUSE, "dur": clamp(float(dur), MOVE_MIN, SLOW_MAX),
                     "zoom": path["zoom"], "roll": path["roll"], "then": None, "slow": True}
        note(f"cinematic move over {self.path['dur']:.0f} s to pan {end['pan']:.0f} tilt {end['tilt']:.0f}")

    def lens_moved(self, key):
        """Zoom or horizon was set by hand mid-move: leave that one alone from now on."""
        path = self.path
        if path:
            path["to"].pop(key, None)
            if path.get("then"):
                path["then"][0].pop(key, None)

    def _follow(self, path, now):
        k = max(0.0, min(1.0, (now - path["t0"]) / path["dur"]))
        e = (1 - math.cos(math.pi * k)) / 2
        at = {key: path["from"][key] + (v - path["from"][key]) * e for key, v in list(path["to"].items())}
        if self.path is not path:   # cancelled meanwhile by a direct move
            return
        self.target, self.target_time = (at["pan"], at["tilt"]), now
        if "zoom" in at:
            z = round(at["zoom"], 2)
            # Slow moves zoom in the camera's smallest steps, so a push-in doesn't jump.
            step = 0.01 if path.get("slow") else 0.02
            if path["zoom"] is None or abs(z - path["zoom"]) >= step - 1e-9 or (k >= 1 and z != path["zoom"]):
                set_zoom(z)
                path["zoom"] = z
        if "roll" in at:
            rl = round(at["roll"])
            if rl != path["roll"]:
                set_roll(rl)
                path["roll"] = rl
        if k >= 1:
            if path.get("then"):
                self._next_leg(path, now)
            else:
                self.path = None

    def _loop(self):
        last_check = 0.0
        last = time.time()
        while True:
            now = time.time()
            dt, last = min(now - last, 0.2), now
            gliding = False
            if self.hold and self.target:
                try:
                    # If the camera was turned by hand (say front <-> selfie on the camera),
                    # stop holding, or we'd drag it back. Moves get time to arrive first.
                    if now - last_check > 1.0 and now - self.target_time > DRIFT_GRACE:
                        last_check = now
                        at = self.position()
                        if abs(at[0] - self.target[0]) > DRIFT_LIMIT:
                            note(f"released: the camera is at pan {at[0]:.1f} tilt {at[1]:.1f}, "
                                 f"held at {self.target[0]:.1f} {self.target[1]:.1f} (turned by hand?)")
                            self.release()
                            continue
                    path = self.path
                    if path:
                        self._follow(path, now)
                        gliding = True
                    cmd = self.cmd_vel if now - self.vel_time < GLIDE_TIMEOUT else (0.0, 0.0)
                    a = min(1.0, dt / self.ease)          # ease speed changes in and out
                    v = tuple(o + (c - o) * a for o, c in zip(self.vel, cmd))
                    self.vel = tuple(0.0 if abs(x) < 0.05 else x for x in v)
                    if self.vel != (0.0, 0.0) and self.target:
                        self.target = (clamp(self.target[0] + self.vel[0] * dt, *self.ranges["pan"]),
                                       clamp(self.target[1] + self.vel[1] * dt, *self.ranges["tilt"]))
                        gliding = True
                    if self.target:
                        self._send(*self.target)
                except Exception:
                    pass
            time.sleep(0.04 if gliding else 0.16)


gimbal = Gimbal()


def load_presets():
    try:
        with open(PRESETS_FILE) as f:
            return json.load(f)
    except Exception:
        return {}


def save_presets(p):
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(PRESETS_FILE, "w") as f:
        json.dump(p, f, indent=2)


# Last zoom/roll asked for, and when. The camera takes a moment to report a new value
# (zoom passes through in-between values on the way), so for a short while state()
# reports what was asked for; otherwise sliders jump back and forth when let go.
lens_cmd = {}


def set_zoom(z):
    set_ctrl(ZOOM, struct.pack("<H", round(z * 100)))
    lens_cmd["zoom"] = (round(z, 2), time.time())


def set_roll(r):
    # With nothing holding it, a horizon change makes the Pocket 3 swing back to its own
    # front (seen on firmware 0504: released at pan 180, roll -1 -> -2 turned it to 0).
    # Pointing it where it already is, straight after, keeps it there.
    at = gimbal.position() if gimbal.target is None else None
    set_ctrl(ROLL, struct.pack("<h", int(r)))
    lens_cmd["roll"] = (int(r), time.time())
    if at:
        gimbal._send(*at)


def lens(key, actual, tol):
    c = lens_cmd.get(key)
    if c and time.time() - c[1] < LENS_SETTLE and abs(actual - c[0]) > tol:
        return c[0]
    return actual


def zoom_now():
    return lens("zoom", struct.unpack("<H", get("81", ZOOM, 2))[0] / 100, 0.015)


def roll_now():
    return lens("roll", struct.unpack("<h", get("81", ROLL, 2))[0], 0)


def thumb_file(slot):
    return os.path.join(SHOTS_DIR, f"{int(slot)}.jpg")


def drop_thumb(slot):
    try:
        os.remove(thumb_file(slot))
    except OSError:
        pass


def presets_with_thumbs():
    """Saved shots, each with a `thumb` version (file time) when it has a picture."""
    p = load_presets()
    for k, v in p.items():
        try:
            v["thumb"] = int(os.path.getmtime(thumb_file(k)) * 1000)
        except (OSError, ValueError):
            pass
    return p


def state():
    gimbal.ensure()
    pan, tilt = gimbal.position()
    path = gimbal.path   # while travelling to a shot, report where it's going
    target = (path["to"]["pan"], path["to"]["tilt"]) if path else gimbal.target
    return {
        "connected": True,
        "pan": round(pan, 1), "tilt": round(tilt, 1),
        "zoom": zoom_now(),
        "roll": roll_now(),
        "hold": gimbal.hold,
        "facing": "selfie" if pan > 90 else "front",
        "target": [round(x, 2) for x in target] if target else None,
        "moving": path is not None,
        # A cinematic move: how long it takes and how much of it is left (s).
        "slow": {"dur": round(path["dur"] + (path["then"][1] if path.get("then") else 0)),
                 "left": round(max(0, path["t0"] + path["dur"] - time.time())
                               + (path["then"][1] + SLOW_PAUSE if path.get("then") else 0))}
                if path and (path.get("slow") or path.get("then")) else None,
        "ranges": gimbal.ranges,
        "firmware": gimbal.firmware,
        "warning": gimbal.warning,
        "presets": presets_with_thumbs(),
    }


focus_before = None   # where autofocus had the lens before "focus far"


def handle(path, body):
    if path == "/api/state":
        return state()
    if path == "/api/glide":
        # Face tracker: a pan/tilt speed in deg/s, renewed several times a second.
        gimbal.glide(float(body.get("pan", 0)), float(body.get("tilt", 0)),
                     float(body["ease"]) if body.get("ease") else None)
        return {"ok": True}
    if path == "/api/track":
        # Small relative step from the panel's face tracker. Kept light (no full state
        # read) because it is called several times a second.
        t = gimbal.nudge(float(body.get("pan", 0)), float(body.get("tilt", 0)))
        return {"ok": True, "target": t}
    if path == "/api/goto":
        gimbal.goto(float(body["pan"]), float(body["tilt"]))
    elif path == "/api/nudge":
        gimbal.nudge(float(body.get("pan", 0)), float(body.get("tilt", 0)))
    elif path == "/api/seen":
        # Follow me sees the person this far (degrees) off the middle of the picture.
        # Kept light like /api/track: no full state read back.
        base = gimbal.target or gimbal.position()
        gimbal.seen = (base[0] + float(body.get("pan", 0)), base[1] + float(body.get("tilt", 0)), time.time())
        return {"ok": True}
    elif path == "/api/refind":
        # Lost for a moment: back to where they were last seen, if that was lately.
        s = gimbal.seen
        if not s or time.time() - s[2] > float(body.get("within", 600)):
            return {"ok": True, "target": None}
        note(f"lost the person: back to where they were last seen, pan {s[0]:.0f} tilt {s[1]:.0f}")
        return {"ok": True, "target": gimbal.goto(s[0], s[1])}
    elif path == "/api/release":
        note("released: asked by the app")
        gimbal.release()
    elif path == "/api/level":
        cur = gimbal.target or gimbal.position()
        gimbal.goto(cur[0], 0)
    elif path == "/api/recentre":
        # Straight ahead on the side it faces, tilt flat, horizon at the level setting the
        # app found (0 if none).
        gimbal.ensure()
        set_roll(clamp(int(body.get("roll", 0)), *gimbal.ranges["roll"]))
        cur = gimbal.target or gimbal.position()
        gimbal.goto(180 if cur[0] > 90 else 0, 0)
    elif path == "/api/flip":
        gimbal.flip()
    elif path == "/api/zoom":
        gimbal.ensure()
        z = clamp(float(body["zoom"]), *gimbal.ranges["zoom"])
        gimbal.lens_moved("zoom")
        set_zoom(z)
        if body.get("light"):   # Follow me easing the zoom several times a second: no state read back
            return {"ok": True}
    elif path == "/api/roll":
        gimbal.ensure()
        r = clamp(int(body["roll"]), *gimbal.ranges["roll"])
        gimbal.lens_moved("roll")
        set_roll(r)
    elif path == "/api/focus":
        # {"far": true}: autofocus off, focus on the far end (to measure the room's edges);
        # {"auto": true}: autofocus back on. The camera's autofocus doesn't refocus a still
        # scene by itself, so first put the focus back where it was.
        global focus_before
        if body.get("far"):
            if focus_before is None:
                focus_before = get("81", FOCUS, 2)
            set_ctrl(AUTOFOCUS, b"\x00")
            # The far end is the largest value (autofocus on a face 70 cm away reads ~790).
            set_ctrl(FOCUS, get("83", FOCUS, 2))
        else:
            if focus_before is not None:
                set_ctrl(FOCUS, focus_before)
                focus_before = None
            set_ctrl(AUTOFOCUS, b"\x01")
    elif path == "/api/preset/save":
        p = load_presets()
        s = state()
        p[str(body["slot"])] = {"pan": s["target"][0] if s["target"] else s["pan"],
                                "tilt": s["target"][1] if s["target"] else s["tilt"],
                                "zoom": s["zoom"], "roll": s["roll"]}
        save_presets(p)
        drop_thumb(body["slot"])   # the old picture shows the old shot; the app sends a new one
    elif path == "/api/preset/thumb":
        # A small JPEG of the shot, taken by the app or the panel just after saving it.
        slot = int(body["slot"])
        jpeg = base64.b64decode(body["jpeg"], validate=True)
        if str(slot) not in load_presets():
            raise CameraError("empty preset")
        if not jpeg.startswith(b"\xff\xd8") or len(jpeg) > 48000:
            raise ValueError("not a small JPEG")
        os.makedirs(SHOTS_DIR, exist_ok=True)
        tmp = thumb_file(slot) + ".tmp"
        with open(tmp, "wb") as f:
            f.write(jpeg)
        os.replace(tmp, thumb_file(slot))
    elif path == "/api/preset/delete":
        p = load_presets()
        p.pop(str(body["slot"]), None)
        save_presets(p)
        drop_thumb(body["slot"])
    elif path == "/api/preset/recall":
        p = load_presets().get(str(body["slot"]))
        if not p:
            raise CameraError("empty preset")
        dur = float(body["dur"]) if body.get("dur") else None
        first = body.get("from")
        if first is not None and dur:
            # A cinematic move from one shot to another: there first at the usual pace,
            # then slowly on to this one.
            a = load_presets().get(str(first))
            if not a:
                raise CameraError("empty preset")
            gimbal.travel(a["pan"], a["tilt"], a["zoom"], a["roll"],
                          then=(gimbal._end(p["pan"], p["tilt"], p["zoom"], p["roll"]), dur))
        else:
            gimbal.travel(p["pan"], p["tilt"], p["zoom"], p["roll"], dur=dur)
    elif path == "/api/move":
        # A cinematic move from where the camera is now: anything not given stays put
        # (only "zoom" is a slow push in or pull out).
        num = lambda k: float(body[k]) if body.get(k) is not None else None
        gimbal.travel(num("pan"), num("tilt"), num("zoom"), num("roll"), dur=float(body["dur"]))
    elif path == "/api/stop":
        # Stop a move where it is and hold there.
        gimbal.ensure()
        here = gimbal.target or gimbal.position()
        if gimbal.path:
            note("move stopped by the app")
        gimbal.goto(*here)
    else:
        raise KeyError(path)
    return state()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj, ctype="application/json"):
        data = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _api(self, body):
        try:
            self._send(200, handle(self.path, body))
        except KeyError:
            self._send(404, {"error": "not found"})
        except Exception as e:
            self._send(503, {"connected": False, "error": str(e)})

    def _local(self):
        """Only this Mac's own app and panel may talk to us, not any web page that's open.
        Host blocks DNS rebinding; Origin blocks other sites posting to localhost."""
        local = {f"127.0.0.1:{PORT}", f"localhost:{PORT}"}
        origin = self.headers.get("Origin")
        if self.headers.get("Host") not in local or (origin and origin not in {"http://" + h for h in local}):
            self._send(403, {"error": "forbidden"})
            return False
        return True

    def do_GET(self):
        if not self._local():
            return
        if self.path in ("/", "/index.html"):
            with open(os.path.join(HERE, "panel.html"), "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        m = re.fullmatch(r"/shots/(\d)\.jpg(\?v=\d+)?", self.path)
        if m:
            try:
                with open(thumb_file(m.group(1)), "rb") as f:
                    return self._send(200, f.read(), "image/jpeg")
            except OSError:
                return self._send(404, {"error": "no picture"})
        if self.path != "/api/state":   # everything that moves the camera is POST-only
            return self._send(405, {"error": "use POST"})
        self._api({})

    def do_POST(self):
        # Read the body even when refusing it: answering with it unread makes the socket
        # close with a reset, and the client sees an error instead of our status.
        raw = self.rfile.read(min(int(self.headers.get("Content-Length") or 0), 65536))
        if not self._local():
            return
        # Requiring JSON means a cross-site page can't send this without a CORS preflight,
        # which we never approve.
        if self.headers.get("Content-Type", "").split(";")[0].strip() != "application/json":
            return self._send(415, {"error": "send JSON"})
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            return self._send(400, {"error": "bad JSON"})
        self._api(body)


def exit_with_parent(parent):
    """Exit when the app that started us goes away (quit, crash or force-quit), so a held
    gimbal position isn't re-sent forever by an orphaned server."""
    def watch():
        while True:
            time.sleep(1)
            if os.getppid() != parent:
                os._exit(0)
    threading.Thread(target=watch, daemon=True).start()


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--parent", type=int, help="exit when this process (the app) exits")
    args = ap.parse_args()
    if args.parent:
        exit_with_parent(args.parent)
    if not os.path.exists(UVCCTL):
        raise SystemExit("uvcctl helper missing; build it with: clang -O2 -o uvcctl uvcctl.c "
                         "-framework IOKit -framework CoreFoundation")
    print(f"Pocket 3 control panel on http://localhost:{PORT}")
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
