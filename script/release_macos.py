#!/usr/bin/env python3
"""Build a local Neon Ink installer, notarize a test installer or stage a GitHub draft."""
import argparse
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile

import appcast
from appcast import BUNDLE_ID, REPO
from swift_work import build_job_flags, checkout_lock, swift_environment

ROOT = Path(__file__).resolve().parents[1]
ICONS_DIR = Path("Sources/NeonInk/AppIcons")
AGENT_ICONS = ("claude-color.png", "claudecode-color.png", "codex-color.png", "cursor.png", "grokbot.png", "mcp.png", "LobeHub-LICENSE")
WELCOME_ASSETS = ("aurora.png", "ridge.png", "Night-Desk.mp3")
FIELD_NOTES = (
    "Exposure.html", "Night-Watch.html", "Iceland/Aurora.md", "Iceland/Lagoon.md",
    "Iceland/Lagoon.stl", "Iceland/Reykjavik.md", "Iceland/Shoot-Plan.md",
    "Iceland/Waterfalls.md", "Iceland/sky.png",
)
APP_ICONS = (
    "Paper.icns", "Parchment.icns", "SeaGlass.icns", "Daybreak.icns", "Porcelain.icns",
    "Midnight.icns", "Ember.icns", "DeepWater.icns", "Neon.icns", "Aurora.icns", "Silver.icns",
)
SENTRY_KEYS = ("NeonInkSentryDSN", "NeonInkSentryEnvironment")
SPARKLE_TOOLS = ("generate_keys", "sign_update")

RESOURCE_BUNDLES = (
    "MarkdownKit_MarkdownKit.bundle", "MathJaxSwift_MathJaxSwift.bundle",
    "Sentry_SentryObjCInternal.bundle",
    "swift-crypto_Crypto.bundle", "swift-nio_NIOPosix.bundle",
)
THIRD_PARTY_PACKAGES = (
    "sentry-cocoa", "FluidAudio",
    "swift-sdk", "swift-nio", "swift-system", "swift-atomics", "swift-collections",
    "swift-crypto", "swift-asn1", "swift-log", "Yams",
)
THIRD_PARTY_NOTICES = (
    ("NOTICE.txt", "NOTICE"),
    ("THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md"),
)


def run(*args):
    subprocess.run(args, check=True, env=swift_environment() if args[0] == "swift" else None)


def read(*args):
    return subprocess.check_output(args, text=True, env=swift_environment() if args[0] == "swift" else None).strip()


def notarize(submission, ticket_target, profile):
    run("xcrun", "notarytool", "submit", submission, "--keychain-profile", profile, "--wait")
    run("xcrun", "stapler", "staple", ticket_target)
    run("xcrun", "stapler", "validate", ticket_target)


def check_sparkle_tools():
    tools = appcast.TOOLS if appcast.TOOLS.is_absolute() else ROOT / appcast.TOOLS
    missing = [name for name in SPARKLE_TOOLS
               if not (tools / name).is_file() or not os.access(tools / name, os.X_OK)]
    if missing:
        raise SystemExit(
            f"Missing Sparkle tools ({', '.join(missing)}) under {appcast.TOOLS}. "
            "Run `swift build` first to install the pinned Sparkle tools."
        )


# Keychain ties the saved CLI token to this signing identifier. Keep it stable across releases.
HELPER_ID = "neonink"


def check_sentry_cli():
    if shutil.which("sentry") is None:
        raise SystemExit(
            "Missing `sentry` CLI on PATH. Install the Sentry CLI (https://cli.sentry.dev) "
            "for draft debug-symbol uploads."
        )
    # Keep account details out of build logs. Project upload rights are checked
    # by Sentry itself when the verified symbols are uploaded.
    try:
        subprocess.run(["sentry", "auth", "status"], check=True, timeout=30,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        raise SystemExit("Check `sentry auth status` before staging a draft.") from None


def check_source(commit, tag=None):
    if read("git", "status", "--porcelain") or read("git", "rev-parse", "HEAD") != commit:
        raise SystemExit("Developer ID builds require a clean checkout of the commit being shipped.")
    if tag is None:
        return
    run("gh", "api", "--silent", f"repos/{REPO}/commits/{commit}")
    if read("git", "ls-remote", "--tags", f"https://github.com/{REPO}.git", f"refs/tags/{tag}"):
        raise SystemExit(f"{tag} already exists. Choose a new version.")


def sentry_settings(identity):
    """Crash reporting stays off in builds made without SENTRY_DSN."""
    dsn = os.getenv("SENTRY_DSN", "").strip()
    if not dsn:
        return {}
    return dict(NeonInkSentryDSN=dsn,
                NeonInkSentryEnvironment="production" if identity != "-" else "local")


BUILD_FLAGS = ["-c", "release", "--disable-automatic-resolution"]


def write_dsym(output, binary_dir):
    """Keep debug symbols beside the DMG so Sentry can name Neon Ink's stack frames."""
    dsym = output / "NeonInk.dSYM"
    run("dsymutil", binary_dir / "NeonInk", "-o", dsym)
    return dsym


def base_info(version, build, commit):
    markdown = "net.daringfireball.markdown"
    aliases = "app.neonink.markdown-aliases"
    return dict(
        CFBundleIdentifier=BUNDLE_ID,
        CFBundleURLTypes=[dict(CFBundleURLName=BUNDLE_ID + ".note", CFBundleURLSchemes=["neonink"],
                               CFBundleTypeRole="Viewer")],
        CFBundleExecutable="NeonInk",
        CFBundleDocumentTypes=[dict(
            CFBundleTypeName="Markdown",
            CFBundleTypeRole="Editor",
            LSHandlerRank="Alternate",
            LSItemContentTypes=[markdown, aliases],
        )],
        UTImportedTypeDeclarations=[dict(
            UTTypeIdentifier=markdown,
            UTTypeDescription="Markdown",
            UTTypeConformsTo=["public.plain-text"],
            UTTypeTagSpecification={"public.filename-extension": ["md", "markdown"]},
        ), dict(
            # Launch Services can prefer an existing Markdown declaration without merging its tags.
            UTTypeIdentifier=aliases,
            UTTypeDescription="Markdown",
            UTTypeConformsTo=[markdown],
            UTTypeTagSpecification={"public.filename-extension": ["mdown", "mkd"]},
        )],
        NSMicrophoneUsageDescription="Neon Ink uses the microphone to turn your speech into text on this Mac.",
        CFBundleName="Neon Ink",
        CFBundleIconFile="Neon.icns",
        CFBundlePackageType="APPL",
        CFBundleShortVersionString=version.split("-")[0],
        CFBundleVersion=build,
        NeonInkVersion=version,
        NeonInkCommit=commit,
        LSMinimumSystemVersion=appcast.MINIMUM_MACOS,
        NSHighResolutionCapable=True,
        UTExportedTypeDeclarations=[dict(
            UTTypeIdentifier="app.neonink.library-item",
            UTTypeConformsTo=["public.data"],
            UTTypeDescription="Neon Ink Library Item",
        )],
    )


def required_third_party_licenses():
    names = []
    for package in THIRD_PARTY_PACKAGES:
        names.append(f"{package}-LICENSE")
        checkout = ROOT / ".build/checkouts" / package
        for notice_name, suffix in THIRD_PARTY_NOTICES:
            if (checkout / notice_name).is_file():
                names.append(f"{package}-{suffix}")
    return names


@contextmanager
def output_lock(output):
    # Keep the sibling lock file in place for other waiting packagers.
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.with_name(output.name + ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def promote_artifacts(output, *files):
    """Roll back the whole set if any move from the staging directory fails."""
    destinations = tuple(output / file.name for file in files)
    with ExitStack() as rollback:
        for staged, destination in zip(files, destinations):
            if destination.is_symlink() or (destination.exists() and destination.is_dir() != staged.is_dir()):
                raise SystemExit(f"Unexpected release artifact at {destination}")
            if destination.exists():
                backup = destination.rename(staged.with_name(f"previous-{staged.name}"))
                rollback.callback(backup.rename, destination)
            staged.rename(destination)
            rollback.callback(destination.rename, staged)
        rollback.pop_all()
    return destinations


def build_app(stage, version, commit, identity):
    with checkout_lock(ROOT):
        flags = [*BUILD_FLAGS, *build_job_flags()]
        run("swift", "build", *flags, "--product", "NeonInk")
        run("swift", "build", *flags, "--product", "NeonInkCLI")
        binary_dir = Path(read("swift", "build", *flags, "--show-bin-path"))
        build = stage_app(stage, version, commit, identity, binary_dir)
        # dsymutil also reads object files from the checkout.
        return build, write_dsym(stage.parent, binary_dir)


def validate_field_notes(folder, *, packaged=False):
    for directory in (folder, folder / "Iceland"):
        if directory.is_symlink() or not directory.is_dir():
            raise SystemExit(f"Missing or unsafe Field Notes folder: {directory}")
    for name in FIELD_NOTES:
        asset = folder / name
        if asset.is_symlink() or not asset.is_file() or not asset.stat().st_size:
            raise SystemExit(f"Missing, empty or unsafe Field Notes resource: {name}")
    if packaged and {str(path.relative_to(folder)) for path in folder.rglob("*")} != {*FIELD_NOTES, "Iceland"}:
        raise SystemExit("Unexpected packaged Field Notes resource")


def stage_app(stage, version, commit, identity, binary_dir):
    app = stage / "Neon Ink.app"
    contents = app / "Contents"
    resources = contents / "Resources"
    resources.mkdir(parents=True)
    cli = contents / "Helpers/neonink"
    cli.parent.mkdir()
    shutil.copy2(binary_dir / "NeonInkCLI", cli)
    (contents / "MacOS").mkdir()
    shutil.copy2(binary_dir / "NeonInk", contents / "MacOS/NeonInk")
    for bundle in RESOURCE_BUNDLES:
        shutil.copytree(binary_dir / bundle, resources / bundle)
    (resources / "AgentIcons").mkdir()
    for name in AGENT_ICONS:
        shutil.copy2(ROOT / "Sources/NeonInk/AgentIcons" / name, resources / "AgentIcons" / name)
    seed = ROOT / "demo/Field Notes"
    validate_field_notes(seed)
    (resources / "Field Notes/Iceland").mkdir(parents=True)
    for name in FIELD_NOTES:
        shutil.copyfile(seed / name, resources / "Field Notes" / name)
    (resources / "Welcome").mkdir()
    for name in WELCOME_ASSETS:
        shutil.copy2(ROOT / "Sources/NeonInk/Welcome" / name, resources / "Welcome" / name)
    icons = ROOT / ICONS_DIR
    for name in APP_ICONS:
        shutil.copy2(icons / name, resources / name)
    shutil.copy2(ROOT / appcast.RELEASE_NOTES, resources / "releases.md")
    licenses = resources / "Licenses"
    licenses.mkdir()
    shutil.copy2("LICENSE", licenses)
    markdown = ROOT / ".build/checkouts/MarkdownKit"
    shutil.copy2(markdown / "LICENSE", licenses / "MarkdownKit-LICENSE")
    shutil.copy2(markdown / "THIRD_PARTY_NOTICES.md", licenses)
    # Includes the embedded Mermaid and MathJax notices as well as Swift dependencies.
    shutil.copytree(markdown / "ThirdParty/Licenses", licenses / "ThirdParty/Licenses")
    for package in THIRD_PARTY_PACKAGES:
        checkout = ROOT / ".build/checkouts" / package
        license_file = next(
            (checkout / name for name in ("LICENSE", "LICENSE.txt", "LICENSE.md")
             if (checkout / name).is_file()),
            None,
        )
        if license_file is None:
            raise FileNotFoundError(f"Missing license file for {package}")
        shutil.copy2(license_file, licenses / f"{package}-LICENSE")
        for notice_name, suffix in THIRD_PARTY_NOTICES:
            notice = checkout / notice_name
            if notice.is_file():
                shutil.copy2(notice, licenses / f"{package}-{suffix}")
    shutil.copy2(ROOT / ".build/checkouts/FluidAudio/ThirdPartyLicenses/fastcluster-LICENSE.md", licenses)
    build = appcast.build_number(version)
    info = base_info(version, build, commit)
    info.update(sentry_settings(identity))
    if identity != "-":
        info.update(appcast.settings(platform.machine()))
    shutil.copy2(appcast.TOOLS.parent / "LICENSE", licenses / "Sparkle-LICENSE")
    framework = contents / "Frameworks/Sparkle.framework"
    # Neon Ink is unsandboxed and uses Sparkle's in-process downloader and installer launcher.
    shutil.copytree(binary_dir / "Sparkle.framework", framework, symlinks=True,
                    ignore=shutil.ignore_patterns("Headers", "PrivateHeaders", "Modules", "XPCServices"))
    executable = contents / "MacOS/NeonInk"
    # Change the staged binary before applying its final signature.
    run("codesign", "--remove-signature", executable)
    run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", executable)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    options = ["--options", "runtime", "--timestamp"] if identity != "-" else []
    helpers = framework / "Versions/Current"
    run("codesign", "--force", "--sign", identity, *options, "--identifier", HELPER_ID, cli)
    for target in (helpers / "Autoupdate", helpers / "Updater.app", framework):
        run("codesign", "--force", "--sign", identity, *options, target)
    permissions = ["--entitlements", ROOT / "script/NeonInk.entitlements"] if identity != "-" else []
    run("codesign", "--force", "--sign", identity, *options, *permissions, app)
    run("codesign", "--verify", "--strict", "--deep", app)
    (stage / "Applications").symlink_to("/Applications")
    return info["CFBundleVersion"]


def finder_layout(*args):
    run("uv", "run", "--no-project", "--no-config", "--locked", "--script",
        ROOT / "installer/layout.py", *args)


def create_disk_image(stage, dmg):
    artwork = ROOT / "installer"
    background = stage / ".background"
    background.mkdir(parents=True)
    shutil.copyfile(artwork / "Still-Lake.tiff", background / "Still-Lake.tiff")
    shutil.copyfile(artwork / "Neon-Ink-Volume.icns", stage / ".VolumeIcon.icns")

    # The background alias must reference the file IDs on the actual volume.
    writable = dmg.parent / "writable.dmg"
    run("hdiutil", "create", "-quiet", "-volname", "Neon Ink", "-fs", "HFS+",
        "-format", "UDRW", "-srcfolder", stage, writable)
    # macOS can refuse to mount inside a checkout on an external drive.
    with tempfile.TemporaryDirectory() as tmp:
        mount = Path(tmp) / "Neon Ink"
        run("hdiutil", "attach", "-nobrowse", "-noautoopen", "-quiet", "-mountpoint", mount, writable)
        try:
            run("SetFile", "-a", "C", mount)
            finder_layout(mount)
        finally:
            run("hdiutil", "detach", "-quiet", mount)
    run("hdiutil", "convert", "-quiet", writable, "-format", "UDZO", "-o", dmg)


def verify_layout(mount):
    for name in (".DS_Store", ".background/Still-Lake.tiff", ".VolumeIcon.icns"):
        if not (mount / name).is_file() or not (mount / name).stat().st_size:
            raise SystemExit(f"Missing installer artwork or layout: {name}")
    for name, source in ((".VolumeIcon.icns", "Neon-Ink-Volume.icns"),
                         (".background/Still-Lake.tiff", "Still-Lake.tiff")):
        if (mount / name).read_bytes() != (ROOT / "installer" / source).read_bytes():
            raise SystemExit(f"Incorrect installer artwork: {name}")
    finder_layout(mount, "--verify")
    if read("GetFileInfo", "-aC", mount) != "1":
        raise SystemExit("The installer volume has no custom icon flag.")


def verify_installer(dmg, dsym, version, build, commit, identity="-"):
    """Check the files a tester receives before handing off the image or symbols."""
    run("hdiutil", "verify", "-quiet", dmg)
    with tempfile.TemporaryDirectory() as tmp:
        mount = Path(tmp)
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-quiet",
            "-mountpoint", mount, dmg)
        try:
            verify_layout(mount)
            shortcut = mount / "Applications"
            if not shortcut.is_symlink() or os.readlink(shortcut) != "/Applications":
                raise SystemExit("The installer shortcut must point to /Applications.")
            app = mount / "Neon Ink.app"
            run("codesign", "--verify", "--strict", "--deep", app)
            if identity != "-":
                entitlements = read("codesign", "-d", "--entitlements", "-", "--xml", app)
                if plistlib.loads(entitlements.encode()).get("com.apple.security.device.audio-input") is not True:
                    raise SystemExit("The signed app needs microphone access for dictation.")
                run("xcrun", "stapler", "validate", app)
            contents = app / "Contents"
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            arch = platform.machine()
            expected = base_info(version, build, commit)
            sparkle = appcast.settings(arch)
            sentry = sentry_settings(identity)
            forbidden = []
            if identity != "-":
                if not sentry:
                    raise SystemExit("Developer ID verification requires SENTRY_DSN.")
                expected.update(sparkle)
                expected.update(sentry)
            else:
                forbidden.extend(sparkle)
                if sentry:
                    expected.update(sentry)
                else:
                    forbidden.extend(SENTRY_KEYS)
            for key, value in expected.items():
                actual = info.get(key)
                if type(actual) is not type(value) or actual != value:
                    raise SystemExit(f"Incorrect {key} in the packaged app.")
            for key in forbidden:
                if key in info:
                    raise SystemExit(f"Unexpected {key} in the packaged app.")
            resources = contents / "Resources"
            for bundle in RESOURCE_BUNDLES:
                bundle_dir = resources / bundle
                if not bundle_dir.is_dir() or not any(bundle_dir.iterdir()):
                    raise SystemExit(f"Missing or empty resource bundle: {bundle}")
            validate_field_notes(resources / "Field Notes", packaged=True)
            licenses = resources / "Licenses"
            third_party_dir = licenses / "ThirdParty/Licenses"
            if not third_party_dir.is_dir() or not any(third_party_dir.iterdir()):
                raise SystemExit("Missing or empty packaged resource: Resources/Licenses/ThirdParty/Licenses")
            mermaid = resources / "MarkdownKit_MarkdownKit.bundle/Contents/Resources"
            cli = contents / "Helpers/neonink"
            if not os.access(cli, os.X_OK):
                raise SystemExit("The packaged neonink helper must be executable.")
            required_files = [
                cli,
                mermaid / "mermaid-bootstrap.html",
                mermaid / "mermaid.min.js",
                contents / "Frameworks/Sparkle.framework/Sparkle",
                resources / "releases.md",
                *(resources / name for name in APP_ICONS),
                *(resources / "Welcome" / name for name in WELCOME_ASSETS),
                *(resources / "AgentIcons" / name for name in AGENT_ICONS),
                licenses / "LICENSE",
                licenses / "MarkdownKit-LICENSE",
                licenses / "THIRD_PARTY_NOTICES.md",
                licenses / "Sparkle-LICENSE",
                *(licenses / name for name in required_third_party_licenses()),
            ]
            for asset in required_files:
                if not asset.is_file() or not asset.stat().st_size:
                    raise SystemExit(f"Missing or empty packaged resource: {asset.relative_to(contents)}")
            # dsymutil reads the SwiftPM output. Compare against the executable
            # after install_name_tool, code signing and disk image creation.
            def uuids(path):
                output = read("xcrun", "dwarfdump", "--uuid", path)
                return re.findall(r"^UUID: ([0-9A-Fa-f-]+) \(([^)]+)\)", output, re.MULTILINE)

            binary = uuids(contents / "MacOS/NeonInk")
            if len(binary) != 1 or binary[0][1] != arch or binary != uuids(dsym):
                raise SystemExit("The mounted executable, host architecture and debug symbols must match.")
            # Claude Desktop runs a copy of this helper from outside the app.
            libraries = re.findall(r"^\s+(.+) \(compatibility version", read("otool", "-L", cli), re.MULTILINE)
            if not libraries or not all(path.startswith(("/usr/lib/", "/System/Library/")) for path in libraries):
                raise SystemExit("The packaged neonink helper must link only to system libraries.")
        finally:
            run("hdiutil", "detach", "-quiet", mount)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="e.g. 1.0.0 or 1.0.0-beta.1")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--stage-feed", action="store_true", help="copy a published feed into site/public")
    mode.add_argument("--notarize", action="store_true", help="submit to Apple and keep the verified installer locally")
    mode.add_argument("--draft", action="store_true", help="submit to Apple and upload a GitHub release draft")
    args = parser.parse_args()
    try:
        channel = appcast.release_channel(args.version)
        build = appcast.build_number(args.version)
    except ValueError as error:
        parser.error(str(error))
    os.chdir(ROOT)
    commit = read("git", "rev-parse", "HEAD")
    tag = "v" + args.version
    if args.stage_feed:
        check_sparkle_tools()
        appcast.check_key()
        output = ROOT / ".build/releases" / tag
        with output_lock(output):
            appcast.stage(output, args.version, platform.machine())
        return
    identity = "-"
    signed = args.notarize or args.draft
    if signed:
        identity = os.getenv("NEONINK_SIGN_IDENTITY", "")
        profile = os.getenv("NEONINK_NOTARY_PROFILE")
        if not identity.startswith("Developer ID Application: ") or not profile:
            parser.error("set NEONINK_SIGN_IDENTITY and NEONINK_NOTARY_PROFILE for Developer ID builds")
        if not os.getenv("SENTRY_DSN", "").strip():
            parser.error("set SENTRY_DSN for Developer ID builds so crash reports reach Sentry")
        check_sparkle_tools()
        if args.draft:
            check_sentry_cli()
            appcast.extract_release_notes(args.version, notes_path=ROOT / appcast.RELEASE_NOTES)
        check_source(commit, tag if args.draft else None)
        appcast.check_key()
        if args.draft:
            appcast.retained_items(args.version, build, platform.machine())
    for tool in ("uv", "SetFile", "GetFileInfo"):
        if not shutil.which(tool):
            parser.error(f"Install {tool} before building the disk image. See RELEASING.md.")
    finder_layout("--check")
    suffix = "" if args.draft else "-notarized" if args.notarize else "-local"
    output = ROOT / ".build/releases" / (tag + suffix)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp) / "image"
        dmg = Path(tmp) / f"NeonInk-{args.version}-{platform.machine()}{suffix}.dmg"
        build, dsym = build_app(stage, args.version, commit, identity)
        if signed:
            # Carry a ticket with the installed app even after the image is ejected.
            app = stage / "Neon Ink.app"
            archive = Path(tmp) / "NeonInk.zip"
            run("ditto", "-c", "-k", "--keepParent", app, archive)
            check_source(commit)
            notarize(archive, app, profile)
        create_disk_image(stage, dmg)
        if signed:
            check_source(commit)
            run("codesign", "--sign", identity, "--timestamp", "--identifier", BUNDLE_ID + ".dmg", dmg)
            run("codesign", "--verify", "--strict", dmg)
            notarize(dmg, dmg, profile)
        verify_installer(dmg, dsym, args.version, build, commit, identity)
        checksum = dmg.with_suffix(".dmg.sha256")
        checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
        with output_lock(output):
            if args.draft:
                check_source(commit, tag)
                notes_path = ROOT / appcast.RELEASE_NOTES
                release_notes = appcast.extract_release_notes(args.version, notes_path=notes_path)
                feed = appcast.create(dmg, args.version, build, platform.machine(), notes_path=notes_path)
                samples = Path(read("bash", "demo/prepare-review"))
                check_source(commit)
                samples = samples.rename(Path(tmp) / samples.name)
                dsym, dmg, checksum, feed, samples = promote_artifacts(output, dsym, dmg, checksum, feed, samples)
            else:
                dsym, dmg, checksum = promote_artifacts(output, dsym, dmg, checksum)
            print(dmg, flush=True)
            if args.draft:
                # SENTRY_DSN names the project. Upload only after the final image and feed pass.
                run("sentry", "debug-files", "upload", dsym, "--type", "dsym", "--wait")
                github_notes = (
                    f"{release_notes}\n\n---\n"
                    f"macOS {appcast.MINIMUM_MACOS} or later · {platform.machine()} · {commit}"
                )
                run("gh", "release", "create", tag, dmg, checksum, feed, samples, "--repo", REPO,
                    "--draft", *(["--prerelease"] if channel else []), "--target", commit, "--title", f"Neon Ink {args.version}",
                    "--notes", github_notes)


if __name__ == "__main__":
    main()
