"""A single latest beta per architecture, signed before deploying to Astro."""
from email.utils import formatdate
import hashlib
import json
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET

REPO = "pandemicsyn/neonink"
BUNDLE_ID = "app.neonink.NeonInk"
MINIMUM_MACOS = "27.0"
PUBLIC_KEY = "pco/mnZxkySu14PdSCnXMXCUnRIsZojG+vF8R4cBl9U="
TOOLS = Path(".build/artifacts/sparkle/Sparkle/bin")
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
SU = "{" + NS + "}"


def filename(arch):
    return f"appcast-{arch}.xml"


def settings(arch):
    return dict(SUFeedURL=f"https://neonink.app/updates/{filename(arch)}",
                SUPublicEDKey=PUBLIC_KEY, SURequireSignedFeed=True,
                SURequireFeedBundleIdentifier=True, SUVerifyUpdateBeforeExtraction=True,
                SUEnableAutomaticChecks=True, SUScheduledCheckInterval=21600,
                SUAllowsAutomaticUpdates=False, SUEnableSystemProfiling=False,
                SUAllowsPackageUpdates=False)


def check_key():
    key = subprocess.check_output([TOOLS / "generate_keys", "--account", BUNDLE_ID, "-p"], text=True)
    if key.strip() != PUBLIC_KEY:
        raise SystemExit("Neon Ink Sparkle signing key mismatch.")


def sign(*args):
    return subprocess.check_output([TOOLS / "sign_update", "--account", BUNDLE_ID, *args], text=True).strip()


def create(dmg, version, build, arch):
    feed = dmg.parent / filename(arch)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Neon Ink"
    ET.SubElement(channel, SU + "bundleIdentifier").text = BUNDLE_ID
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Neon Ink {version}"
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, SU + "version").text = str(build)
    ET.SubElement(item, SU + "shortVersionString").text = version
    ET.SubElement(item, SU + "channel").text = "beta"
    ET.SubElement(item, SU + "minimumSystemVersion").text = MINIMUM_MACOS
    ET.SubElement(item, SU + "fullReleaseNotesLink").text = f"https://github.com/{REPO}/releases/tag/v{version}"
    signature = sign("-p", dmg)
    sign("--verify", dmg, signature)
    ET.SubElement(item, "enclosure", {
        "url": f"https://github.com/{REPO}/releases/download/v{version}/{dmg.name}",
        "type": "application/octet-stream", "length": str(dmg.stat().st_size),
        SU + "edSignature": signature,
    })
    ET.indent(rss)
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    sign(feed)
    sign("--verify", feed)
    return feed


def stage(output, version, arch):
    """Only expose a signed feed after the exact DMG is publicly downloadable."""
    feed = output / filename(arch)
    sign("--verify", feed)
    channel = ET.parse(feed).find("channel")
    item = channel.find("item")
    if item.findtext(SU + "minimumSystemVersion") != MINIMUM_MACOS:
        raise SystemExit("The feed minimum macOS version does not match this release.")
    enclosure = item.find("enclosure")
    name = f"NeonInk-{version}-{arch}.dmg"
    url = f"https://github.com/{REPO}/releases/download/v{version}/{name}"
    if (channel.findtext(SU + "bundleIdentifier") != BUNDLE_ID or
            item.findtext(SU + "shortVersionString") != version or enclosure.get("url") != url):
        raise SystemExit("Unexpected feed target.")
    dmg = output / name
    sign("--verify", dmg, enclosure.attrib[SU + "edSignature"])
    release = json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/tags/v{version}"]))
    digest = "sha256:" + hashlib.sha256(dmg.read_bytes()).hexdigest()
    if release["draft"] or not release["prerelease"] or not any(
            a["browser_download_url"] == url and a.get("digest") == digest and
            a["size"] == int(enclosure.attrib["length"]) for a in release["assets"]):
        raise SystemExit("Publish the matching GitHub prerelease before staging its feed.")
    public = Path("site/public")
    if not public.is_dir():
        raise SystemExit("Run from a checkout containing the Astro site.")
    dest = public / "updates" / feed.name
    dest.parent.mkdir(exist_ok=True)
    if dest.exists():
        sign("--verify", dest)
        previous = ET.parse(dest).findtext("channel/item/" + SU + "version")
        if int(previous) >= int(item.findtext(SU + "version")):
            raise SystemExit("The site already has this build or a newer one.")
    dest.write_bytes(feed.read_bytes())
    print(f"Review and deploy {dest} with the site.")
