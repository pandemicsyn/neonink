"""Exercise Sparkle's real signature tools with an ephemeral key and fake release metadata."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

import appcast


class FeedTests(unittest.TestCase):
    def test_minimum_macos_matches_package(self):
        root = Path(__file__).resolve().parents[1]
        manifest = json.loads(subprocess.check_output(["swift", "package", "dump-package"], cwd=root))
        versions = [p["version"] for p in manifest["platforms"] if p["platformName"] == "macos"]
        self.assertEqual(versions, [appcast.MINIMUM_MACOS])

    def test_roundtrip_and_publication_guards(self):
        signer = (appcast.TOOLS / "sign_update").resolve()
        key = base64.b64encode(os.urandom(32)) + b"\n"
        output = subprocess.check_output

        def sign(*args):
            return output([signer, "--ed-key-file", "-", *args], input=key,
                          stderr=subprocess.PIPE).decode().strip()

        self.addCleanup(os.chdir, Path.cwd())
        with tempfile.TemporaryDirectory() as tmp, patch.object(appcast, "sign", sign):
            os.chdir(tmp)
            public = Path("site/public")
            public.mkdir(parents=True)
            dmg = Path("NeonInk-1.0.0-beta.1-arm64.dmg")
            dmg.write_bytes(b"test image")
            feed = appcast.create(dmg, "1.0.0-beta.1", "42", "arm64")
            item = ET.parse(feed).find("channel/item")
            self.assertEqual(item.findtext(appcast.SU + "channel"), "beta")
            self.assertEqual(item.findtext(appcast.SU + "minimumSystemVersion"), appcast.MINIMUM_MACOS)
            self.assertEqual(item.findtext(appcast.SU + "fullReleaseNotesLink"), "https://neonink.app/releases/")
            base = item.find("enclosure").get("url").removesuffix(dmg.name)
            checksum = dmg.with_suffix(".dmg.sha256")
            checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
            samples = Path("NeonInk-Review.zip")
            samples.write_bytes(b"disposable samples")
            assets = [dict(browser_download_url=base + path.name, size=path.stat().st_size,
                           digest="sha256:" + hashlib.sha256(path.read_bytes()).hexdigest())
                      for path in (dmg, checksum, feed, samples)]
            metadata = dict(draft=False, prerelease=True, assets=assets)

            def stage():
                with patch.object(subprocess, "check_output", return_value=json.dumps(metadata)):
                    appcast.stage(Path("."), "1.0.0-beta.1", "arm64")

            for asset in assets:
                with patch.dict(asset, digest="sha256:wrong"), self.assertRaisesRegex(SystemExit, "release asset"):
                    stage()
            self.assertFalse((public / "_redirects").exists())
            with patch.dict(metadata, assets=assets[:-1]), self.assertRaisesRegex(SystemExit, "NeonInk-Review"):
                stage()
            with patch.dict(metadata, prerelease=False), self.assertRaisesRegex(SystemExit, "prerelease"):
                stage()
            metadata["draft"] = True
            with self.assertRaises(SystemExit):
                stage()
            metadata["draft"] = False
            with patch.object(appcast, "MINIMUM_MACOS", "99.0"):
                with self.assertRaisesRegex(SystemExit, "minimum macOS version"):
                    stage()
            redirects = public / "_redirects"
            redirects.write_text("# Preserve this\n/guide /install/ 301\n/download /old 302\n")
            stage()
            self.assertEqual(redirects.read_text().splitlines(), [
                "# Preserve this", "/guide /install/ 301", f"/download {base}{dmg.name} 302",
                f"/download/checksum {base}{checksum.name} 302", f"/download/samples {base}{samples.name} 302",
            ])
            self.assertEqual((public / "updates" / feed.name).read_bytes(), feed.read_bytes())
            with self.assertRaises(SystemExit):
                stage()
            feed.write_bytes(feed.read_bytes().replace(b"Neon Ink", b"Other"))
            with self.assertRaises(subprocess.CalledProcessError):
                stage()
