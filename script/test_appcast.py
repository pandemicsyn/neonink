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
    def test_published_guide_routes(self):
        self.assertEqual(
            appcast.rewrite_doc_links("[Markdown](../Sources/NeonInkDesktop/MarkdownGuide.md)"),
            "[Markdown](https://neonink.app/markdown/)",
        )
        for path in ("guides/tags", "agents/access", "compare/bear", "developers/tools"):
            self.assertEqual(
                appcast.rewrite_doc_links(f"[guide]({path}.md#example)"),
                f"[guide](https://neonink.app/{path}/#example)",
            )
        self.assertEqual(
            appcast.rewrite_doc_links("[Ideas](features.md)"),
            "[Ideas](https://github.com/pandemicsyn/neonink/blob/main/docs/features.md)",
        )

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

    def test_malformed_prerelease_cannot_supply_stable_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            notes = Path(tmp) / "notes.md"
            for heading in ("1.0 beta", "1.0 rc", "1.0-Alpha", "1.0.0-beta.1x", "1.0 beta 1.2"):
                with self.subTest(heading=heading):
                    malformed = f"## {heading}\nPreview only.\n"
                    notes.write_text(malformed)
                    with self.assertRaisesRegex(SystemExit, "Missing release notes section"):
                        appcast.extract_release_notes("1.0.0", notes)
                    notes.write_text(malformed + "## 1.0 - first stable\nStable.")
                    self.assertEqual(appcast.extract_release_notes("1.0.0", notes), "Stable.")
                    self.assertIsNone(appcast.parse_version_key(heading))

    def test_annotations_can_start_with_stage_names(self):
        for heading, version in (("1.0 beta 1 - beta fixes", "1.0.0-beta.1"),
                                 ("1.0 - alpha-sorted notes", "1.0.0"),
                                 ("1.0 - rc feedback", "1.0.0"),
                                 ("1.0 alphabetically", "1.0.0")):
            with self.subTest(heading=heading):
                self.assertEqual(appcast.parse_version_key(heading), appcast.parse_version_key(version))

    def test_fenced_headings_do_not_start_or_end_release_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            notes = Path(tmp) / "notes.md"
            for marker in ("`", "~"):
                fence = marker * 4
                example = f"{fence}markdown\n{marker * 3}\n## Example\n{fence}\n- More changes."
                notes.write_text(f"{fence}\n## 1.0\nFake.\n{fence}\n## 1.0\n{example}\n## 0.9\nOld.")
                self.assertEqual(appcast.extract_release_notes("1.0.0", notes), example)

    def test_release_examples_keep_literal_links(self):
        link = "[guide](install.md)"
        examples = f"``{link} with ` inside`` and `{link}`\n\n~~~~markdown\n{link}\n~~~~\n\n```\n{link}\n```"
        with tempfile.TemporaryDirectory() as tmp:
            notes = Path(tmp) / "releases.md"
            notes.write_text(f"## 1.0\nCafé {link} and {examples}\n## 0.9\nOld.")
            self.assertEqual(appcast.extract_release_notes("1.0", notes),
                             f"Café [guide](https://neonink.app/install/) and {examples}")

    def test_release_link_indentation_depends_on_the_block(self):
        link = "[guide](install.md)"
        live = "[guide](https://neonink.app/install/)"
        with tempfile.TemporaryDirectory() as tmp:
            notes = Path(tmp) / "releases.md"
            for indent in ("    ", "\t"):
                examples = f"Example: `{link}\n{indent}more`\n\n{indent}{link}\n{indent}{link}"
                for prefix in ("- Highlights\n", "- Highlights\n\n", "See also\n"):
                    with self.subTest(indent=indent, prefix=prefix):
                        marker = "- " if prefix.startswith("-") else ""
                        body = f"{prefix}{indent}{marker}{link}\n\n{examples}"
                        notes.write_text(f"## 1.0\n{body}\n")
                        self.assertEqual(appcast.extract_release_notes("1.0", notes),
                                         f"{prefix}{indent}{marker}{live}\n\n{examples}")
                notes.write_text(f"## 1.0\n\n{indent}{link}\n")
                self.assertEqual(appcast.extract_release_notes("1.0", notes), indent + link)

    def test_release_links_after_nested_items_and_block_boundaries(self):
        link = "[guide](install.md)"
        live = "[guide](https://neonink.app/install/)"
        for indent in ("    ", "\t"):
            nested = f"- Highlights\n{indent}- First\n\n{indent}"
            for text in ("- Second", "See"):
                with self.subTest(indent=indent, text=text):
                    prefix = nested + text + " "
                    self.assertEqual(appcast.rewrite_doc_links(prefix + link), prefix + live)
            for boundary in ("- Highlights\n\n```text\nExample\n```\n\n", f"### See {link}\n"):
                with self.subTest(indent=indent, boundary=boundary):
                    example = indent + link
                    self.assertEqual(appcast.rewrite_doc_links(boundary + example),
                                     boundary.replace(link, live) + example)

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
                "## 1.1\n\nPromotion.\n\n"
                "## 1.0.1\n\nMaintenance.\n\n"
                "## 1.0\n\nStable notes.\n\n"
                "## 1.1 beta 3\n\nThird beta.\n\n"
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
            feed = appcast.create(dmg, "1.0.0-beta.1", "1100.0.1", "arm64")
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

            # Model the legacy beta 9 integer-build feed with the ephemeral signing key.
            staged = public / "updates" / feed.name
            legacy = ET.parse(staged)
            legacy.find("channel/item/" + appcast.SU + "version").text = "711"
            legacy.find("channel/item/" + appcast.SU + "shortVersionString").text = "1.0.0-beta.9"
            legacy.write(staged, encoding="utf-8", xml_declaration=True)
            sign(staged)
            self.assertEqual(appcast.retained_items("1.0.0-beta.10", "1100.0.10", "arm64"), [])
            # New build numbers always exceed 711, so the version has to stop these.
            for beta in (8, 9):
                with self.assertRaisesRegex(SystemExit, "newer"):
                    appcast.retained_items(f"1.0.0-beta.{beta}", f"1100.0.{beta}", "arm64")
            stale = draft("1.1.0-beta.2", "1101.0.2", True)
            stable, release = draft("1.0.0", "1100.0.99", False)
            stable_item = ET.parse(stable).find("channel/item")
            self.assertIsNone(stable_item.find(appcast.SU + "channel"))
            self.assertEqual(stable_item.findtext("description"), "Stable notes.")
            with patch.dict(release, prerelease=True), self.assertRaisesRegex(SystemExit, "prerelease"):
                publish(stable, release)
            publish(stable, release)
            stable_links = redirects.read_bytes()
            self.assertEqual(stable_links.count(b"/v1.0.0/"), 3)
            with self.assertRaisesRegex(SystemExit, "other channel"):
                publish(*stale)
            with self.assertRaisesRegex(SystemExit, "newer"):
                appcast.create(dmg, "1.0.0-beta.1", "1100.0.1", "arm64")
            beta, release = draft("1.1.0-beta.1", "1101.0.1", True)
            publish(beta, release)
            self.assertEqual(redirects.read_bytes(), stable_links)
            staged = public / "updates" / beta.name
            self.assertEqual(staged.read_bytes(), beta.read_bytes())
            newest, retained = ET.parse(staged).findall("channel/item")
            self.assertEqual(newest.findtext(appcast.SU + "channel"), "beta")
            self.assertEqual(ET.tostring(retained), ET.tostring(stable_item))
            with self.assertRaisesRegex(SystemExit, "Unexpected build"):
                appcast.retained_items("1.0.1", "1101.0.2", "arm64")

            # An older stable line can advance without displacing the newer beta.
            patch_feed, release = draft("1.0.1", "1100.1.99", False)
            publish(patch_feed, release)
            self.assertEqual(redirects.read_bytes().count(b"/v1.0.1/"), 3)
            patch_links = redirects.read_bytes()
            patch_item, beta_item = ET.parse(staged).findall("channel/item")
            self.assertEqual(patch_item.findtext(appcast.SU + "version"), "1100.1.99")
            self.assertEqual(beta_item.findtext(appcast.SU + "version"), "1101.0.1")
            self.assertEqual(beta_item.find("enclosure").attrib, newest.find("enclosure").attrib)
            with self.assertRaisesRegex(SystemExit, "newer"):
                appcast.retained_items("1.0.0", "1100.0.99", "arm64")
            with self.assertRaisesRegex(SystemExit, "newer"):
                appcast.retained_items("1.1.0-beta.1", "1101.0.1", "arm64")

            publish(*draft("1.1.0-beta.3", "1101.0.3", True))
            self.assertEqual(redirects.read_bytes(), patch_links)
            newest, retained = ET.parse(staged).findall("channel/item")
            self.assertEqual(retained.findtext(appcast.SU + "version"), "1100.1.99")
            publish(*draft("1.1.0", "1101.0.99", False))
            self.assertEqual(redirects.read_bytes().count(b"/v1.1.0/"), 3)
            promoted, = ET.parse(staged).findall("channel/item")
            self.assertIsNone(promoted.find(appcast.SU + "channel"))
