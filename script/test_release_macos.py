"""Offline release checks. No signing credentials, uploads or real git changes."""
from contextlib import ExitStack, nullcontext
import fcntl
import hashlib
import os
import plistlib
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release_macos as release
import demo_app

SYSTEM_LIBRARIES = """neonink:
\t/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation (compatibility version 300.0.0, current version 1.0.0)
\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)
"""


class ReleaseTests(unittest.TestCase):
    def test_library_transfer_type(self):
        info = release.base_info("1.0.0-beta.1", "1", "test")
        types = {entry["UTTypeIdentifier"]: entry for entry in info["UTExportedTypeDeclarations"]}
        self.assertEqual(types["app.neonink.library-item"]["UTTypeConformsTo"], ["public.data"])

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.root = root
        stack.callback(os.chdir, Path.cwd())
        stack.enter_context(patch.object(release, "ROOT", root))
        (root / "installer").mkdir()
        for name in ("Still-Lake.tiff", "Neon-Ink-Volume.icns"):
            (root / "installer" / name).write_text(f"artwork for {name}")
        self.sparkle_tools = root / release.appcast.TOOLS
        self.sparkle_tools.mkdir(parents=True)
        for tool in release.SPARKLE_TOOLS:
            path = self.sparkle_tools / tool
            path.write_text("#!/bin/sh\n")
            path.chmod(0o755)
        docs = root / "docs"
        docs.mkdir(parents=True)
        (docs / "releases.md").write_text(
            "# Release notes\n\n"
            "## 1.0 beta 1\n\n"
            "First beta release. See [install guide](install.md#updates).\n",
            encoding="utf-8",
        )
        stack.enter_context(patch.dict(os.environ, {
            "NEONINK_SIGN_IDENTITY": "Developer ID Application: Test",
            "NEONINK_NOTARY_PROFILE": "test",
            "SENTRY_DSN": "https://key@example.invalid/1",
        }))
        stack.enter_context(patch.object(release.shutil, "which", return_value="/usr/local/bin/sentry"))
        self.sentry_status = stack.enter_context(patch.object(release.subprocess, "run"))
        stack.enter_context(patch.object(release, "build_app", side_effect=self.fake_build))
        self.verify_installer = stack.enter_context(patch.object(release, "verify_installer"))
        stack.enter_context(patch.object(release.appcast, "check_key"))

        def create_feed(dmg, version, build, arch, notes_path):
            feed = dmg.parent / release.appcast.filename(arch)
            feed.write_text("new feed")
            return feed

        stack.enter_context(patch.object(release.appcast, "create", side_effect=create_feed))
        self.commands = []
        samples = root / "NeonInk-Review.zip"
        samples.write_bytes(b"review libraries")
        self.responses = {"rev-parse": "a" * 40, "demo/prepare-review": str(samples)}
        stack.enter_context(patch.object(release, "read", lambda *args: self.responses.get(args[1], "")))
        stack.enter_context(patch.object(release, "run", self.record))

    def fake_build(self, stage, *args):
        return "42", release.write_dsym(stage.parent, self.root / "bin")

    def record(self, *args):
        self.commands.append(args)
        if args[0] == "dsymutil":
            (args[-1] / "Contents").mkdir(parents=True)
            (args[-1] / "Contents/marker").write_text("new-dsym")
        elif args[:2] == ("hdiutil", "convert"):
            args[-1].write_bytes(b"fixture")

    def build(self, *args):
        with patch("sys.argv", ["release_macos.py", "1.0.0-beta.1", *args]):
            release.main()

    def test_local_never_uploads_even_with_signing_settings(self):
        self.build()
        self.sentry_status.assert_not_called()
        self.verify_installer.assert_called_once()
        self.assertEqual([cmd[0] for cmd in self.commands],
                         ["uv", "dsymutil", "hdiutil", "hdiutil", "SetFile", "uv", "hdiutil", "hdiutil"])
        self.assertEqual([cmd[1] for cmd in self.commands if cmd[0] == "hdiutil"],
                         ["create", "attach", "detach", "convert"])

    def test_missing_layout_tools_stop_before_notarization(self):
        with patch.object(release.shutil, "which", return_value=None), self.assertRaises(SystemExit):
            self.build("--notarize")
        release.build_app.assert_not_called()
        self.assertEqual(self.commands, [])

    def test_layout_failure_detaches_without_compressing(self):
        def fail_layout(*args):
            if args[0] == "uv" and args[-1] != "--check":
                raise RuntimeError("layout failed")
            self.record(*args)

        with patch.object(release, "run", fail_layout), self.assertRaisesRegex(RuntimeError, "layout failed"):
            self.build()
        self.assertEqual(self.commands[-1][:2], ("hdiutil", "detach"))
        self.verify_installer.assert_not_called()

    def test_images_mount_outside_the_build_folder(self):
        release.create_disk_image(self.root / "image", self.root / "test.dmg")
        attach = next(c for c in self.commands if c[:2] == ("hdiutil", "attach"))
        mount = attach[attach.index("-mountpoint") + 1]
        self.assertFalse(mount.is_relative_to(self.root))
        self.assertIn(("hdiutil", "detach", "-quiet", mount), self.commands)

    def test_layout_requires_artwork_and_custom_icon_flag(self):
        release.create_disk_image(self.root / "image", self.root / "test.dmg")
        mount = self.root / "image"
        with self.assertRaisesRegex(SystemExit, "DS_Store"):
            release.verify_layout(mount)
        (mount / ".DS_Store").write_bytes(b"layout")
        with self.assertRaisesRegex(SystemExit, "custom icon"):
            release.verify_layout(mount)
        self.responses["-aC"] = "1"
        release.verify_layout(mount)
        for name, source in ((".background/Still-Lake.tiff", "Still-Lake.tiff"),
                             (".VolumeIcon.icns", "Neon-Ink-Volume.icns")):
            with self.subTest(name=name):
                artwork = mount / name
                self.assertEqual(artwork.read_text(), f"artwork for {source}")
                artwork.write_text("other artwork")
                with self.assertRaisesRegex(SystemExit, f"Incorrect installer artwork: {name}"):
                    release.verify_layout(mount)
                artwork.write_text(f"artwork for {source}")

    def test_notarize_submits_only_to_apple_and_keeps_the_verified_image_separate(self):
        self.build("--notarize")
        self.sentry_status.assert_not_called()
        release.appcast.create.assert_not_called()
        self.verify_installer.assert_called_once()
        dmg, _, _, _, _, identity = self.verify_installer.call_args.args
        self.assertEqual(identity, "Developer ID Application: Test")
        app = dmg.parent / "image" / "Neon Ink.app"
        archive = dmg.parent / "NeonInk.zip"
        self.assertIn(("ditto", "-c", "-k", "--keepParent", app, archive), self.commands)
        self.assertEqual([cmd for cmd in self.commands if cmd[0] == "xcrun"], [
            ("xcrun", "notarytool", "submit", archive, "--keychain-profile", "test", "--wait"),
            ("xcrun", "stapler", "staple", app),
            ("xcrun", "stapler", "validate", app),
            ("xcrun", "notarytool", "submit", dmg, "--keychain-profile", "test", "--wait"),
            ("xcrun", "stapler", "staple", dmg),
            ("xcrun", "stapler", "validate", dmg),
        ])
        image_index = next(i for i, cmd in enumerate(self.commands) if cmd[:2] == ("hdiutil", "create"))
        self.assertIn(("xcrun", "stapler", "validate", app), self.commands[:image_index])
        self.assertFalse(any(cmd[0] in ("gh", "sentry") for cmd in self.commands))
        output = self.root / ".build/releases/v1.0.0-beta.1-notarized"
        self.assertTrue((output / dmg.name).is_file())
        self.assertTrue((output / dmg.with_suffix(".dmg.sha256").name).is_file())
        self.assertTrue((output / "NeonInk.dSYM").is_dir())

    def test_signing_aborts_before_apple_submission_if_checkout_changes_during_build(self):
        def build_and_edit(*args):
            self.responses["status"] = "edited"
            return self.fake_build(*args)

        release.build_app.side_effect = build_and_edit
        with self.assertRaisesRegex(SystemExit, "clean checkout"):
            self.build("--notarize")
        self.assertFalse(any(cmd[:2] == ("xcrun", "notarytool") for cmd in self.commands))
        self.verify_installer.assert_not_called()

    def require_image_ticket(self, dmg, *_):
        """Stand in for verify_installer once the image itself has a validated ticket."""
        self.assertEqual(self.commands[-1], ("xcrun", "stapler", "validate", dmg))
        self.assertEqual(dmg.suffix, ".dmg")

    def test_invalid_final_image_stops_before_uploads(self):
        def reject(*args):
            self.require_image_ticket(*args)
            raise SystemExit("invalid image")

        self.verify_installer.side_effect = reject
        with self.assertRaisesRegex(SystemExit, "invalid image"):
            self.build("--draft")
        self.assertFalse(any(cmd[0] == "sentry" or cmd[:2] == ("gh", "release") for cmd in self.commands))

    def test_failed_app_ticket_stops_before_creating_the_disk_image(self):
        def reject_ticket(*args):
            if args[:3] == ("xcrun", "stapler", "validate"):
                raise SystemExit("invalid app ticket")
            self.record(*args)

        with patch.object(release, "run", reject_ticket), self.assertRaisesRegex(SystemExit, "invalid app ticket"):
            self.build("--draft")
        self.assertFalse(any(cmd[0] in ("hdiutil", "sentry") or cmd[:2] == ("gh", "release") for cmd in self.commands))

    def test_draft_checks_feed_before_building(self):
        with patch.object(release.appcast, "retained_items", side_effect=SystemExit("conflict")) as check:
            with self.assertRaisesRegex(SystemExit, "conflict"):
                self.build("--draft")
        check.assert_called_once_with("1.0.0-beta.1", "1100.0.1", release.platform.machine())
        release.build_app.assert_not_called()

    def test_stable_draft_and_build_order(self):
        (self.root / "docs/releases.md").write_text("## 1.0\nStable highlights.\n")
        with patch("sys.argv", ["release_macos.py", "1.0.0", "--draft"]):
            release.main()
        upload = self.commands[-1]
        self.assertEqual(upload[:4], ("gh", "release", "create", "v1.0.0"))
        self.assertIn("--draft", upload)
        self.assertNotIn("--prerelease", upload)
        self.assertIn("Stable highlights.", upload[-1])
        versions = ["1.0.0-beta.10", "1.0.0", "1.0.1", "1.1.0-beta.1", "1.1.0"]
        builds = [release.appcast.build_number(version) for version in versions]
        self.assertEqual(builds, ["1100.0.10", "1100.0.99", "1100.1.99", "1101.0.1", "1101.0.99"])
        for invalid in ("90.0.0", "1.100.0", "1.0.100", "1.0.0-beta.99"):
            with self.assertRaises(ValueError):
                release.appcast.build_number(invalid)
        for invalid in ("1.0", "1.0.0-rc.1", "1.0.0-beta.0", "1.0.0-beta.1extra"):
            with self.assertRaises(ValueError):
                release.appcast.release_channel(invalid)

    def test_draft_targets_commit_after_ticket_validation(self):
        self.verify_installer.side_effect = self.require_image_ticket
        self.build("--draft")
        self.assertEqual(self.sentry_status.call_args.args[0], ["sentry", "auth", "status"])
        self.assertEqual(self.sentry_status.call_args.kwargs["stdout"], release.subprocess.DEVNULL)
        self.verify_installer.assert_called_once()
        upload = self.commands[-1]
        self.assertEqual(upload[:3], ("gh", "release", "create"))
        self.assertIn("--draft", upload)
        self.assertIn("--prerelease", upload)
        samples = self.root / ".build/releases/v1.0.0-beta.1/NeonInk-Review.zip"
        feed = samples.parent / release.appcast.filename(release.platform.machine())
        dmg = samples.with_name(f"NeonInk-1.0.0-beta.1-{release.platform.machine()}.dmg")
        checksum = dmg.with_suffix(".dmg.sha256")
        self.assertEqual(upload[4:upload.index("--repo")], (dmg, checksum, feed, samples))
        self.assertFalse(any(str(arg).endswith("NeonInk.zip") for arg in upload))
        self.assertEqual(checksum.read_text(), f"{hashlib.sha256(b'fixture').hexdigest()}  {dmg.name}\n")
        self.assertEqual(dmg.read_bytes(), b"fixture")
        self.assertEqual(feed.read_text(), "new feed")
        self.assertEqual(samples.read_bytes(), b"review libraries")
        notes = upload[upload.index("--notes") + 1]
        self.assertIn("First beta release.", notes)
        self.assertIn("https://neonink.app/install/#updates", notes)
        self.assertIn(f"macOS {release.appcast.MINIMUM_MACOS} or later", notes)
        self.assertEqual(upload[upload.index("--target") + 1], "a" * 40)
        upload_dsym = ("sentry", "debug-files", "upload")
        self.assertIn(upload_dsym, [cmd[:3] for cmd in self.commands[:-1]])

    def test_missing_demo_stops_before_external_uploads(self):
        self.responses["demo/prepare-review"] = "missing/NeonInk-Review.zip"
        with self.assertRaises(FileNotFoundError):
            self.build("--draft")
        self.assertFalse(any(cmd[0] == "sentry" or cmd[:2] == ("gh", "release") for cmd in self.commands))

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

    def test_failed_verification_preserves_previous_release_artifacts(self):
        arch = release.platform.machine()
        for args, suffix in (([], "-local"), (["--notarize"], "-notarized"), (["--draft"], "")):
            with self.subTest(args=args):
                output = self.root / ".build/releases" / f"v1.0.0-beta.1{suffix}"
                output.mkdir(parents=True, exist_ok=True)
                old_dmg = output / f"NeonInk-1.0.0-beta.1-{arch}{suffix}.dmg"
                old_sha = old_dmg.with_suffix(".dmg.sha256")
                old_dsym = output / "NeonInk.dSYM"
                old_dmg.write_bytes(b"previous-dmg")
                old_sha.write_text("previous-sha\n")
                (old_dsym / "Contents").mkdir(parents=True, exist_ok=True)
                (old_dsym / "Contents/marker").write_text("previous-dsym")

                self.verify_installer.side_effect = SystemExit("invalid image")
                with self.assertRaisesRegex(SystemExit, "invalid image"):
                    self.build(*args)

                self.assertEqual(old_dmg.read_bytes(), b"previous-dmg")
                self.assertEqual(old_sha.read_text(), "previous-sha\n")
                self.assertEqual((old_dsym / "Contents/marker").read_text(), "previous-dsym")
                self.assertEqual(sorted(p.name for p in output.iterdir()),
                                 sorted([old_dmg.name, old_sha.name, old_dsym.name]))

    def test_failed_last_move_restores_previous_installer_and_symbols(self):
        staging = self.root / "staging"
        staging.mkdir()
        for base, label in ((self.root, "previous"), (staging, "new")):
            (base / "NeonInk.dSYM").mkdir()
            (base / "NeonInk.dSYM/marker").write_text(label)
            (base / "test.dmg").write_text(label)
            (base / "test.dmg.sha256").write_text(label)

        rename = Path.rename

        def fail_checksum(path, dest):
            if path == staging / "test.dmg.sha256":
                raise OSError("move failed")
            return rename(path, dest)

        with patch.object(Path, "rename", fail_checksum), self.assertRaisesRegex(OSError, "move failed"):
            release.promote_artifacts(self.root, staging / "NeonInk.dSYM",
                                      staging / "test.dmg", staging / "test.dmg.sha256")
        for name in ("NeonInk.dSYM/marker", "test.dmg", "test.dmg.sha256"):
            self.assertEqual((self.root / name).read_text(), "previous")

    def test_failed_draft_preparation_preserves_complete_previous_set(self):
        output = self.root / ".build/releases/v1.0.0-beta.1"
        arch = release.platform.machine()
        dmg = f"NeonInk-1.0.0-beta.1-{arch}.dmg"
        names = ["NeonInk.dSYM/marker", dmg, dmg + ".sha256", release.appcast.filename(arch), "NeonInk-Review.zip"]
        (output / "NeonInk.dSYM").mkdir(parents=True)
        for name in names:
            (output / name).write_text("previous")

        for failure in ("tag", "samples"):
            with self.subTest(failure=failure):
                if failure == "tag":
                    self.verify_installer.side_effect = lambda *_: self.responses.update({"ls-remote": "published"})
                    with self.assertRaisesRegex(SystemExit, "already exists"):
                        self.build("--draft")
                else:
                    self.verify_installer.side_effect = None
                    self.responses.update({"ls-remote": "", "demo/prepare-review": "missing/NeonInk-Review.zip"})
                    with self.assertRaises(FileNotFoundError):
                        self.build("--draft")
                for name in names:
                    self.assertEqual((output / name).read_text(), "previous")

    def test_stage_feed_locks_verified_files_through_copy(self):
        def stage(output, *_):
            with output.with_name(output.name + ".lock").open("a") as handle, self.assertRaises(BlockingIOError):
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)

        (self.root / ".build/releases/v1.0.0-beta.1").mkdir(parents=True)
        with patch.object(release.appcast, "stage", side_effect=stage) as copy:
            self.build("--stage-feed")
        copy.assert_called_once()

    def test_output_lock_covers_replacement_and_draft_uploads(self):
        for flags, suffix in (([], "-local"), (["--notarize"], "-notarized"), (["--draft"], "")):
            output = self.root / ".build/releases" / f"v1.0.0-beta.1{suffix}"
            lock = output.with_name(output.name + ".lock")
            probes = []

            def check_lock(operation):
                with lock.open("a") as handle, self.assertRaises(BlockingIOError):
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                probes.append(operation)

            def promote(directory, *files):
                self.assertEqual(directory, output)
                self.assertEqual(len(files), 5 if flags == ["--draft"] else 3)
                check_lock("promote")
                return tuple(directory / file.name for file in files)

            def run(*args):
                if args[:2] in (("sentry", "debug-files"), ("gh", "release")):
                    check_lock(args[0])
                self.record(*args)

            with patch.object(release, "promote_artifacts", promote), patch.object(release, "run", run):
                self.build(*flags)
            self.assertEqual(probes, ["promote", "sentry", "gh"] if flags == ["--draft"] else ["promote"])
            with lock.open("a") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_successful_draft_promotes_staged_dsym_before_sentry_upload(self):
        output = self.root / ".build/releases/v1.0.0-beta.1"
        old_dsym = output / "NeonInk.dSYM"
        (old_dsym / "Contents").mkdir(parents=True)
        (old_dsym / "Contents/marker").write_text("previous-dsym")
        uploaded = []

        def run(*args):
            if args[:3] == ("sentry", "debug-files", "upload"):
                uploaded.append((args[3] / "Contents/marker").read_text())
            self.record(*args)

        with patch.object(release, "run", run):
            self.build("--draft")
        self.assertEqual(uploaded, ["new-dsym"])

        staged_dmg, staged_dsym, _, _, _, identity = self.verify_installer.call_args.args
        self.assertEqual(staged_dmg.parent, staged_dsym.parent)
        self.assertEqual(staged_dsym.parent.parent, output)
        self.assertEqual(identity, "Developer ID Application: Test")
        self.assertEqual((old_dsym / "Contents/marker").read_text(), "new-dsym")
        sentry_cmd = next(cmd for cmd in self.commands if cmd[0] == "sentry")
        self.assertEqual(sentry_cmd[3], old_dsym)

    def test_draft_preflight_checks_sparkle_tools_and_sentry_cli(self):
        self.sentry_status.side_effect = release.subprocess.CalledProcessError(1, "sentry")
        with self.assertRaisesRegex(SystemExit, "auth status"):
            self.build("--draft")
        self.assertEqual(self.commands, [])
        release.shutil.rmtree(self.sparkle_tools)
        with self.assertRaisesRegex(SystemExit, r"generate_keys, sign_update.*swift build"):
            self.build("--draft")
        self.assertEqual(self.commands, [])

        with patch.object(release.shutil, "which", side_effect=lambda name: None if name == "sentry" else name):
            # Local builds do not require Sparkle tools or the Sentry CLI.
            self.build()
            self.commands.clear()
            self.sparkle_tools.mkdir(parents=True)
            for tool in release.SPARKLE_TOOLS:
                path = self.sparkle_tools / tool
                path.write_text("#!/bin/sh\n")
                path.chmod(0o755)
            # Authentication would now succeed, so only the missing executable can stop the draft.
            self.sentry_status.side_effect = None
            self.sentry_status.reset_mock()
            with self.assertRaisesRegex(SystemExit, "Missing `sentry` CLI"):
                self.build("--draft")
            self.sentry_status.assert_not_called()
            self.assertEqual(self.commands, [])


class BuildAppPackagingTests(unittest.TestCase):
    EXPECTED_BUNDLES = (
        "MarkdownKit_MarkdownKit.bundle",
        "MathJaxSwift_MathJaxSwift.bundle",
        "Sentry_SentryObjCInternal.bundle",
        "swift-crypto_Crypto.bundle",
        "swift-nio_NIOPosix.bundle",
    )
    EXPECTED_LICENSES = {
        "FluidAudio": "LICENSE",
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
        (self.binary_dir / "NeonInkCLI").write_bytes(b"cli")
        (self.binary_dir / "NeonInkCLI").chmod(0o755)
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
        docs = self.root / "docs"
        docs.mkdir(parents=True)
        (docs / "releases.md").write_text("# Release notes\n\n## 1.0 beta 1\n\nFirst beta.\n")
        self.seed = self.root / "demo/Field Notes"
        (self.seed / "Iceland").mkdir(parents=True)
        for name in release.FIELD_NOTES:
            (self.seed / name).write_text(name)
        welcome = self.root / "Sources/NeonInk/Welcome"
        welcome.mkdir(parents=True)
        for name in release.WELCOME_ASSETS:
            (welcome / name).write_bytes(b"resource")
        agents = self.root / "Sources/NeonInk/AgentIcons"
        agents.mkdir(parents=True)
        for name in release.AGENT_ICONS:
            (agents / name).write_bytes(b"resource")
        icons = self.root / "Sources/NeonInk/AppIcons"
        icons.mkdir(parents=True)
        for name in release.APP_ICONS:
            (icons / name).write_bytes(b"icns")

        markdown = self.root / ".build/checkouts/MarkdownKit"
        (markdown / "ThirdParty/Licenses").mkdir(parents=True)
        (markdown / "ThirdParty/Licenses/mermaid-LICENSE").write_text("Mermaid MIT")
        (markdown / "LICENSE").write_text("MarkdownKit MIT")
        (markdown / "THIRD_PARTY_NOTICES.md").write_text("MarkdownKit notices")

        for package, license_name in self.EXPECTED_LICENSES.items():
            checkout = self.root / ".build/checkouts" / package
            checkout.mkdir()
            (checkout / license_name).write_text(f"{package} license")
        (self.root / ".build/checkouts/sentry-cocoa/THIRD_PARTY_NOTICES.md").write_text("Sentry notices")
        fluid = self.root / ".build/checkouts/FluidAudio/ThirdPartyLicenses"
        fluid.mkdir()
        (fluid / "fastcluster-LICENSE.md").write_text("Fastcluster")
        for package in self.EXPECTED_NOTICE_PACKAGES:
            (self.root / ".build/checkouts" / package / "NOTICE.txt").write_text(f"{package} notices")

        sparkle_tools = self.root / ".build/artifacts/sparkle/Sparkle/bin"
        sparkle_tools.mkdir(parents=True)
        (sparkle_tools.parent / "LICENSE").write_text("Sparkle MIT")

        stack.callback(os.chdir, Path.cwd())
        os.chdir(self.root)
        stack.enter_context(patch.object(release, "ROOT", self.root))
        stack.enter_context(patch.object(release.appcast, "TOOLS", sparkle_tools))
        stack.enter_context(patch.dict(os.environ, {
            "SENTRY_DSN": "", "NEONINK_TOOL_CACHE_DIR": str(self.root / "cache"), "NEONINK_BUILD_JOBS": "3"
        }))
        self.commands = []
        stack.enter_context(patch.object(release, "run", lambda *args: self.commands.append(args)))
        stack.enter_context(patch.object(release, "read", self.fake_read))

    def fake_read(self, *args):
        if "--show-bin-path" in args:
            return str(self.binary_dir)
        return ""

    def assert_markdown_open_with(self, info):
        markdown = "net.daringfireball.markdown"
        aliases = "app.neonink.markdown-aliases"
        entry, = info["CFBundleDocumentTypes"]
        self.assertEqual(entry["LSHandlerRank"], "Alternate")
        self.assertEqual(entry["CFBundleTypeRole"], "Editor")
        self.assertCountEqual(entry["LSItemContentTypes"], [markdown, aliases])
        imported = {t["UTTypeIdentifier"]: t for t in info["UTImportedTypeDeclarations"]}
        for identifier, parent, extensions in (
            (markdown, "public.plain-text", ["md", "markdown"]),
            (aliases, markdown, ["mdown", "mkd"]),
        ):
            with self.subTest(identifier=identifier):
                declaration = imported[identifier]
                self.assertEqual(declaration["UTTypeConformsTo"], [parent])
                self.assertEqual(declaration["UTTypeTagSpecification"],
                                 {"public.filename-extension": extensions})

    def test_markdown_open_with(self):
        self.assert_markdown_open_with(release.base_info("1.0.0-beta.1", "1", "test"))

    def inspect(self, symbol_uuid=None, libraries=SYSTEM_LIBRARIES):
        """Answer only for the mounted executables and the symbols beside the image."""
        uuid = f"UUID: {'A' * 36} ({release.platform.machine()})"
        contents = self.stage / "Neon Ink.app/Contents"
        responses = {
            ("xcrun", "dwarfdump", "--uuid", contents / "MacOS/NeonInk"): uuid,
            ("xcrun", "dwarfdump", "--uuid", self.root / "NeonInk.dSYM"): symbol_uuid or uuid,
            ("codesign", "-d", "--entitlements", "-", "--xml", contents.parent):
                plistlib.dumps({"com.apple.security.device.audio-input": True}).decode(),
            ("otool", "-L", contents / "Helpers/neonink"): libraries,
        }

        def read(*args):
            self.assertIn(args, responses)
            return responses[args]

        return patch.object(release, "read", read)

    def test_installer_checks_the_mounted_copy_and_always_detaches(self):
        version, build, commit, contents = self._prepare_mounted_stage()
        image, symbols = self.root / "NeonInk.dmg", self.root / "NeonInk.dSYM"

        def check(symbol_uuid=None, expected_commit=commit):
            self.commands.clear()
            with patch.object(release.tempfile, "TemporaryDirectory",
                              return_value=nullcontext(str(self.stage))), \
                    patch.object(release, "verify_layout") as verify_layout, self.inspect(symbol_uuid):
                try:
                    release.verify_installer(image, symbols, version, build, expected_commit)
                finally:
                    verify_layout.assert_called_once_with(self.stage)
                    self.assertEqual(self.commands[0], ("hdiutil", "verify", "-quiet", image))
                    self.assertIn("-readonly", self.commands[1])
                    self.assertEqual(self.commands[2][-1], contents.parent)
                    self.assertEqual(self.commands[-1], ("hdiutil", "detach", "-quiet", self.stage))

        check()
        with self.assertRaisesRegex(SystemExit, "debug symbols"):
            check(symbol_uuid=f"UUID: {'B' * 36} ({release.platform.machine()})")
        with self.assertRaisesRegex(SystemExit, "NeonInkCommit"):
            check(expected_commit="b" * 40)
        (contents / "Resources/MarkdownKit_MarkdownKit.bundle/Contents/Resources/mermaid.min.js").write_bytes(b"")
        with self.assertRaisesRegex(SystemExit, "mermaid.min.js"):
            check()

    def _prepare_mounted_stage(self, identity="-"):
        version, commit = "1.0.0-beta.1", "a" * 40
        build, _ = release.build_app(self.stage, version, commit, identity)
        contents = self.stage / "Neon Ink.app/Contents"
        (contents / "Frameworks/Sparkle.framework/Sparkle").write_bytes(b"sparkle")
        mermaid = contents / "Resources/MarkdownKit_MarkdownKit.bundle/Contents/Resources"
        mermaid.mkdir(parents=True)
        (mermaid / "mermaid-bootstrap.html").write_text("bootstrap")
        (mermaid / "mermaid.min.js").write_text("script")
        return version, build, commit, contents

    def _verify_stage(self, version, build, commit, identity="-", libraries=SYSTEM_LIBRARIES):
        with patch.object(release.tempfile, "TemporaryDirectory",
                          return_value=nullcontext(str(self.stage))), \
                patch.object(release, "verify_layout"), self.inspect(libraries=libraries):
            release.verify_installer(self.root / "NeonInk.dmg", self.root / "NeonInk.dSYM",
                                     version, build, commit, identity)

    def test_installer_requires_a_helper_that_runs_outside_the_app(self):
        version, build, commit, _ = self._prepare_mounted_stage()
        self._verify_stage(version, build, commit)
        bundled = SYSTEM_LIBRARIES + "\t@rpath/Sparkle.framework/Sparkle (compatibility version 1.0.0, current version 2.0.0)\n"
        for libraries in (bundled, ""):
            with self.subTest(libraries=libraries), self.assertRaisesRegex(SystemExit, "only to system libraries"):
                self._verify_stage(version, build, commit, libraries=libraries)

    def test_installer_requires_executable_cli(self):
        version, build, commit, contents = self._prepare_mounted_stage()
        (contents / "Helpers/neonink").chmod(0o644)
        with self.assertRaisesRegex(SystemExit, "helper must be executable"):
            self._verify_stage(version, build, commit)

    def test_installer_validates_local_and_draft_metadata_without_leaking_secrets(self):
        secret_dsn = "https://secret-token-987@example.invalid/42"
        draft_id = "Developer ID Application: Test"

        # Draft build validates Sparkle + production Sentry keys and hides DSN on failure.
        with patch.dict(os.environ, {"SENTRY_DSN": secret_dsn}):
            version, build, commit, contents = self._prepare_mounted_stage(draft_id)
            self._verify_stage(version, build, commit, draft_id)

            plist_path = contents / "Info.plist"
            original = plistlib.loads(plist_path.read_bytes())

            tampered = dict(original, SUFeedURL="https://evil.invalid/appcast.xml")
            plist_path.write_bytes(plistlib.dumps(tampered))
            with self.assertRaisesRegex(SystemExit, "SUFeedURL"):
                self._verify_stage(version, build, commit, draft_id)

            tampered = dict(original, NeonInkSentryDSN="https://other-secret@example.invalid/99")
            plist_path.write_bytes(plistlib.dumps(tampered))
            with self.assertRaises(SystemExit) as ctx:
                self._verify_stage(version, build, commit, draft_id)
            self.assertIn("NeonInkSentryDSN", str(ctx.exception))
            self.assertNotIn("secret-token-987", str(ctx.exception))
            self.assertNotIn("other-secret", str(ctx.exception))

            tampered = dict(original, NeonInkSentryEnvironment="local")
            plist_path.write_bytes(plistlib.dumps(tampered))
            with self.assertRaisesRegex(SystemExit, "NeonInkSentryEnvironment"):
                self._verify_stage(version, build, commit, draft_id)

            # Local build rejects Sparkle keys even when Sentry matches local mode.
            with self.assertRaisesRegex(SystemExit, "SUFeedURL"):
                self._verify_stage(version, build, commit, "-")

        # Fresh local build with no SENTRY_DSN rejects stray Sentry keys without printing them.
        for child in list(self.stage.iterdir()):
            if child.is_symlink() or child.is_file():
                child.unlink()
            else:
                release.shutil.rmtree(child)
        version, build, commit, contents = self._prepare_mounted_stage("-")
        plist_path = contents / "Info.plist"
        local_info = plistlib.loads(plist_path.read_bytes())
        local_info["NeonInkSentryDSN"] = secret_dsn
        plist_path.write_bytes(plistlib.dumps(local_info))
        with self.assertRaises(SystemExit) as ctx:
            self._verify_stage(version, build, commit, "-")
        self.assertIn("NeonInkSentryDSN", str(ctx.exception))
        self.assertNotIn("secret-token-987", str(ctx.exception))

        # Local build with SENTRY_DSN accepts local environment and rejects production.
        with patch.dict(os.environ, {"SENTRY_DSN": secret_dsn}):
            local_info["NeonInkSentryEnvironment"] = "local"
            plist_path.write_bytes(plistlib.dumps(local_info))
            self._verify_stage(version, build, commit, "-")

            local_info["NeonInkSentryEnvironment"] = "production"
            plist_path.write_bytes(plistlib.dumps(local_info))
            with self.assertRaisesRegex(SystemExit, "NeonInkSentryEnvironment"):
                self._verify_stage(version, build, commit, "-")

    def test_packages_every_app_icon(self):
        icons = Path(__file__).resolve().parents[1] / "Sources/NeonInk/AppIcons"
        self.assertCountEqual(release.APP_ICONS, [path.name for path in icons.glob("*.icns")])

    def test_packages_every_agent_icon_and_license(self):
        icons = Path(__file__).resolve().parents[1] / "Sources/NeonInk/AgentIcons"
        self.assertCountEqual(release.AGENT_ICONS, [
            path.name for path in icons.iterdir() if not path.name.startswith(".")
        ])

    def test_demo_pins_helper_without_claiming_links_or_replacing_an_existing_app(self):
        (self.root / ".build/debug").symlink_to(self.binary_dir)
        session = self.root / ".build/aurora.demo123"
        session.mkdir()
        with patch.dict(os.environ, {"SENTRY_DSN": "https://key@example.invalid/1"}), \
                patch.object(demo_app.subprocess, "check_output", return_value="CDHash=" + "a" * 40 + "\n"):
            app = demo_app.stage_demo(session)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], "app.neonink.dev.aurora.demo123")
        self.assertEqual(info["NeonInkHelperCDHash"], "a" * 40)
        self.assertEqual((app / "Contents/Helpers/neonink").read_bytes(), b"cli")
        for key in ("CFBundleURLTypes", "CFBundleDocumentTypes", "UTImportedTypeDeclarations",
                    "UTExportedTypeDeclarations", "SUFeedURL", *release.SENTRY_KEYS):
            self.assertNotIn(key, info)
        self.assertEqual(self.commands[-2][-3:-1], ("--identifier", info["CFBundleIdentifier"]))
        self.assertEqual(self.commands[-1][:4], ("codesign", "--verify", "--strict", "--deep"))
        with self.assertRaises(FileExistsError):
            demo_app.stage_demo(session)

    def test_demo_rejects_other_locations_and_missing_helper_identity(self):
        with self.assertRaises(ValueError):
            demo_app.stage_demo(self.root)
        (self.root / ".build/debug").symlink_to(self.binary_dir)
        session = self.root / ".build/aurora.demo123"
        session.mkdir()
        with patch.object(demo_app.subprocess, "check_output", return_value="CDHash=invalid"), \
                self.assertRaisesRegex(RuntimeError, "bundled demo helper"):
            demo_app.stage_demo(session)
        self.assertEqual(list(session.iterdir()), [])

    def test_field_notes_manifest_matches_the_tracked_demo(self):
        root = Path(__file__).resolve().parents[1]
        if not (root / ".git").exists():
            self.skipTest("Checking the tracked sample needs a checkout")
        paths = subprocess.check_output(
            ["git", "ls-files", "-z", "--", "demo/Field Notes/"], cwd=root
        ).decode().split("\0")
        self.assertCountEqual(release.FIELD_NOTES, [
            name.removeprefix("demo/Field Notes/") for name in paths if name
        ])

    def test_field_notes_stages_only_known_files_and_checks_installer(self):
        release.validate_field_notes(Path(__file__).resolve().parents[1] / "demo/Field Notes")
        (self.seed / ".DS_Store").write_text("private")
        (self.seed / "Iceland/Private.md").write_text("private")
        version, build, commit, contents = self._prepare_mounted_stage()
        folder = contents / "Resources/Field Notes"
        self.assertCountEqual(release.FIELD_NOTES, [
            str(path.relative_to(folder)) for path in folder.rglob("*") if path.is_file()
        ])
        for name in release.FIELD_NOTES:
            self.assertEqual((folder / name).read_text(), name)
        (folder / ".DS_Store").touch()
        with self.assertRaisesRegex(SystemExit, "Unexpected packaged Field Notes"):
            self._verify_stage(version, build, commit)

    def test_field_notes_rejects_empty_or_linked_sources(self):
        asset = self.seed / "Iceland/sky.png"
        asset.write_bytes(b"")
        with self.assertRaisesRegex(SystemExit, "sky.png"):
            release.validate_field_notes(self.seed)
        asset.unlink()
        asset.symlink_to(self.root / "LICENSE")
        with self.assertRaisesRegex(SystemExit, "sky.png"):
            release.validate_field_notes(self.seed)
        (self.seed / "Iceland").rename(self.seed / "elsewhere")
        (self.seed / "Iceland").symlink_to("elsewhere")
        with self.assertRaisesRegex(SystemExit, "unsafe Field Notes folder"):
            release.validate_field_notes(self.seed)

    def test_packages_every_welcome_asset(self):
        welcome = Path(__file__).resolve().parents[1] / "Sources/NeonInk/Welcome"
        self.assertCountEqual(release.WELCOME_ASSETS, [
            path.name for path in welcome.iterdir() if not path.name.startswith(".")
        ])

    def test_installer_checks_resource_bundles_icons_and_licenses(self):
        version, build, commit, contents = self._prepare_mounted_stage("-")
        resources = contents / "Resources"
        self._verify_stage(version, build, commit, "-")

        cases = (
            ("Sentry_SentryObjCInternal.bundle", resources / "Sentry_SentryObjCInternal.bundle", True),
            ("releases.md", resources / "releases.md", False),
            *((name, resources / name, False) for name in release.APP_ICONS),
            *((name, resources / "Field Notes" / name, False) for name in release.FIELD_NOTES),
            *((name, resources / "Welcome" / name, False) for name in release.WELCOME_ASSETS),
            *((name, resources / "AgentIcons" / name, False) for name in release.AGENT_ICONS),
            ("Sparkle-LICENSE", resources / "Licenses/Sparkle-LICENSE", False),
            ("swift-nio-LICENSE", resources / "Licenses/swift-nio-LICENSE", False),
            ("swift-nio-NOTICE", resources / "Licenses/swift-nio-NOTICE", False),
            ("ThirdParty/Licenses", resources / "Licenses/ThirdParty/Licenses", True),
        )
        for label, target, is_dir in cases:
            with self.subTest(missing=label):
                backup = self.root / "backup-resource"
                target.rename(backup)
                try:
                    with self.assertRaisesRegex(SystemExit, label):
                        self._verify_stage(version, build, commit, "-")
                    if is_dir:
                        target.mkdir()
                        with self.assertRaisesRegex(SystemExit, label):
                            self._verify_stage(version, build, commit, "-")
                        target.rmdir()
                finally:
                    backup.rename(target)

    def test_release_locks_only_its_checkout_through_staging(self):
        def check_checkout(*args):
            with (self.root / ".build/neonink.lock").open("a") as checkout:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(checkout, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertFalse(list((self.root / "cache").glob("swift-*.lock")))
            return "42"

        with patch.object(release, "run", side_effect=check_checkout) as commands, patch.object(
            release, "stage_app", side_effect=check_checkout,
        ):
            result = release.build_app(self.stage, "1.0.0-beta.1", "a" * 40, "-")
            dsym = self.stage.parent / "NeonInk.dSYM"
            commands.assert_any_call("dsymutil", self.binary_dir / "NeonInk", "-o", dsym)
            self.assertEqual(result, ("42", dsym))

    def test_build_app_embeds_mcp_and_sentry_in_signed_release(self):
        with patch.dict(os.environ, {"SENTRY_DSN": "https://key@example.invalid/1"}):
            number, _ = release.build_app(self.stage, "1.0.0-beta.1", "a" * 40, "Developer ID Application: Test")
        self.assertEqual(number, "1100.0.1")
        app = self.stage / "Neon Ink.app"
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertIn("microphone", info["NSMicrophoneUsageDescription"])
        self.assert_markdown_open_with(info)
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertEqual(info["LSMinimumSystemVersion"], "27.0")
        self.assertIn("SUFeedURL", info)
        self.assertEqual(info["NeonInkSentryDSN"], "https://key@example.invalid/1")
        self.assertEqual(info["NeonInkSentryEnvironment"], "production")
        executables = app / "Contents/MacOS"
        self.assertEqual(list(executables.iterdir()), [executables / "NeonInk"])
        builds = [cmd for cmd in self.commands if cmd[:2] == ("swift", "build")]
        self.assertEqual([cmd[-1] for cmd in builds], ["NeonInk", "NeonInkCLI"])
        for cmd in builds:
            self.assertEqual(cmd[cmd.index("--jobs") + 1], "3")
        self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["neonink"])
        cli = app / "Contents/Helpers/neonink"
        self.assertEqual(cli.read_bytes(), b"cli")

        resources = app / "Contents/Resources"
        for bundle in self.EXPECTED_BUNDLES:
            self.assertTrue((resources / bundle).is_dir(), bundle)

        licenses = resources / "Licenses"
        self.assertEqual((licenses / "LICENSE").read_text(), "MIT")
        self.assertEqual((licenses / "MarkdownKit-LICENSE").read_text(), "MarkdownKit MIT")
        self.assertEqual((licenses / "THIRD_PARTY_NOTICES.md").read_text(), "MarkdownKit notices")
        self.assertTrue((licenses / "ThirdParty/Licenses").is_dir())
        self.assertEqual((licenses / "Sparkle-LICENSE").read_text(), "Sparkle MIT")
        self.assertEqual((licenses / "sentry-cocoa-THIRD_PARTY_NOTICES.md").read_text(), "Sentry notices")
        for package in self.EXPECTED_LICENSES:
            self.assertEqual((licenses / f"{package}-LICENSE").read_text(), f"{package} license")
        for package in self.EXPECTED_NOTICE_PACKAGES:
            self.assertEqual((licenses / f"{package}-NOTICE").read_text(), f"{package} notices")

        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        framework = app / "Contents/Frameworks/Sparkle.framework"
        options = ("codesign", "--force", "--sign", "Developer ID Application: Test",
                   "--options", "runtime", "--timestamp")
        # Sign nested code first so the app seals its final signatures.
        self.assertEqual(signs, [
            (*options, "--identifier", "neonink", cli),
            *((*options, target) for target in (
                framework / "Versions/Current/Autoupdate", framework / "Versions/Current/Updater.app", framework,
            )),
            (*options, "--entitlements", release.ROOT / "script/NeonInk.entitlements", app),
        ])

    def test_build_app_adhoc_signs_without_runtime_flags_or_sentry_when_dsn_unset(self):
        release.build_app(self.stage, "1.0.0-beta.1", "a" * 40, "-")
        info = plistlib.loads((self.stage / "Neon Ink.app/Contents/Info.plist").read_bytes())
        self.assertIn("microphone", info["NSMicrophoneUsageDescription"])
        self.assert_markdown_open_with(info)
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertNotIn("SUFeedURL", info)
        self.assertNotIn("NeonInkSentryDSN", info)
        self.assertNotIn("NeonInkSentryEnvironment", info)
        signs = [cmd for cmd in self.commands if cmd[:2] == ("codesign", "--force")]
        self.assertEqual(signs[0][-3:-1], ("--identifier", "neonink"))
        self.assertEqual(signs[-1], ("codesign", "--force", "--sign", "-", self.stage / "Neon Ink.app"))

    def test_build_app_adhoc_embeds_local_sentry_environment_when_dsn_set(self):
        with patch.dict(os.environ, {"SENTRY_DSN": "https://key@example.invalid/1"}):
            release.build_app(self.stage, "1.0.0-beta.1", "a" * 40, "-")
        info = plistlib.loads((self.stage / "Neon Ink.app/Contents/Info.plist").read_bytes())
        self.assertEqual(info["LSMinimumSystemVersion"], release.appcast.MINIMUM_MACOS)
        self.assertNotIn("SUFeedURL", info)
        self.assertEqual(info["NeonInkSentryDSN"], "https://key@example.invalid/1")
        self.assertEqual(info["NeonInkSentryEnvironment"], "local")
