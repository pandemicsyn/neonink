"""Offline release checks. No signing credentials, uploads or real git changes."""
from contextlib import ExitStack
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release_macos as release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.callback(os.chdir, Path.cwd())
        stack.enter_context(patch.object(release, "ROOT", root))
        stack.enter_context(patch.dict(os.environ, {
            "NEONINK_SIGN_IDENTITY": "Developer ID Application: Test",
            "NEONINK_NOTARY_PROFILE": "test",
        }))
        stack.enter_context(patch.object(release, "build_app"))
        stack.enter_context(patch.object(release.appcast, "check_key"))
        stack.enter_context(patch.object(release.appcast, "create", return_value=root / "appcast.xml"))
        self.commands = []
        self.responses = {"rev-parse": "a" * 40}
        stack.enter_context(patch.object(release, "read", lambda *args: self.responses.get(args[1], "")))
        stack.enter_context(patch.object(release, "run", self.record))

    def record(self, *args):
        self.commands.append(args)
        if args[:2] == ("hdiutil", "create"):
            args[-1].write_bytes(b"fixture")

    def build(self, *args):
        with patch("sys.argv", ["release_macos.py", "0.1.0-beta.1", *args]):
            release.main()

    def test_local_never_uploads_even_with_signing_settings(self):
        self.build()
        self.assertEqual([cmd[0] for cmd in self.commands], ["hdiutil", "hdiutil"])

    def test_draft_targets_commit_after_ticket_validation(self):
        self.build("--draft")
        upload = self.commands[-1]
        self.assertEqual(upload[:3], ("gh", "release", "create"))
        self.assertIn("--draft", upload)
        self.assertIn("--prerelease", upload)
        self.assertEqual(upload[upload.index("--target") + 1], "a" * 40)
        self.assertIn(("xcrun", "stapler", "validate"), [cmd[:3] for cmd in self.commands[:-1]])

    def test_dirty_checkout_or_existing_tag_stops_before_packaging(self):
        for key in ("status", "ls-remote"):
            with self.subTest(key=key):
                self.responses[key] = "occupied"
                with self.assertRaises(SystemExit):
                    self.build("--draft")
                del self.responses[key]
                self.assertFalse(any(cmd[0] == "hdiutil" for cmd in self.commands))


class BuildAppPackagingTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.binary_dir = self.root / ".build/arm64-apple-macosx/release"
        self.stage = self.root / "stage"
        self.stage.mkdir()

        # Synthetic release build outputs
        self.binary_dir.mkdir(parents=True)
        (self.binary_dir / "NeonInk").write_bytes(b"fake-app-binary")
        (self.binary_dir / "neonink-mcp").write_bytes(b"fake-mcp-binary")
        for bundle in ("MarkdownKit_MarkdownKit.bundle", "MathJaxSwift_MathJaxSwift.bundle"):
            bundle_dir = self.binary_dir / bundle
            bundle_dir.mkdir()
            (bundle_dir / "placeholder").write_text("ok")

        sparkle = self.binary_dir / "Sparkle.framework"
        (sparkle / "Versions/B").mkdir(parents=True)
        (sparkle / "Versions/B/Autoupdate").write_bytes(b"autoupdate")
        (sparkle / "Versions/B/Updater.app").mkdir()
        (sparkle / "Versions/Current").symlink_to("B")

        # Synthetic source tree files expected by build_app
        (self.root / "LICENSE").write_text("MIT")
        icons = self.root / "Sources/NeonInk/AppIcons"
        icons.mkdir(parents=True)
        (icons / "Neon.icns").write_bytes(b"icns")

        markdown = self.root / ".build/checkouts/MarkdownKit"
        (markdown / "ThirdParty/Licenses").mkdir(parents=True)
        (markdown / "LICENSE").write_text("MIT")
        (markdown / "THIRD_PARTY_NOTICES.md").write_text("notices")

        sparkle_tools = self.root / ".build/artifacts/sparkle/Sparkle/bin"
        sparkle_tools.mkdir(parents=True)
        (sparkle_tools.parent / "LICENSE").write_text("Sparkle MIT")

        stack.callback(os.chdir, Path.cwd())
        os.chdir(self.root)
        stack.enter_context(patch.object(release, "ROOT", self.root))
        stack.enter_context(patch.object(release.appcast, "TOOLS", sparkle_tools))
        self.commands = []
        stack.enter_context(patch.object(release, "run", lambda *args: self.commands.append(args)))
        stack.enter_context(patch.object(release, "read", self.fake_read))

    def fake_read(self, *args):
        if "--show-bin-path" in args:
            return str(self.binary_dir)
        if args[:2] == ("git", "rev-list"):
            return "42"
        return ""

    def test_build_app_bundles_and_signs_neonink_mcp_before_app(self):
        build_number = release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "Developer ID Application: Test")
        self.assertEqual(build_number, "42")

        app = self.stage / "Neon Ink.app"
        mcp_bin = app / "Contents/MacOS/neonink-mcp"
        app_bin = app / "Contents/MacOS/NeonInk"
        self.assertTrue(app_bin.is_file())
        self.assertTrue(mcp_bin.is_file())
        self.assertEqual(mcp_bin.read_bytes(), b"fake-mcp-binary")

        swift_builds = [cmd for cmd in self.commands if cmd[:2] == ("swift", "build")]
        self.assertIn(
            ("swift", "build", "-c", "release", "--disable-automatic-resolution", "--product", "NeonInk"),
            swift_builds,
        )
        self.assertIn(
            ("swift", "build", "-c", "release", "--disable-automatic-resolution", "--product", "neonink-mcp"),
            swift_builds,
        )

        rpath_cmds = [cmd for cmd in self.commands if cmd[0] == "install_name_tool"]
        self.assertEqual(len(rpath_cmds), 1)
        self.assertEqual(rpath_cmds[0][-1], app_bin)

        sign_cmds = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        signed_targets = [cmd[-1] for cmd in sign_cmds]
        self.assertIn(mcp_bin, signed_targets)
        self.assertIn(app, signed_targets)
        self.assertLess(signed_targets.index(mcp_bin), signed_targets.index(app))

        mcp_sign_cmd = sign_cmds[signed_targets.index(mcp_bin)]
        self.assertIn("--options", mcp_sign_cmd)
        self.assertIn("runtime", mcp_sign_cmd)
        self.assertIn("--timestamp", mcp_sign_cmd)

    def test_build_app_adhoc_signs_neonink_mcp_without_runtime_flags(self):
        release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "-")
        mcp_bin = self.stage / "Neon Ink.app/Contents/MacOS/neonink-mcp"
        sign_cmds = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        mcp_sign_cmd = next(cmd for cmd in sign_cmds if cmd[-1] == mcp_bin)
        self.assertEqual(mcp_sign_cmd, ("codesign", "--force", "--sign", "-", mcp_bin))
