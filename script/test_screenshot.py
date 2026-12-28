"""Exercise screenshot selection and output without touching the desktop."""

import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch

main = runpy.run_path(str(Path(__file__).with_name("screenshot")))["main"]


class ScreenshotTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.output = Path(tmp.name) / "test image.png"
        self.state = {"onConsole": True, "locked": False, "windows": [{"id": 41}]}
        self.calls = []

    def capture(self, args, **kwargs):
        self.calls.append(args[:-1])
        Path(args[-1]).write_bytes(b"test")

    def invoke(self, *args):
        out, self.errors = io.StringIO(), io.StringIO()
        with patch("time.sleep"), patch("subprocess.check_output", return_value=json.dumps(self.state)), \
                patch("subprocess.run", side_effect=self.capture), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(self.errors):
            main(list(args))
        return out.getvalue().strip()

    def test_wake_rechecks_the_session_before_listing_windows(self):
        locked = dict(self.state, locked=True, windows=[])
        with patch("subprocess.check_output", side_effect=[json.dumps(locked), json.dumps(self.state)]) as probe, \
                patch("time.sleep") as sleep, contextlib.redirect_stdout(io.StringIO()) as out:
            main(["--list"])
        self.assertEqual(probe.call_count, 2)
        sleep.assert_called_once_with(0.5)
        self.assertEqual(json.loads(out.getvalue()), self.state["windows"])

    def test_inactive_console_is_distinct_from_a_lock(self):
        for key, value, message in (("onConsole", False, "no active console"), ("locked", True, "locked screen")):
            state = dict(self.state, **{key: value})
            with patch("subprocess.check_output", return_value=json.dumps(state)) as probe, \
                    patch("time.sleep"), patch("subprocess.run") as capture, \
                    contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                main(["--list"])
            self.assertEqual(probe.call_count, 3)
            self.assertIn(message, err.getvalue())
            capture.assert_not_called()

    def test_window_and_explicit_region(self):
        self.assertEqual(self.invoke(str(self.output)), str(self.output))
        self.assertEqual(self.calls, [["/usr/sbin/screencapture", "-x", "-o", "-l", "41"]])
        self.assertEqual(self.output.read_bytes(), b"test")
        self.output.unlink()
        self.invoke("--area=-600,20,400,300", str(self.output))
        self.assertEqual(self.calls[-1][-2:], ["-R", "-600,20,400,300"])

    def test_multiple_windows_require_selection(self):
        self.state["windows"].append({"id": 72})
        self.assertEqual(json.loads(self.invoke("--list")), self.state["windows"])
        with self.assertRaises(SystemExit):
            self.invoke()
        self.assertFalse(self.calls)
        self.invoke("--window", "72", str(self.output))
        self.assertEqual(self.calls[-1][-1], "72")

    def test_no_fallback_to_desktop(self):
        for args in (("--window", "99"), ("--area", "1,2,0,4"), ("bad.jpg",)):
            with self.assertRaises(SystemExit):
                self.invoke(*args)
        self.state["locked"] = True
        with self.assertRaises(SystemExit):
            self.invoke("--area", "0,0,100,100")
        self.state.update(locked=False, windows=[])
        with self.assertRaises(SystemExit):
            self.invoke()
        self.assertFalse(self.calls)

    def test_capture_failure_and_existing_destination(self):
        self.output.write_bytes(b"original")
        with self.assertRaises(FileExistsError):
            self.invoke(str(self.output))
        self.assertEqual(self.output.read_bytes(), b"original")
        self.output.unlink()
        for capture in (lambda *_, **__: None, lambda args, **_: Path(args[-1]).touch()):
            self.capture = capture
            with self.assertRaises(SystemExit):
                self.invoke(str(self.output))
            self.assertIn("no image captured", self.errors.getvalue())
            self.assertFalse(self.output.exists())
