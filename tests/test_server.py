"""Tests for the panel server and the uvcctl helper, no camera needed.

    python3 -m unittest discover -s tests

The server talks to tests/fake_uvcctl.py instead of the real helper. The uvcctl tests
compile server/uvcctl.c with clang and are skipped where clang isn't available.
"""
import base64
import http.client
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = tempfile.mkdtemp(prefix="pocket3bar-test-")
os.environ.update(POCKET3_UVCCTL=os.path.join(ROOT, "tests", "fake_uvcctl.py"),
                  POCKET3_DATA=TMP, PORT="8798",
                  FAKE_HANG_FILE=os.path.join(TMP, "hang"))
sys.path.insert(0, os.path.join(ROOT, "server"))
import server  # noqa: E402  (needs the environment above)

FAKE_RANGES = {"pan": [-180.0, 180.0], "tilt": [-90.0, 30.0], "zoom": [1.0, 4.0], "roll": [-10, 10]}
server.HELPER_TIMEOUT = 0.5


class CameraTest(unittest.TestCase):
    """Each test starts with a fresh fake camera (front-facing, level, 1x) and no presets."""

    def setUp(self):
        server.TESTED_RANGES, server.TESTED_FIRMWARE = FAKE_RANGES, {"0100"}
        server.gimbal.release()
        with server._lock:
            server._stop_helper()
        server.gimbal.ranges = None
        server.lens_cmd.clear()
        if os.path.exists(server.PRESETS_FILE):
            os.remove(server.PRESETS_FILE)
        shutil.rmtree(server.SHOTS_DIR, ignore_errors=True)

    def tearDown(self):
        server.gimbal.release()

    def pantilt(self):
        return server.gimbal.position()

    def arrive(self):
        """Wait for a move to a saved shot to finish; returns the state there."""
        deadline = time.time() + server.MOVE_MAX + 1
        while server.gimbal.path and time.time() < deadline:
            time.sleep(0.05)
        self.assertIsNone(server.gimbal.path)
        return server.handle("/api/state", {})


class GimbalTest(CameraTest):
    def test_goto_moves_and_holds(self):
        server.handle("/api/goto", {"pan": 10, "tilt": -20})
        self.assertEqual(self.pantilt(), (10, -20))
        self.assertTrue(server.gimbal.hold)

    def test_refind_turns_back_to_where_the_person_was_last_seen(self):
        server.gimbal.seen = None
        server.handle("/api/goto", {"pan": 20, "tilt": -10})
        server.handle("/api/seen", {"pan": 5, "tilt": 2})
        server.handle("/api/goto", {"pan": 80, "tilt": 0})
        self.assertEqual(server.handle("/api/refind", {})["target"], (25, -8))
        self.assertEqual(self.pantilt(), (25, -8))
        server.gimbal.seen = (0, 0, time.time() - 700)   # too long ago: stays put
        self.assertIsNone(server.handle("/api/refind", {})["target"])
        self.assertEqual(self.pantilt(), (25, -8))

    def test_goto_clamps_to_the_camera_range(self):
        server.handle("/api/goto", {"pan": 300, "tilt": -200})
        self.assertEqual(self.pantilt(), (180, -90))

    def test_nudge_can_swing_round_to_the_other_side(self):
        server.handle("/api/goto", {"pan": 35, "tilt": 0})
        for _ in range(4):
            server.handle("/api/nudge", {"pan": 30, "tilt": 0})
        self.assertEqual(self.pantilt()[0], 155)

    def test_flip_turns_round_and_back(self):
        server.handle("/api/goto", {"pan": -10, "tilt": -5})
        server.handle("/api/flip", {})
        self.assertEqual(self.pantilt(), (170, -5))
        server.handle("/api/flip", {})
        self.assertEqual(self.pantilt(), (-10, -5))

    def test_level(self):
        server.handle("/api/goto", {"pan": 5, "tilt": -30})
        server.handle("/api/level", {})
        self.assertEqual(self.pantilt(), (5, 0))

    def test_recentre_points_straight_ahead_on_the_same_side(self):
        server.handle("/api/roll", {"roll": 12})
        server.handle("/api/goto", {"pan": 30, "tilt": -20})
        s = server.handle("/api/recentre", {})
        self.assertEqual(self.pantilt(), (0, 0))
        self.assertEqual(s["roll"], 0)
        server.handle("/api/goto", {"pan": 150, "tilt": 10})
        server.handle("/api/recentre", {})
        self.assertEqual(self.pantilt(), (180, 0))

    def test_recentre_keeps_the_level_setting_it_is_given(self):
        server.handle("/api/goto", {"pan": 30, "tilt": -20})
        s = server.handle("/api/recentre", {"roll": -2})
        self.assertEqual(self.pantilt(), (0, 0))
        self.assertEqual(s["roll"], -2)

    def test_focus_far_then_back_to_auto(self):
        server.handle("/api/focus", {"far": True})
        self.assertEqual(server.get("81", server.AUTOFOCUS, 1), b"\x00")
        self.assertEqual(server.get("81", server.FOCUS, 2), server.get("83", server.FOCUS, 2))   # the far end
        server.handle("/api/focus", {"auto": True})
        self.assertEqual(server.get("81", server.AUTOFOCUS, 1), b"\x01")
        self.assertEqual(server.get("81", server.FOCUS, 2), (800).to_bytes(2, "little"))   # where it was

    def test_release_stops_holding(self):
        server.handle("/api/goto", {"pan": 5, "tilt": 0})
        s = server.handle("/api/release", {})
        self.assertFalse(s["hold"])
        self.assertIsNone(s["target"])

    def test_glide_moves_smoothly_then_lapses(self):
        server.gimbal.glide(20, 0)   # 20 deg/s, never renewed
        time.sleep(0.4)
        moving = self.pantilt()[0]
        self.assertGreater(moving, 0.5)
        time.sleep(server.GLIDE_TIMEOUT + 4 * server.GLIDE_EASE)
        stopped = self.pantilt()[0]
        time.sleep(0.3)
        self.assertAlmostEqual(self.pantilt()[0], stopped, places=2)   # lapsed: no longer moving
        self.assertLessEqual(stopped, 180)


    def test_tracker_can_ask_for_a_quicker_ease(self):
        server.gimbal.glide(20, 0, ease=0.1)
        self.assertEqual(server.gimbal.ease, 0.1)
        server.gimbal.glide(20, 0)                 # the joystick: the usual gentle ease
        self.assertEqual(server.gimbal.ease, server.GLIDE_EASE)


class LensAndPresetTest(CameraTest):
    def test_light_zoom_skips_the_state(self):
        self.assertEqual(server.handle("/api/zoom", {"zoom": 2.5, "light": True}), {"ok": True})
        self.assertEqual(server.zoom_now(), 2.5)

    def test_zoom_and_roll_are_clamped(self):
        self.assertEqual(server.handle("/api/zoom", {"zoom": 9})["zoom"], 4.0)
        self.assertEqual(server.handle("/api/zoom", {"zoom": 2.5})["zoom"], 2.5)
        self.assertEqual(server.handle("/api/roll", {"roll": -50})["roll"], -10)

    def test_preset_round_trip(self):
        server.handle("/api/goto", {"pan": 12, "tilt": -8})
        server.handle("/api/zoom", {"zoom": 2})
        server.handle("/api/preset/save", {"slot": 1})
        server.handle("/api/goto", {"pan": -20, "tilt": 0})
        server.handle("/api/zoom", {"zoom": 1})
        server.handle("/api/preset/recall", {"slot": 1})
        s = self.arrive()
        self.assertEqual((s["pan"], s["tilt"], s["zoom"]), (12, -8, 2.0))

    def test_preset_on_the_other_side_is_reached(self):
        server.handle("/api/goto", {"pan": 170, "tilt": 0})   # selfie
        server.handle("/api/preset/save", {"slot": 2})
        server.handle("/api/goto", {"pan": 0, "tilt": 0})     # front
        server.handle("/api/preset/recall", {"slot": 2})
        self.assertEqual(self.arrive()["pan"], 170)

    def test_zoom_and_roll_report_the_new_value_while_the_camera_catches_up(self):
        server.handle("/api/zoom", {"zoom": 2.5})
        server.handle("/api/roll", {"roll": 7})
        real_get = server.get
        def slow_get(req, sel, n):   # the camera still reports 1x and level
            if sel == server.ZOOM: return (100).to_bytes(2, "little")
            if sel == server.ROLL: return (0).to_bytes(2, "little", signed=True)
            return real_get(req, sel, n)
        server.get = slow_get
        try:
            s = server.handle("/api/state", {})
            self.assertEqual((s["zoom"], s["roll"]), (2.5, 7))
            for k in server.lens_cmd:    # long after the change, trust the camera again
                server.lens_cmd[k] = (server.lens_cmd[k][0], time.time() - server.LENS_SETTLE - 1)
            s = server.handle("/api/state", {})
            self.assertEqual((s["zoom"], s["roll"]), (1.0, 0))
        finally:
            server.get = real_get

    def test_preset_delete(self):
        server.handle("/api/preset/save", {"slot": 1})
        server.handle("/api/preset/save", {"slot": 2})
        s = server.handle("/api/preset/delete", {"slot": 1})
        self.assertEqual(sorted(s["presets"]), ["2"])
        with self.assertRaisesRegex(server.CameraError, "empty preset"):
            server.handle("/api/preset/recall", {"slot": 1})
        server.handle("/api/preset/delete", {"slot": 4})   # deleting an empty slot is harmless

    def test_going_to_a_shot_eases_there_along_the_way(self):
        server.handle("/api/goto", {"pan": 60, "tilt": -20})
        server.handle("/api/zoom", {"zoom": 3})
        server.handle("/api/roll", {"roll": 8})
        server.handle("/api/preset/save", {"slot": 1})
        server.handle("/api/goto", {"pan": 0, "tilt": 0})
        server.handle("/api/zoom", {"zoom": 1})
        server.handle("/api/roll", {"roll": 0})
        s = server.handle("/api/preset/recall", {"slot": 1})
        self.assertTrue(s["moving"])
        self.assertEqual(s["target"], [60, -20])        # reports where it's going
        pans, zooms = [], []
        while server.gimbal.path:
            pans.append(self.pantilt()[0])
            zooms.append(server.zoom_now())
            time.sleep(0.05)
        self.assertTrue(any(5 < p < 55 for p in pans))  # passed through in-between angles...
        self.assertTrue(any(1.1 < z < 2.9 for z in zooms))   # ...and zooms
        self.assertEqual(pans, sorted(pans))            # without going back and forth
        s = server.handle("/api/state", {})
        self.assertEqual((s["pan"], s["tilt"], s["zoom"], s["roll"], s["moving"]), (60, -20, 3.0, 8, False))

    def test_a_direct_move_or_the_zoom_slider_takes_over_from_a_move(self):
        server.handle("/api/goto", {"pan": 90, "tilt": 0})
        server.handle("/api/zoom", {"zoom": 4})
        server.handle("/api/preset/save", {"slot": 1})
        server.handle("/api/goto", {"pan": 0, "tilt": 0})
        server.handle("/api/zoom", {"zoom": 1})
        server.handle("/api/preset/recall", {"slot": 1})
        time.sleep(0.2)
        server.handle("/api/zoom", {"zoom": 1.5})        # zoom by hand: the move leaves zoom alone
        self.arrive()
        self.assertEqual(server.zoom_now(), 1.5)
        self.assertEqual(self.pantilt()[0], 90)
        server.handle("/api/goto", {"pan": 0, "tilt": 0})
        server.handle("/api/preset/recall", {"slot": 1})
        time.sleep(0.2)
        server.handle("/api/goto", {"pan": -30, "tilt": 5})   # joystick or Level: stop the move
        self.assertIsNone(server.gimbal.path)
        time.sleep(0.3)
        self.assertEqual(self.pantilt(), (-30, 5))

    def test_shot_pictures_are_kept_replaced_and_deleted_with_the_shot(self):
        jpeg = base64.b64encode(b"\xff\xd8 picture").decode()
        with self.assertRaisesRegex(server.CameraError, "empty preset"):
            server.handle("/api/preset/thumb", {"slot": 1, "jpeg": jpeg})
        server.handle("/api/preset/save", {"slot": 1})
        s = server.handle("/api/preset/thumb", {"slot": 1, "jpeg": jpeg})
        self.assertIn("thumb", s["presets"]["1"])
        with open(server.thumb_file(1), "rb") as f:
            self.assertEqual(f.read(), b"\xff\xd8 picture")
        with self.assertRaises(ValueError):           # only small JPEGs
            server.handle("/api/preset/thumb", {"slot": 1, "jpeg": base64.b64encode(b"<svg>").decode()})
        s = server.handle("/api/preset/save", {"slot": 1})   # replaced: the old picture goes
        self.assertNotIn("thumb", s["presets"]["1"])
        server.handle("/api/preset/thumb", {"slot": 1, "jpeg": jpeg})
        server.handle("/api/preset/delete", {"slot": 1})
        self.assertFalse(os.path.exists(server.thumb_file(1)))

    def test_empty_preset(self):
        with self.assertRaisesRegex(server.CameraError, "empty preset"):
            server.handle("/api/preset/recall", {"slot": 3})


class CinematicMoveTest(CameraTest):
    def save(self, slot, pan, tilt, zoom):
        server.handle("/api/goto", {"pan": pan, "tilt": tilt})
        server.handle("/api/zoom", {"zoom": zoom})
        server.handle("/api/preset/save", {"slot": slot})

    def wait(self, secs):
        deadline = time.time() + secs
        while server.gimbal.path and time.time() < deadline:
            time.sleep(0.05)
        self.assertIsNone(server.gimbal.path)

    def test_a_shot_can_be_reached_slowly(self):
        self.save(1, 40, 0, 1)
        server.handle("/api/goto", {"pan": 0, "tilt": 0})
        s = server.handle("/api/preset/recall", {"slot": 1, "dur": 4})
        self.assertEqual(s["slow"]["dur"], 4)
        time.sleep(1)
        self.assertLess(self.pantilt()[0], 15)      # a quarter of the way in time: well short of halfway
        self.assertGreater(server.handle("/api/state", {})["slow"]["left"], 2)
        self.wait(4)
        self.assertEqual(self.pantilt()[0], 40)
        self.assertIsNone(server.handle("/api/state", {})["slow"])

    def test_from_one_shot_to_another(self):
        self.save(1, -20, 0, 1)
        self.save(2, 30, 0, 2)
        server.handle("/api/goto", {"pan": 60, "tilt": 0})
        s = server.handle("/api/preset/recall", {"slot": 2, "from": 1, "dur": 2})
        self.assertTrue(s["slow"])
        pans = []
        while server.gimbal.path:
            pans.append(self.pantilt()[0])
            time.sleep(0.05)
        self.assertIn(-20, pans)                    # went to the first shot and waited there
        after = pans[pans.index(-20):]
        self.assertEqual(after, sorted(after))      # then on to the second, one way only
        s = server.handle("/api/state", {})
        self.assertEqual((s["pan"], s["zoom"]), (30, 2.0))

    def test_slow_push_in_keeps_the_aim(self):
        server.handle("/api/goto", {"pan": 10, "tilt": 5})
        server.handle("/api/move", {"zoom": 2, "dur": 1.5})
        zooms = []
        while server.gimbal.path:
            zooms.append(server.zoom_now())
            time.sleep(0.05)
        self.assertTrue(any(1.2 < z < 1.8 for z in zooms))
        self.assertEqual(self.pantilt(), (10, 5))
        self.assertEqual(server.zoom_now(), 2.0)

    def test_stop_holds_where_it_got_to(self):
        server.handle("/api/move", {"pan": 60, "dur": 3})
        time.sleep(1.5)
        server.handle("/api/stop", {})
        self.assertIsNone(server.gimbal.path)
        here = self.pantilt()[0]
        self.assertTrue(5 < here < 55)
        time.sleep(0.3)
        self.assertEqual(self.pantilt()[0], here)


class FirmwareCheckTest(CameraTest):
    def test_tested_camera_has_no_warning(self):
        s = server.state()
        self.assertEqual(s["firmware"], "0100")
        self.assertIsNone(s["warning"])

    def test_unknown_firmware_warns(self):
        server.TESTED_FIRMWARE = {"0099"}
        self.assertIn("firmware 0100", server.state()["warning"])

    def test_changed_ranges_warn(self):
        server.TESTED_RANGES = dict(FAKE_RANGES, zoom=[1.0, 3.0])
        self.assertIn("control ranges", server.state()["warning"])


class HelperTest(CameraTest):
    def test_one_helper_serves_many_requests(self):
        server.state()
        pid = server._helper.pid
        for _ in range(20):
            server.state()
        self.assertEqual(server._helper.pid, pid)

    def test_dead_helper_is_restarted(self):
        server.state()
        server._helper.kill()
        server._helper.wait()
        self.assertTrue(server.state()["connected"])

    def test_hung_helper_times_out_and_is_replaced(self):
        server.state()
        open(os.environ["FAKE_HANG_FILE"], "w").close()
        try:
            t = time.time()
            with self.assertRaisesRegex(server.CameraError, "not responding"):
                server.gimbal.position()
            self.assertLess(time.time() - t, server.HELPER_TIMEOUT + 1)
        finally:
            os.remove(os.environ["FAKE_HANG_FILE"])
        self.assertTrue(server.state()["connected"])


class HTTPTest(CameraTest):
    """Only this Mac's own app and panel may use the server, not other web pages."""

    @classmethod
    def setUpClass(cls):
        cls.httpd = server.ThreadingHTTPServer(("127.0.0.1", server.PORT), server.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def request(self, method, path, body=None, **headers):
        c = http.client.HTTPConnection("127.0.0.1", server.PORT, timeout=5)
        c.request(method, path, body, headers)
        r = c.getresponse()
        r.read()
        c.close()
        return r.status

    def post(self, path, **headers):
        return self.request("POST", path, "{}", **{"Content-Type": "application/json", **headers})

    def test_app_and_panel_are_allowed(self):
        self.assertEqual(self.request("GET", "/"), 200)
        self.assertEqual(self.request("GET", "/api/state"), 200)
        self.assertEqual(self.post("/api/level"), 200)
        self.assertEqual(self.post("/api/level", Origin=f"http://localhost:{server.PORT}"), 200)

    def test_shot_pictures_are_served(self):
        self.assertEqual(self.request("GET", "/shots/1.jpg"), 404)
        server.handle("/api/preset/save", {"slot": 1})
        server.handle("/api/preset/thumb", {"slot": 1, "jpeg": base64.b64encode(b"\xff\xd8").decode()})
        self.assertEqual(self.request("GET", "/shots/1.jpg?v=123"), 200)
        self.assertEqual(self.request("GET", "/shots/../presets.json"), 405)

    def test_get_cannot_move_the_camera(self):
        self.assertEqual(self.request("GET", "/api/level"), 405)

    def test_non_json_post_is_refused(self):
        self.assertEqual(self.request("POST", "/api/goto", '{"pan":0,"tilt":0}',
                                      **{"Content-Type": "text/plain"}), 415)

    def test_other_origins_are_refused(self):
        self.assertEqual(self.post("/api/level", Origin="https://evil.example"), 403)

    def test_dns_rebinding_is_refused(self):
        self.assertEqual(self.request("GET", "/api/state", Host=f"evil.example:{server.PORT}"), 403)

    def test_bad_json(self):
        self.assertEqual(self.request("POST", "/api/level", "{oops", **{"Content-Type": "application/json"}), 400)

    def test_unknown_path(self):
        self.assertEqual(self.post("/api/nope"), 404)


class ExitWithParentTest(unittest.TestCase):
    def test_server_exits_when_the_app_does(self):
        script = os.path.join(ROOT, "server", "server.py")
        env = dict(os.environ, PORT="8797")
        parent = subprocess.Popen([sys.executable, "-c", f"""
import subprocess, sys, time
p = subprocess.Popen([sys.executable, "-B", {script!r}, "--parent", str(__import__("os").getpid())])
print(p.pid, flush=True)
time.sleep(60)"""], stdout=subprocess.PIPE, text=True, env=env)
        child = int(parent.stdout.readline())
        time.sleep(0.5)
        parent.kill()
        parent.wait()
        parent.stdout.close()
        for _ in range(30):
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                return
            time.sleep(0.1)
        os.kill(child, 9)
        self.fail("server kept running after its parent died")


@unittest.skipUnless(shutil.which("clang"), "needs clang")
class UvcctlInputTest(unittest.TestCase):
    """Malformed input must be rejected before it reaches the 64-byte buffer."""

    @classmethod
    def setUpClass(cls):
        cls.bin = os.path.join(TMP, "uvcctl")
        subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-o", cls.bin, os.path.join(ROOT, "server", "uvcctl.c"),
                        "-framework", "IOKit", "-framework", "CoreFoundation"], check=True)

    def serve(self, *lines):
        out = subprocess.run([self.bin, "serve"], input="".join(l + "\n" for l in lines),
                             capture_output=True, text=True, timeout=10).stdout
        return out.splitlines()

    def test_bad_input_is_refused(self):
        bad = ["get 81 1 13 65", "get 81 1 13 100000", "get 81 1 13 0", "get 81 1 13 8abc",
               "set 1 11 " + "ab" * 200, "set 1 11 640", "set 1 11 zz00", "get 81 300 13 8",
               "get 81 1 -5 8", "get 01 1 13 8", "bogus", ""]
        self.assertEqual(self.serve(*bad), ["ERR bad args"] * len(bad))

    def test_good_input_gets_past_the_checks(self):
        # Without a camera these say "camera not found"; with one, they return data.
        for reply in self.serve("get 81 1 13 8", "get 83 6 1 64", "info"):
            self.assertNotEqual(reply, "ERR bad args")

    def test_overlong_line_gets_exactly_one_reply(self):
        replies = self.serve("set 1 11 " + "ab" * 600, "bogus")
        self.assertEqual(replies, ["ERR bad args", "ERR bad args"])


if __name__ == "__main__":
    unittest.main()
