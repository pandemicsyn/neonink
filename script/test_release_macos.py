"""Offline release checks. No signing credentials, uploads or real git changes."""
from contextlib import ExitStack, nullcontext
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
            "SENTRY_DSN": "https://key@example.invalid/1",
        }))
        stack.enter_context(patch.object(release, "build_app"))
        self.verify_installer = stack.enter_context(patch.object(release, "verify_installer"))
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
        self.verify_installer.assert_called_once()
        self.assertEqual([cmd[0] for cmd in self.commands], ["dsymutil", "hdiutil"])

    def test_invalid_final_image_stops_before_uploads(self):
        self.verify_installer.side_effect = SystemExit("invalid image")
        with self.assertRaisesRegex(SystemExit, "invalid image"):
            self.build("--draft")
        self.assertIn(("xcrun", "stapler", "validate"), [cmd[:3] for cmd in self.commands])
        self.assertFalse(any(cmd[0] == "sentry" or cmd[:2] == ("gh", "release") for cmd in self.commands))

    def test_draft_targets_commit_after_ticket_validation(self):
        self.build("--draft")
        self.verify_installer.assert_called_once()
        upload = self.commands[-1]
        self.assertEqual(upload[:3], ("gh", "release", "create"))
        self.assertIn("--draft", upload)
        self.assertIn("--prerelease", upload)
        self.assertIn(f"macOS {release.appcast.MINIMUM_MACOS} or later", upload[upload.index("--notes") + 1])
        self.assertEqual(upload[upload.index("--target") + 1], "a" * 40)
        self.assertIn(("xcrun", "stapler", "validate"), [cmd[:3] for cmd in self.commands[:-1]])
        upload_dsym = ("sentry", "debug-files", "upload")
        self.assertIn(upload_dsym, [cmd[:3] for cmd in self.commands[:-1]])

    def test_draft_requires_sentry_dsn(self):
        with patch.dict(os.environ, {"SENTRY_DSN": ""}):
            with self.assertRaises(SystemExit):
                self.build("--draft")
        self.assertEqual(self.commands, [])

    def test_sentry_settings_follow_signing_identity(self):
        self.assertEqual(release.sentry_settings("-")["NeonInkSentryEnvironment"], "local")
        production = release.sentry_settings("Developer ID Application: Test")
        self.assertEqual(production, {"NeonInkSentryDSN": "https://key@example.invalid/1",
                                      "NeonInkSentryEnvironment": "production"})
        with patch.dict(os.environ, {"SENTRY_DSN": " "}):
            self.assertEqual(release.sentry_settings("-"), {})

    def test_dirty_checkout_or_existing_tag_stops_before_packaging(self):
        for key in ("status", "ls-remote"):
            with self.subTest(key=key):
                self.responses[key] = "occupied"
                with self.assertRaises(SystemExit):
                    self.build("--draft")
                del self.responses[key]
                self.assertFalse(any(cmd[0] == "hdiutil" for cmd in self.commands))


class BuildAppPackagingTests(unittest.TestCase):
    EXPECTED_BUNDLES = (
        "MarkdownKit_MarkdownKit.bundle",
        "MathJaxSwift_MathJaxSwift.bundle",
        "Sentry_SentryObjCInternal.bundle",
        "swift-crypto_Crypto.bundle",
        "swift-nio_NIOPosix.bundle",
    )
    EXPECTED_LICENSES = {
        "sentry-cocoa": "LICENSE.md",
        "swift-sdk": "LICENSE",
        "swift-nio": "LICENSE.txt",
        "swift-system": "LICENSE.txt",
        "swift-atomics": "LICENSE.txt",
        "swift-collections": "LICENSE.txt",
        "swift-crypto": "LICENSE.txt",
        "swift-asn1": "LICENSE.txt",
        "swift-log": "LICENSE.txt",
        "Yams": "LICENSE",
    }
    EXPECTED_NOTICE_PACKAGES = ("swift-nio", "swift-crypto", "swift-asn1", "swift-log")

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
        for bundle in self.EXPECTED_BUNDLES:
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
        (markdown / "LICENSE").write_text("MarkdownKit MIT")
        (markdown / "THIRD_PARTY_NOTICES.md").write_text("MarkdownKit notices")

        for package, license_name in self.EXPECTED_LICENSES.items():
            checkout = self.root / ".build/checkouts" / package
            checkout.mkdir()
            (checkout / license_name).write_text(f"{package} license")
        (self.root / ".build/checkouts/sentry-cocoa/THIRD_PARTY_NOTICES.md").write_text("Sentry notices")
        for package in self.EXPECTED_NOTICE_PACKAGES:
            (self.root / ".build/checkouts" / package / "NOTICE.txt").write_text(f"{package} notices")

        sparkle_tools = self.root / ".build/artifacts/sparkle/Sparkle/bin"
        sparkle_tools.mkdir(parents=True)
        (sparkle_tools.parent / "LICENSE").write_text("Sparkle MIT")

        stack.callback(os.chdir, Path.cwd())
        os.chdir(self.root)
        stack.enter_context(patch.object(release, "ROOT", self.root))
        stack.enter_context(patch.object(release.appcast, "TOOLS", sparkle_tools))
        stack.enter_context(patch.dict(os.environ, {"SENTRY_DSN": ""}))
        self.commands = []
        stack.enter_context(patch.object(release, "run", lambda *args: self.commands.append(args)))
        stack.enter_context(patch.object(release, "read", self.fake_read))

    def fake_read(self, *args):
        if "--show-bin-path" in args:
            return str(self.binary_dir)
        if args[:2] == ("git", "rev-list"):
            return "42"
        return ""

    def test_installer_checks_the_mounted_copy_and_always_detaches(self):
        version, commit = "0.1.0-beta.1", "a" * 40
        build = release.build_app(self.stage, version, commit, "-")
        contents = self.stage / "Neon Ink.app/Contents"
        (contents / "Frameworks/Sparkle.framework/Sparkle").write_bytes(b"sparkle")
        mermaid = contents / "Resources/MarkdownKit_MarkdownKit.bundle/Contents/Resources"
        mermaid.mkdir(parents=True)
        (mermaid / "mermaid-bootstrap.html").write_text("bootstrap")
        (mermaid / "mermaid.min.js").write_text("script")
        uuid = f"UUID: {'A' * 36} ({release.platform.machine()})"
        image, symbols = self.root / "NeonInk.dmg", self.root / "NeonInk.dSYM"

        def check(symbol_uuid=uuid, expected_commit=commit):
            self.commands.clear()
            with patch.object(release.tempfile, "TemporaryDirectory",
                              return_value=nullcontext(str(self.stage))), \
                    patch.object(release, "read", side_effect=[uuid, symbol_uuid]):
                try:
                    release.verify_installer(image, symbols, version, build, expected_commit)
                finally:
                    self.assertEqual(self.commands[0], ("hdiutil", "verify", "-quiet", image))
                    self.assertIn("-readonly", self.commands[1])
                    self.assertEqual(self.commands[2][-1], contents.parent)
                    self.assertEqual(self.commands[-1], ("hdiutil", "detach", "-quiet", self.stage))

        check()
        with self.assertRaisesRegex(SystemExit, "debug symbols"):
            check(symbol_uuid=uuid.replace("A", "B"))
        with self.assertRaisesRegex(SystemExit, "NeonInkCommit"):
            check(expected_commit="b" * 40)
        (mermaid / "mermaid.min.js").write_bytes(b"")
        with self.assertRaisesRegex(SystemExit, "mermaid.min.js"):
            check()

    def test_build_app_embeds_mcp_and_sentry_in_signed_release(self):
        with patch.dict(os.environ, {"SENTRY_DSN": "https://key@example.invalid/1"}):
            number = release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "Developer ID Application: Test")
        self.assertEqual(number, "42")
        app = self.stage / "Neon Ink.app"
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertEqual(info["LSMinimumSystemVersion"], "27.0")
        self.assertIn("SUFeedURL", info)
        self.assertEqual(info["NeonInkSentryDSN"], "https://key@example.invalid/1")
        self.assertEqual(info["NeonInkSentryEnvironment"], "production")
        executables = app / "Contents/MacOS"
        self.assertEqual(list(executables.iterdir()), [executables / "NeonInk"])
        self.assertEqual([cmd[-1] for cmd in self.commands if cmd[:2] == ("swift", "build")], ["NeonInk"])

        resources = app / "Contents/Resources"
        for bundle in self.EXPECTED_BUNDLES:
            self.assertTrue((resources / bundle).is_dir(), bundle)

        licenses = resources / "Licenses"
        self.assertEqual((licenses / "LICENSE").read_text(), "MIT")
        self.assertEqual((licenses / "MarkdownKit-LICENSE").read_text(), "MarkdownKit MIT")
        self.assertEqual((licenses / "THIRD_PARTY_NOTICES.md").read_text(), "MarkdownKit notices")
        self.assertTrue((licenses / "ThirdParty/Licenses").is_dir())
        self.assertEqual((licenses / "Sparkle-LICENSE").read_text(), "Sparkle MIT")
        self.assertEqual((licenses / "sentry-cocoa-LICENSE").read_text(), "sentry-cocoa license")
        self.assertEqual((licenses / "sentry-cocoa-THIRD_PARTY_NOTICES.md").read_text(), "Sentry notices")
        for package in self.EXPECTED_LICENSES:
            self.assertEqual((licenses / f"{package}-LICENSE").read_text(), f"{package} license")
        for package in self.EXPECTED_NOTICE_PACKAGES:
            self.assertEqual((licenses / f"{package}-NOTICE").read_text(), f"{package} notices")

        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        self.assertEqual(signs[-1][-1], app)
        self.assertIn("runtime", signs[-1])
        self.assertIn("--timestamp", signs[-1])

    def test_build_app_adhoc_signs_without_runtime_flags_or_sentry_when_dsn_unset(self):
        release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "-")
        info = plistlib.loads((self.stage / "Neon Ink.app/Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertNotIn("SUFeedURL", info)
        self.assertNotIn("NeonInkSentryDSN", info)
        self.assertNotIn("NeonInkSentryEnvironment", info)
        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        self.assertEqual(signs[-1], ("codesign", "--force", "--sign", "-", self.stage / "Neon Ink.app"))

    def test_build_app_adhoc_embeds_local_sentry_environment_when_dsn_set(self):
        with patch.dict(os.environ, {"SENTRY_DSN": "https://key@example.invalid/1"}):
            release.build_app(self.stage, "0.1.0-beta.1", "a" * 40, "-")
        info = plistlib.loads((self.stage / "Neon Ink.app/Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertNotIn("SUFeedURL", info)
        self.assertEqual(info["NeonInkSentryDSN"], "https://key@example.invalid/1")
        self.assertEqual(info["NeonInkSentryEnvironment"], "local")
