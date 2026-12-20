#!/usr/bin/env python3
"""Build a local Neon Ink beta or explicitly stage a notarized GitHub draft."""
import argparse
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

ROOT = Path(__file__).resolve().parents[1]

RESOURCE_BUNDLES = (
    "MarkdownKit_MarkdownKit.bundle", "MathJaxSwift_MathJaxSwift.bundle",
    "Sentry_SentryObjCInternal.bundle",
    "swift-crypto_Crypto.bundle", "swift-nio_NIOPosix.bundle",
)
THIRD_PARTY_PACKAGES = (
    "sentry-cocoa",
    "swift-sdk", "swift-nio", "swift-system", "swift-atomics", "swift-collections",
    "swift-crypto", "swift-asn1", "swift-log", "Yams",
)


def run(*args):
    subprocess.run(args, check=True)


def read(*args):
    return subprocess.check_output(args, text=True).strip()


def check_source(commit, tag):
    if read("git", "status", "--porcelain") or read("git", "rev-parse", "HEAD") != commit:
        raise SystemExit("Drafts require a clean checkout of the commit being shipped.")
    if read("git", "rev-parse", "--is-shallow-repository") == "true":
        raise SystemExit("A full Git history is required for Sparkle build numbers.")
    run("gh", "api", "--silent", f"repos/{REPO}/commits/{commit}")
    if read("git", "ls-remote", "--tags", f"https://github.com/{REPO}.git", f"refs/tags/{tag}"):
        raise SystemExit(f"{tag} already exists. Increment the beta number.")


def sentry_settings(identity):
    """Crash reporting stays off in builds made without SENTRY_DSN."""
    dsn = os.getenv("SENTRY_DSN", "").strip()
    if not dsn:
        return {}
    return dict(NeonInkSentryDSN=dsn,
                NeonInkSentryEnvironment="production" if identity != "-" else "local")


BUILD_FLAGS = ["-c", "release", "--disable-automatic-resolution"]


def write_dsym(output):
    """Keep debug symbols beside the DMG so Sentry can name Neon Ink's stack frames."""
    binary_dir = Path(read("swift", "build", *BUILD_FLAGS, "--show-bin-path"))
    dsym = output / "NeonInk.dSYM"
    shutil.rmtree(dsym, ignore_errors=True)
    run("dsymutil", binary_dir / "NeonInk", "-o", dsym)
    return dsym


def build_app(stage, version, commit, identity):
    flags = BUILD_FLAGS
    run("swift", "build", *flags, "--product", "NeonInk")
    binary_dir = Path(read("swift", "build", *flags, "--show-bin-path"))
    app = stage / "Neon Ink.app"
    contents = app / "Contents"
    resources = contents / "Resources"
    resources.mkdir(parents=True)
    (contents / "MacOS").mkdir()
    shutil.copy2(binary_dir / "NeonInk", contents / "MacOS/NeonInk")
    for bundle in RESOURCE_BUNDLES:
        shutil.copytree(binary_dir / bundle, resources / bundle)
    icons = ROOT / "Sources/NeonInk/AppIcons"
    for icon in icons.glob("*.icns"):
        shutil.copy2(icon, resources / icon.name)
    if not (resources / "Neon.icns").is_file():
        raise FileNotFoundError("Missing default app icon")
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
        for notice_name, suffix in (("NOTICE.txt", "NOTICE"),
                                    ("THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md")):
            notice = checkout / notice_name
            if notice.is_file():
                shutil.copy2(notice, licenses / f"{package}-{suffix}")
    info = dict(CFBundleIdentifier=BUNDLE_ID, CFBundleExecutable="NeonInk",
                CFBundleName="Neon Ink", CFBundleIconFile="Neon.icns", CFBundlePackageType="APPL",
                CFBundleShortVersionString=version.split("-")[0],
                CFBundleVersion=read("git", "rev-list", "--count", "HEAD"),
                NeonInkVersion=version, NeonInkCommit=commit,
                LSMinimumSystemVersion=appcast.MINIMUM_MACOS, NSHighResolutionCapable=True)
    info.update(sentry_settings(identity))
    if identity != "-":
        info.update(appcast.settings(platform.machine()))
    shutil.copy2(appcast.TOOLS.parent / "LICENSE", licenses / "Sparkle-LICENSE")
    framework = contents / "Frameworks/Sparkle.framework"
    # Neon Ink is unsandboxed and uses Sparkle's in-process downloader and installer launcher.
    shutil.copytree(binary_dir / "Sparkle.framework", framework, symlinks=True,
                    ignore=shutil.ignore_patterns("Headers", "PrivateHeaders", "Modules", "XPCServices"))
    executable = contents / "MacOS/NeonInk"
    run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", executable)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    options = ["--options", "runtime", "--timestamp"] if identity != "-" else []
    helpers = framework / "Versions/Current"
    for target in (helpers / "Autoupdate", helpers / "Updater.app", framework, app):
        run("codesign", "--force", "--sign", identity, *options, target)
    run("codesign", "--verify", "--strict", "--deep", app)
    (stage / "Applications").symlink_to("/Applications")
    return info["CFBundleVersion"]


def verify_installer(dmg, dsym, version, build, commit):
    """Check the files a tester receives before handing off the image or symbols."""
    run("hdiutil", "verify", "-quiet", dmg)
    with tempfile.TemporaryDirectory(dir=dmg.parent) as tmp:
        mount = Path(tmp)
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-quiet",
            "-mountpoint", mount, dmg)
        try:
            if os.readlink(mount / "Applications") != "/Applications":
                raise SystemExit("The installer shortcut must point to /Applications.")
            app = mount / "Neon Ink.app"
            run("codesign", "--verify", "--strict", "--deep", app)
            contents = app / "Contents"
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            expected = dict(CFBundleIdentifier=BUNDLE_ID, CFBundleExecutable="NeonInk",
                            NeonInkVersion=version, CFBundleVersion=build, NeonInkCommit=commit,
                            LSMinimumSystemVersion=appcast.MINIMUM_MACOS)
            for key, value in expected.items():
                if info.get(key) != value:
                    raise SystemExit(f"Incorrect {key} in the packaged app.")
            resources = contents / "Resources"
            mermaid = resources / "MarkdownKit_MarkdownKit.bundle/Contents/Resources"
            for asset in (mermaid / "mermaid-bootstrap.html", mermaid / "mermaid.min.js",
                          resources / "Neon.icns", contents / "Frameworks/Sparkle.framework/Sparkle"):
                if not asset.is_file() or not asset.stat().st_size:
                    raise SystemExit(f"Missing or empty packaged resource: {asset.name}")
            # dsymutil reads the SwiftPM output. Compare against the executable
            # after install_name_tool, code signing and disk image creation.
            def uuids(path):
                output = read("xcrun", "dwarfdump", "--uuid", path)
                return re.findall(r"^UUID: ([0-9A-Fa-f-]+) \(([^)]+)\)", output, re.MULTILINE)

            binary = uuids(contents / "MacOS/NeonInk")
            if len(binary) != 1 or binary[0][1] != platform.machine() or binary != uuids(dsym):
                raise SystemExit("The mounted executable, host architecture and debug symbols must match.")
        finally:
            run("hdiutil", "detach", "-quiet", mount)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="e.g. 0.1.0-beta.1")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--stage-feed", action="store_true", help="copy a published beta feed into site/public")
    mode.add_argument("--draft", action="store_true", help="submit to Apple and upload a GitHub prerelease draft")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*", args.version):
        parser.error("expected X.Y.Z-beta.N with N starting at 1")
    os.chdir(ROOT)
    commit = read("git", "rev-parse", "HEAD")
    tag = "v" + args.version
    if args.stage_feed:
        appcast.check_key()
        appcast.stage(ROOT / ".build/releases" / tag, args.version, platform.machine())
        return
    identity = "-"
    if args.draft:
        identity = os.getenv("NEONINK_SIGN_IDENTITY", "")
        profile = os.getenv("NEONINK_NOTARY_PROFILE")
        if not identity.startswith("Developer ID Application: ") or not profile:
            parser.error("set NEONINK_SIGN_IDENTITY and NEONINK_NOTARY_PROFILE for drafts")
        if not os.getenv("SENTRY_DSN", "").strip():
            parser.error("set SENTRY_DSN for drafts so crash reports reach Sentry")
        check_source(commit, tag)
        appcast.check_key()
    suffix = "" if args.draft else "-local"
    output = ROOT / ".build/releases" / (tag + suffix)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp) / "image"
        dmg = Path(tmp) / f"NeonInk-{args.version}-{platform.machine()}{suffix}.dmg"
        build = build_app(stage, args.version, commit, identity)
        dsym = write_dsym(output)
        run("hdiutil", "create", "-quiet", "-volname", "Neon Ink", "-fs", "HFS+",
            "-format", "UDZO", "-srcfolder", stage, dmg)
        if args.draft:
            run("codesign", "--sign", identity, "--timestamp", "--identifier", BUNDLE_ID + ".dmg", dmg)
            run("codesign", "--verify", "--strict", dmg)
            run("xcrun", "notarytool", "submit", dmg, "--keychain-profile", profile, "--wait")
            run("xcrun", "stapler", "staple", dmg)
            run("xcrun", "stapler", "validate", dmg)
        verify_installer(dmg, dsym, args.version, build, commit)
        checksum = dmg.with_suffix(".dmg.sha256")
        checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
        dmg = dmg.replace(output / dmg.name)
        checksum = checksum.replace(output / checksum.name)
    print(dmg, flush=True)
    if args.draft:
        check_source(commit, tag)
        feed = appcast.create(dmg, args.version, build, platform.machine())
        # SENTRY_DSN names the project. Upload only after the final image and feed pass.
        run("sentry", "debug-files", "upload", dsym, "--type", "dsym", "--wait")
        run("gh", "release", "create", tag, dmg, checksum, feed, "--repo", REPO,
            "--draft", "--prerelease", "--target", commit, "--title", f"Neon Ink {args.version}",
            "--notes", f"macOS {appcast.MINIMUM_MACOS} or later · {platform.machine()} · {commit}")


if __name__ == "__main__":
    main()
