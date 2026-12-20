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
            "SENTRY_DSN": "https://key@example.invalid/1",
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
        self.assertEqual([cmd[0] for cmd in self.commands], ["dsymutil", "hdiutil", "hdiutil"])

    def test_draft_targets_commit_after_ticket_validation(self):
        self.build("--draft")
        upload = self.commands[-1]
        self.assertEqual(upload[:3], ("gh", "release", "create"))
        self.assertIn("--draft", upload)
        self.assertIn("--prerelease", upload)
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
