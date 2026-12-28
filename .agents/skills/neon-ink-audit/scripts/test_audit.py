# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow>=11,<14", "pydantic>=2.10,<3"]
# ///
"""Run with uv run test_audit.py and the NODE_PATH from references/report.md."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
import audit
from model import Audit, Link
from PIL import Image


class ReportTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        for name in ("captures", "art", "proposals"):
            (self.root / name).mkdir()
        example = (Path(__file__).resolve().parents[1] / "references/report.md").read_text()
        self.data = json.loads(example.split("```json")[1].split("```")[0])
        self.screen = self.data["screens"][0]

    def test_ports(self):
        for port in ("99999", "abc"):
            url = f"https://example.test:{port}/"
            with self.assertRaises(ValueError):
                Link(label="Source", url=url)
            with self.assertRaises(ValueError):
                audit.build(self.root / "out", {}, {}, url, None)
        Link(label="Source", url="https://example.test:8443/")

    def test_priority(self):
        self.screen["findings"] *= 12
        self.data["priorities"] = [dict(title="First", text="Check", refs=["quick-open#12"])]
        Audit.model_validate(self.data)
        self.data["priorities"][0]["refs"] = ["quick-open#1٢"]
        with self.assertRaisesRegex(ValueError, "unknown finding"):
            Audit.model_validate(self.data)

    def test_paint(self):
        for color in ("abc", "abcd", "12345", "aabbcc", "1234567", "aabbccdd"):
            for attr in ("fill", "stroke"):
                (self.root / "proposals/a.svg").write_text(
                    f'<svg xmlns="{audit.SVG}" viewBox="0 0 1 1" {attr}="#{color}"/>'
                )
                if len(color) in (5, 7):
                    with self.assertRaisesRegex(ValueError, "solid named or hex"):
                        audit.study(self.root, "a", "Study", {})
                else:
                    audit.study(self.root, "a", "Study", {})

    def test_reports(self):
        for i, key in enumerate(("quick-empty", "launch", "other", "related")):
            Image.new("RGB", (1280, 940), (i, 0, 0)).save(self.root / f"captures/{key}.png")
        self.data["screens"].append(dict(
            self.screen, key="other", shot="other",
            more=[dict(self.screen["more"][0], shot="related")],
        ))
        self.screen.update(short="Compare @@other@@", idea="Compare captures")
        self.screen["findings"] = self.screen["findings"] + [
            dict(self.screen["findings"][0], kind="Design", level=1)
        ]
        (self.root / "audit.json").write_text(json.dumps(self.data))
        (self.root / "proposals/quick-open.svg").write_text(
            f'<svg xmlns="{audit.SVG}" viewBox="0 0 10 10"><image href="@@related@@"/></svg>'
        )
        out = self.root / "result"
        audit.build(out, *audit.prepare(self.root), "https://example.test:8443/", "quick-open")
        self.assertNotIn('"other":', (out / "inline.html").read_text())
        subprocess.run(["node", Path(__file__).with_name("verify.cjs"), self.root, out], check=True)


if __name__ == "__main__":
    unittest.main()
