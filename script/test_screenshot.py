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
        self.state = {"active": True, "windows": [{"id": 41}]}
        self.calls = []

    def capture(self, args, **kwargs):
        self.calls.append(args[:-1])
        Path(args[-1]).write_bytes(b"test")

    def invoke(self, *args):
        out = io.StringIO()
        with patch("subprocess.check_output", return_value=json.dumps(self.state)), \
                patch("subprocess.run", side_effect=self.capture), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            main(list(args))
        return out.getvalue().strip()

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
        self.state["active"] = False
        with self.assertRaises(SystemExit):
            self.invoke("--area", "0,0,100,100")
        self.state.update(active=True, windows=[])
        with self.assertRaises(SystemExit):
            self.invoke()
        self.assertFalse(self.calls)

    def test_capture_failure_and_existing_destination(self):
        self.output.write_bytes(b"original")
        with self.assertRaises(FileExistsError):
            self.invoke(str(self.output))
        self.assertEqual(self.output.read_bytes(), b"original")
        self.output.unlink()
        self.capture = lambda *args, **kwargs: None
        with self.assertRaises(SystemExit):
            self.invoke(str(self.output))
        self.assertFalse(self.output.exists())
