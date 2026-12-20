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
    ET.SubElement(item, SU + "fullReleaseNotesLink").text = "https://neonink.app/releases/"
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


def verify_release(output, version, arch):
    """Only offer downloads when GitHub has every byte of the signed release."""
    feed = output / filename(arch)
    sign("--verify", feed)
    channel = ET.parse(feed).find("channel")
    item = channel.find("item")
    if item.findtext(SU + "minimumSystemVersion") != MINIMUM_MACOS:
        raise SystemExit("The feed minimum macOS version does not match this release.")
    enclosure = item.find("enclosure")
    name = f"NeonInk-{version}-{arch}.dmg"
    base = f"https://github.com/{REPO}/releases/download/v{version}/"
    url = base + name
    if (channel.findtext(SU + "bundleIdentifier") != BUNDLE_ID or
            item.findtext(SU + "shortVersionString") != version or enclosure.get("url") != url):
        raise SystemExit("Unexpected feed target.")
    dmg = output / name
    sign("--verify", dmg, enclosure.attrib[SU + "edSignature"])
    release = json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/tags/v{version}"]))
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    if release["draft"] or not release["prerelease"]:
        raise SystemExit("Publish the matching GitHub prerelease before staging its feed.")
    checksum = output / (name + ".sha256")
    if (dmg.stat().st_size != int(enclosure.attrib["length"]) or
            checksum.read_text() != f"{digest}  {name}\n"):
        raise SystemExit("Installer length or checksum mismatch.")
    assets = {asset["browser_download_url"]: asset for asset in release["assets"]}
    samples = output / "NeonInk-Review.zip"
    for path in (dmg, checksum, feed, samples):
        asset = assets.get(base + path.name)
        expected = digest if path == dmg else hashlib.sha256(path.read_bytes()).hexdigest()
        if not asset or asset.get("digest") != "sha256:" + expected or asset["size"] != path.stat().st_size:
            raise SystemExit(f"Missing or mismatched GitHub release asset: {path.name}")
    return feed, item.findtext(SU + "version"), {
        "/download": url, "/download/checksum": base + checksum.name, "/download/samples": base + samples.name,
    }


def stage(output, version, arch):
    feed, build, links = verify_release(output, version, arch)
    public = Path("site/public")
    if not public.is_dir():
        raise SystemExit("Run from a checkout containing the Astro site.")
    dest = public / "updates" / feed.name
    dest.parent.mkdir(exist_ok=True)
    if dest.exists():
        sign("--verify", dest)
        previous = ET.parse(dest).findtext("channel/item/" + SU + "version")
        if int(previous) >= int(build):
            raise SystemExit("The site already has this build or a newer one.")
    if arch == "arm64":
        # The public Mac download is for Apple silicon. Keep unrelated redirect rules intact.
        redirects = public / "_redirects"
        rules = redirects.read_text().splitlines() if redirects.exists() else []
        rules = [line for line in rules if not line.split() or line.split()[0] not in links]
        rules.extend(f"{route} {url} 302" for route, url in links.items())
        redirects.write_text("\n".join(rules) + "\n")
        print(f"Review and deploy {redirects} with the site.")
    dest.write_bytes(feed.read_bytes())
    print(f"Review and deploy {dest} with the site.")
