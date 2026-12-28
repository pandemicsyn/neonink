# /// script
# dependencies = ["pillow>=10", "imageio-ffmpeg>=0.5"]
# ///
"""Exercise cut.py with generated stills and test tones using uv run test_cut.py."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from imageio_ffmpeg import get_ffmpeg_exe
from PIL import Image


def ffmpeg(*args):
    return subprocess.run([get_ffmpeg_exe(), "-hide_banner", *args],
                          capture_output=True, check=True)


class CutTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        Image.new("RGB", (64, 48), "blue").save(self.root / "still.png")
        self.output = self.root / "edit.mp4"

    def cut(self, durations, *args):
        shots = [{"file": "still.png", "seconds": seconds} for seconds in durations]
        (self.root / "shots.json").write_text(json.dumps(shots))
        return subprocess.run([sys.executable, Path(__file__).resolve().with_name("cut.py"),
                               "shots.json", self.output, *args], cwd=self.root,
                              capture_output=True, text=True)

    def test_retry(self):
        failure = self.cut([0.1, 0])
        self.assertNotEqual(failure.returncode, 0)
        self.assertIn("Each shot needs at least one frame", failure.stderr)
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["shots.json", "still.png"])
        self.cut([0.1, 0.1]).check_returncode()
        original = self.output.read_bytes()
        self.assertTrue(original)
        self.assertNotEqual(self.cut([0.1]).returncode, 0)
        self.assertEqual(self.output.read_bytes(), original)

    def test_music(self):
        for name, codec, layout in [("mono.wav", "pcm_s16le", "mono"),
                                    ("mono.m4a", "aac", "mono"),
                                    ("lossless.m4a", "alac", "stereo"),
                                    ("score.mp4", "aac", "stereo")]:
            with self.subTest(name=name):
                self.output = self.root / (name + ".mp4")
                source = self.root / name
                ffmpeg("-f", "lavfi", "-i", "sine=r=48000", "-channel_layout", layout,
                       "-t", "0.2", "-c:a", codec, source)
                self.cut([0.2], "--music", source).check_returncode()
                info = ffmpeg("-i", self.output, "-map", "0:a", "-f", "null", "-")
                self.assertRegex(info.stderr, rb"Audio: aac .*? Hz, stereo,")
                if codec == "aac" and layout == "stereo":
                    def packets(path):
                        return ffmpeg("-i", path, "-map", "0:a", "-c:a", "copy",
                                      "-f", "adts", "-").stdout
                    self.assertEqual(packets(source), packets(self.output))
                self.output.unlink()


if __name__ == "__main__":
    unittest.main()
