"""Offline release checks. No signing credentials, uploads or real git changes."""
from contextlib import ExitStack
import os
import plistlib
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
        self.assertIn(f"macOS {release.appcast.MINIMUM_MACOS} or later", upload[upload.index("--notes") + 1])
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
        for bundle in release.RESOURCE_BUNDLES:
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

        for package in release.MCP_DEPENDENCIES:
            checkout = self.root / ".build/checkouts" / package
            checkout.mkdir()
            (checkout / ("LICENSE" if package == "swift-sdk" else "LICENSE.txt")).write_text(package)
        (self.root / ".build/checkouts/swift-nio/NOTICE.txt").write_text("NIO notices")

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

    def test_build_app_embeds_mcp_in_main_executable(self):
        number = release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "Developer ID Application: Test")
        self.assertEqual(number, "42")
        app = self.stage / "Neon Ink.app"
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertIn("SUFeedURL", info)
        executables = app / "Contents/MacOS"
        self.assertEqual(list(executables.iterdir()), [executables / "NeonInk"])
        self.assertEqual([cmd[-1] for cmd in self.commands if cmd[:2] == ("swift", "build")], ["NeonInk"])

        resources = app / "Contents/Resources"
        self.assertTrue((resources / "swift-nio_NIOPosix.bundle").is_dir())
        self.assertTrue((resources / "swift-crypto_Crypto.bundle").is_dir())
        self.assertEqual((resources / "Licenses/swift-sdk-LICENSE").read_text(), "swift-sdk")
        self.assertEqual((resources / "Licenses/swift-nio-NOTICE").read_text(), "NIO notices")
        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        self.assertEqual(signs[-1][-1], app)
        self.assertIn("runtime", signs[-1])
        self.assertIn("--timestamp", signs[-1])

    def test_build_app_adhoc_signs_without_runtime_flags(self):
        release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "-")
        info = plistlib.loads((self.stage / "Neon Ink.app/Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertNotIn("SUFeedURL", info)
        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        self.assertEqual(signs[-1], ("codesign", "--force", "--sign", "-", self.stage / "Neon Ink.app"))
