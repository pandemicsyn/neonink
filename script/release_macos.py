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

ROOT = Path(__file__).resolve().parents[1]
REPO = "pandemicsyn/neonink"
BUNDLE_ID = "app.neonink.NeonInk"


def run(*args):
    subprocess.run(args, check=True)


def read(*args):
    return subprocess.check_output(args, text=True).strip()


def check_source(commit, tag):
    if read("git", "status", "--porcelain") or read("git", "rev-parse", "HEAD") != commit:
        raise SystemExit("Drafts require a clean checkout of the commit being shipped.")
    run("gh", "api", "--silent", f"repos/{REPO}/commits/{commit}")
    if read("git", "ls-remote", "--tags", f"https://github.com/{REPO}.git", f"refs/tags/{tag}"):
        raise SystemExit(f"{tag} already exists. Increment the beta number.")


def build_app(stage, version, commit, identity):
    flags = ["-c", "release", "--disable-automatic-resolution"]
    run("swift", "build", *flags, "--product", "NeonInk")
    binary_dir = Path(read("swift", "build", *flags, "--show-bin-path"))
    app = stage / "Neon Ink.app"
    contents = app / "Contents"
    resources = contents / "Resources"
    resources.mkdir(parents=True)
    (contents / "MacOS").mkdir()
    shutil.copy2(binary_dir / "NeonInk", contents / "MacOS/NeonInk")
    for bundle in ("MarkdownKit_MarkdownKit.bundle", "MathJaxSwift_MathJaxSwift.bundle"):
        shutil.copytree(binary_dir / bundle, resources / bundle)
    licenses = resources / "Licenses"
    licenses.mkdir()
    shutil.copy2("LICENSE", licenses)
    markdown = ROOT / ".build/checkouts/MarkdownKit"
    shutil.copy2(markdown / "LICENSE", licenses / "MarkdownKit-LICENSE")
    shutil.copy2(markdown / "THIRD_PARTY_NOTICES.md", licenses)
    # Includes the embedded Mermaid and MathJax notices as well as Swift dependencies.
    shutil.copytree(markdown / "ThirdParty/Licenses", licenses / "ThirdParty/Licenses")
    info = dict(CFBundleIdentifier=BUNDLE_ID, CFBundleExecutable="NeonInk",
                CFBundleName="Neon Ink", CFBundlePackageType="APPL",
                CFBundleShortVersionString=version.split("-")[0],
                CFBundleVersion=read("git", "rev-list", "--count", "HEAD"),
                NeonInkVersion=version, NeonInkCommit=commit,
                LSMinimumSystemVersion="26.0", NSHighResolutionCapable=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    timestamp = ["--timestamp"] if identity != "-" else []
    run("codesign", "--force", "--sign", identity, "--options", "runtime", *timestamp, app)
    run("codesign", "--verify", "--strict", "--deep", app)
    (stage / "Applications").symlink_to("/Applications")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="e.g. 0.1.0-beta.1")
    parser.add_argument("--draft", action="store_true", help="submit to Apple and upload a GitHub prerelease draft")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*", args.version):
        parser.error("expected X.Y.Z-beta.N with N starting at 1")
    os.chdir(ROOT)
    commit = read("git", "rev-parse", "HEAD")
    tag = "v" + args.version
    identity = "-"
    if args.draft:
        identity = os.getenv("NEONINK_SIGN_IDENTITY", "")
        profile = os.getenv("NEONINK_NOTARY_PROFILE")
        if not identity.startswith("Developer ID Application: ") or not profile:
            parser.error("set NEONINK_SIGN_IDENTITY and NEONINK_NOTARY_PROFILE for drafts")
        check_source(commit, tag)
    suffix = "" if args.draft else "-local"
    output = ROOT / ".build/releases" / (tag + suffix)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp) / "image"
        dmg = Path(tmp) / f"NeonInk-{args.version}-{platform.machine()}{suffix}.dmg"
        build_app(stage, args.version, commit, identity)
        run("hdiutil", "create", "-quiet", "-volname", "Neon Ink", "-fs", "HFS+",
            "-format", "UDZO", "-srcfolder", stage, dmg)
        if args.draft:
            run("codesign", "--sign", identity, "--timestamp", "--identifier", BUNDLE_ID + ".dmg", dmg)
            run("codesign", "--verify", "--strict", dmg)
            run("xcrun", "notarytool", "submit", dmg, "--keychain-profile", profile, "--wait")
            run("xcrun", "stapler", "staple", dmg)
            run("xcrun", "stapler", "validate", dmg)
        run("hdiutil", "verify", "-quiet", dmg)
        checksum = dmg.with_suffix(".dmg.sha256")
        checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
        dmg = dmg.replace(output / dmg.name)
        checksum = checksum.replace(output / checksum.name)
    print(dmg, flush=True)
    if args.draft:
        check_source(commit, tag)
        run("gh", "release", "create", tag, dmg, checksum, "--repo", REPO,
            "--draft", "--prerelease", "--target", commit, "--title", f"Neon Ink {args.version}",
            "--notes", f"macOS 26 or later · {platform.machine()} · {commit}")


if __name__ == "__main__":
    main()
