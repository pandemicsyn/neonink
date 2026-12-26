"""Exercise Sparkle's real signature tools with an ephemeral key and fake release metadata."""
import base64
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

import appcast
from swift_package import package_manifest

ROOT = Path(__file__).resolve().parents[1]


def sparkle_signer(root):
    signer = root / appcast.TOOLS / "sign_update"
    if signer.is_file():
        return signer

    # Keep the real signing round trip in fresh worktrees without resolving
    # the app graph. SwiftPM still verifies Sparkle's binary artifact.
    pins = json.loads((root / "Package.resolved").read_text())["pins"]
    revision = next(pin["state"]["revision"] for pin in pins if pin["identity"] == "sparkle")
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Invalid Sparkle revision in Package.resolved")
    package = root / ".build" / "appcast-tests" / revision
    signer = package / appcast.TOOLS / "sign_update"
    if not signer.is_file():
        package.mkdir(parents=True, exist_ok=True)
        (package / "Package.swift").write_text(f"""// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "AppcastTests", dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", revision: "{revision}")
])
""")
        subprocess.run(["swift", "package", "--package-path", package, "resolve"], check=True)
    return signer


class FeedTests(unittest.TestCase):
    def test_minimum_macos_matches_package(self):
        manifest = package_manifest(ROOT)
        versions = [p["version"] for p in manifest["platforms"] if p["platformName"] == "macos"]
        self.assertEqual(versions, [appcast.MINIMUM_MACOS])
        interval = appcast.settings("arm64")["SUScheduledCheckInterval"]
        self.assertGreaterEqual(interval, 3600)
        self.assertLessEqual(interval, 5400)

    def test_release_notes_extraction(self):
        repo_notes = Path(__file__).resolve().parents[1] / "docs/releases.md"
        extracted = appcast.extract_release_notes("1.0.0-beta.1", notes_path=repo_notes)
        self.assertIn("https://neonink.app/install/#privacy-and-updates", extracted)
        self.assertIn("https://neonink.app/mcp/#set-up-access", extracted)
        self.assertNotIn("](install.md", extracted)

        with tempfile.TemporaryDirectory() as tmp:
            notes = Path(tmp) / "releases.md"
            notes.write_text(
                "# Release notes\n\n"
                "## 1.0 beta 2\n\n"
                "### Highlights\n\n"
                "- Added `What's New` with <safe> escaping & [guide](install.md#updates).\n"
                "- Keeps *your place* in **long notes**.\n\n"
                "See [roadmap](../ROADMAP.md).\n\n"
                "## 1.0 beta 1\n\n"
                "Older beta summary.\n",
                encoding="utf-8",
            )
            beta2 = appcast.extract_release_notes("1.0.0-beta.2", notes_path=notes)
            self.assertNotIn("Older beta summary.", beta2)
            self.assertIn("https://neonink.app/install/#updates", beta2)
            self.assertIn("https://neonink.app/roadmap/", beta2)
            with self.assertRaisesRegex(SystemExit, "1.0.0-beta.3"):
                appcast.extract_release_notes("1.0.0-beta.3", notes_path=notes)

    def test_isolated_signer_follows_the_lockfile(self):
        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.run") as run:
            root = Path(tmp)
            for revision in ("a" * 40, "b" * 40):
                pin = {"identity": "sparkle", "state": {"revision": revision}}
                (root / "Package.resolved").write_text(json.dumps({"pins": [pin]}))
                signer = sparkle_signer(root)
                package = root / ".build" / "appcast-tests" / revision
                run.assert_called_once_with(["swift", "package", "--package-path", package, "resolve"], check=True)
                self.assertIn(revision, (package / "Package.swift").read_text())
                run.reset_mock()
                signer.parent.mkdir(parents=True)
                signer.touch()
                self.assertEqual(sparkle_signer(root), signer)
                run.assert_not_called()
            normal = root / appcast.TOOLS / "sign_update"
            normal.parent.mkdir(parents=True)
            normal.touch()
            self.assertEqual(sparkle_signer(root), normal)
            run.assert_not_called()

    def test_roundtrip_and_publication_guards(self):
        signer = sparkle_signer(ROOT)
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
            docs = Path("docs")
            docs.mkdir(parents=True)
            (docs / "releases.md").write_text(
                "# Release notes\n\n"
                "## 1.0\n\nStable notes.\n\n"
                "## 1.1 beta 2\n\nAnother beta.\n\n"
                "## 1.1 beta 1\n\nNext beta.\n\n"
                "## 1.0 beta 2\n\n"
                "Newer beta notes.\n\n"
                "## 1.0 beta 1\n\n"
                "First beta summary.\n\n"
                "- **Reader highlights.** See [install guide](install.md#updates).\n",
                encoding="utf-8",
            )
            dmg = Path("NeonInk-1.0.0-beta.1-arm64.dmg")
            dmg.write_bytes(b"test image")
            feed = appcast.create(dmg, "1.0.0-beta.1", "42", "arm64")
            item = ET.parse(feed).find("channel/item")
            self.assertEqual(item.findtext(appcast.SU + "channel"), "beta")
            self.assertEqual(item.findtext(appcast.SU + "minimumSystemVersion"), appcast.MINIMUM_MACOS)
            self.assertEqual(item.findtext(appcast.SU + "fullReleaseNotesLink"), "https://neonink.app/releases/")
            description = item.findtext("description")
            self.assertEqual(item.find("description").get(appcast.SU + "format"), "markdown")
            self.assertIn("First beta summary.", description)
            self.assertIn("**Reader highlights.**", description)
            self.assertIn("https://neonink.app/install/#updates", description)
            self.assertNotIn("Newer beta notes.", description)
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
            feed.write_bytes(feed.read_bytes().replace(b"First beta summary.", b"Tampered notes."))
            with self.assertRaises(subprocess.CalledProcessError):
                stage()

            def draft(version, build, prerelease):
                folder = Path(version)
                folder.mkdir()
                image = folder / f"NeonInk-{version}-arm64.dmg"
                image.write_bytes(b"test image")
                xml = appcast.create(image, version, build, "arm64")
                digest = hashlib.sha256(image.read_bytes()).hexdigest()
                image.with_suffix(".dmg.sha256").write_text(f"{digest}  {image.name}\n")
                (folder / samples.name).write_bytes(b"samples")
                prefix = f"https://github.com/{appcast.REPO}/releases/download/v{version}/"
                assets = [dict(browser_download_url=prefix + path.name, size=path.stat().st_size,
                               digest="sha256:" + hashlib.sha256(path.read_bytes()).hexdigest())
                          for path in folder.iterdir()]
                return xml, dict(draft=False, prerelease=prerelease, assets=assets)

            def publish(xml, release):
                with patch.object(subprocess, "check_output", return_value=json.dumps(release)):
                    appcast.stage(xml.parent, xml.parent.name, "arm64")

            stale = draft("1.1.0-beta.2", "45", True)
            stable, release = draft("1.0.0", "43", False)
            stable_item = ET.parse(stable).find("channel/item")
            self.assertIsNone(stable_item.find(appcast.SU + "channel"))
            self.assertEqual(stable_item.findtext("description"), "Stable notes.")
            with patch.dict(release, prerelease=True), self.assertRaisesRegex(SystemExit, "prerelease"):
                publish(stable, release)
            publish(stable, release)
            stable_links = redirects.read_bytes()
            self.assertEqual(stable_links.count(b"/v1.0.0/"), 3)
            with self.assertRaisesRegex(SystemExit, "stable offer"):
                publish(*stale)
            with self.assertRaisesRegex(SystemExit, "newer"):
                appcast.create(dmg, "1.0.0-beta.1", "42", "arm64")
            beta, release = draft("1.1.0-beta.1", "44", True)
            publish(beta, release)
            self.assertEqual(redirects.read_bytes(), stable_links)
            staged = public / "updates" / beta.name
            self.assertEqual(staged.read_bytes(), beta.read_bytes())
            newest, retained = ET.parse(staged).findall("channel/item")
            self.assertEqual(newest.findtext(appcast.SU + "channel"), "beta")
            self.assertEqual(ET.tostring(retained), ET.tostring(stable_item))
            with self.assertRaisesRegex(SystemExit, "downgrade"):
                appcast.retained_items("1.0.1", "45", "arm64")
            refreshed = appcast.create(stale[0].parent / "NeonInk-1.1.0-beta.2-arm64.dmg",
                                       "1.1.0-beta.2", "45", "arm64")
            newest, retained = ET.parse(refreshed).findall("channel/item")
            self.assertEqual(newest.findtext(appcast.SU + "version"), "45")
            self.assertEqual(ET.tostring(retained), ET.tostring(stable_item))
