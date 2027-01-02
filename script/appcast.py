"""Stable and beta offers per architecture, signed before deploying to Astro."""
from email.utils import formatdate
import hashlib
import json
from pathlib import Path
import posixpath
import re
import subprocess
import xml.etree.ElementTree as ET

REPO = "pandemicsyn/neonink"
SITE_URL = "https://neonink.app"
BUNDLE_ID = "app.neonink.NeonInk"
MINIMUM_MACOS = "27.0"
PUBLIC_KEY = "pco/mnZxkySu14PdSCnXMXCUnRIsZojG+vF8R4cBl9U="
TOOLS = Path(".build/artifacts/sparkle/Sparkle/bin")
RELEASE_NOTES = Path("docs/releases.md")
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
SU = "{" + NS + "}"

# Keep in sync with site/src/docs-meta.mjs and WhatsNewReleaseNotes.swift.
DOC_ROUTES = {
    "README.md": "/docs/",
    "docs/install.md": "/install/",
    "Sources/NeonInkDesktop/MarkdownGuide.md": "/markdown/",
    "docs/accessibility.md": "/accessibility/",
    "docs/releases.md": "/releases/",
    "ROADMAP.md": "/roadmap/",
    "docs/themes.md": "/themes/",
    "docs/mcp.md": "/mcp/",
    "docs/architecture.md": "/architecture/",
    "docs/research.md": "/research/",
    "docs/reader-study.html": "/research/reader-study",
}

_VERSION_RE = re.compile(
    r"^v?(\d+)\.(\d+)(?:\.(\d+))?(?:[-\s]+(alpha|beta|rc)[\s.-]*(\d+))?"
    r"(?![\w.])",
    re.IGNORECASE,
)
_FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
_HEADING_RE = re.compile(r"^##\s+(.+?)\s*$")


def filename(arch):
    return f"appcast-{arch}.xml"


def release_channel(version):
    match = re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-(beta)\.[1-9][0-9]*)?", version)
    if not match:
        raise ValueError("expected X.Y.Z or X.Y.Z-beta.N with N starting at 1")
    return match[1]  # Sparkle's default channel has no channel element.


def parse_version_key(text):
    """Normalize semver and prose headings (e.g. '1.0.0-beta.1' and '1.0 beta 1')."""
    text = text.strip()
    match = _VERSION_RE.match(text)
    if not match:
        return None
    major, minor, patch, stage, number = match.groups()
    if stage is None:
        # An incomplete prerelease must not fall back to stable. A spaced
        # dash can also introduce prose, as in "1.0 - rc feedback".
        tail = text[match.end():]
        if re.match(r"[-\s]+(?:alpha|beta|rc)(?:\b|\d)", tail, re.I) and not re.match(
            r"\s+-\s+(?:alpha|beta|rc)[\s-]+[a-z]", tail, re.I
        ):
            return None
    return (
        int(major),
        int(minor),
        int(patch or 0),
        stage.lower() if stage else None,
        int(number) if number else None,
    )


def _next_fence(line, fence):
    marker = _FENCE_RE.match(line)
    if marker:
        run, rest = marker.groups()
        if fence is None:
            if run.startswith("~") or "`" not in rest:
                fence = run
        elif run.startswith(fence) and not rest.strip():
            fence = None
    return fence


def rewrite_doc_links(markdown, source_path="docs/releases.md"):
    """Turn repo-relative Markdown links into live neonink.app or GitHub URLs."""
    source_dir = posixpath.dirname(source_path)

    def replace(match):
        if match["code"] or match["escape"]:
            return match.group()
        label, target = match["label"], match["target"]
        if re.match(r"^(?:[a-z][a-z0-9+.-]*:|#|/)", target, re.IGNORECASE):
            return match.group(0)
        path, _, fragment = target.partition("#")
        repo_path = posixpath.normpath(posixpath.join(source_dir, path))
        suffix = f"#{fragment}" if fragment else ""
        if repo_path in DOC_ROUTES:
            return f"[{label}]({SITE_URL}{DOC_ROUTES[repo_path]}{suffix})"
        guide = re.fullmatch(r"docs/((?:guides|agents|compare|developers)/[a-z0-9-]+)\.md", repo_path)
        if guide:
            return f"[{label}]({SITE_URL}/{guide[1]}/{suffix})"
        return f"[{label}](https://github.com/{REPO}/blob/main/{repo_path}{suffix})"

    # Consume code spans with equal-length backtick runs before matching links.
    inline = re.compile(
        r"(?P<escape>\\[\\`\[])|(?P<code>(?<!`)(?P<ticks>`+)(?!`).*?(?<!`)(?P=ticks)(?!`))"
        r"|\[(?P<label>[^\]]+)\]\((?P<target>[^)\s]+)\)", re.DOTALL
    )
    result = []
    prose = []
    fence = None
    # Content columns of enclosing list items, rooted at the document margin.
    columns = [0]
    for line in markdown.splitlines(keepends=True):
        previous = fence
        fence = _next_fence(line, fence)
        literal = previous is not None or not line.strip()
        heading = False
        if not literal:
            expanded = line.expandtabs(4)
            indent = len(expanded) - len(expanded.lstrip(" "))
            # An opening fence can end a list. Its contents cannot.
            while indent < columns[-1]:
                columns.pop()
            # Indented code cannot interrupt an open paragraph.
            literal = fence is not None or (not prose and indent >= columns[-1] + 4)
            if not literal and (marker := re.match(r" *(?:[-+*]|\d+[.)]) +", expanded)):
                columns.append(marker.end())
            heading = not literal and re.match(r" {0,3}#{1,6}(?: |$)", expanded[columns[-1]:])
        if literal or heading:
            if prose:
                result.append(inline.sub(replace, "".join(prose)))
                prose.clear()
            result.append(line if literal else inline.sub(replace, line))
        else:
            prose.append(line)
    result.append(inline.sub(replace, "".join(prose)))
    return "".join(result)


def extract_release_notes(version, notes_path=RELEASE_NOTES):
    """Extract the matching version's Markdown section from docs/releases.md."""
    target_key = parse_version_key(version)
    if target_key is None:
        raise SystemExit(f"Unsupported release version format: {version}")
    path = Path(notes_path)
    if not path.is_file():
        raise SystemExit(f"Missing release notes file: {path}")
    lines = path.read_text(encoding="utf-8").splitlines()
    matched_body = None
    collecting = False
    fence = None
    for line in lines:
        fence = _next_fence(line, fence)
        heading = None if fence else _HEADING_RE.match(line)
        if heading:
            if collecting:
                break
            if parse_version_key(heading.group(1)) == target_key:
                collecting = True
                matched_body = []
            continue
        if collecting and (matched_body or line.strip()):
            matched_body.append(line)
    if matched_body is None:
        raise SystemExit(f"Missing release notes section for {version} in {path}.")
    body = "\n".join(matched_body).rstrip()
    if not body:
        raise SystemExit(f"Release notes section for {version} in {path} is empty.")
    return rewrite_doc_links(body)


def settings(arch):
    return dict(SUFeedURL=f"https://neonink.app/updates/{filename(arch)}",
                SUPublicEDKey=PUBLIC_KEY, SURequireSignedFeed=True,
                SURequireFeedBundleIdentifier=True, SUVerifyUpdateBeforeExtraction=True,
                SUEnableAutomaticChecks=True, SUScheduledCheckInterval=3600,
                SUAllowsAutomaticUpdates=False, SUEnableSystemProfiling=False,
                SUAllowsPackageUpdates=False)


def check_key():
    key = subprocess.check_output([TOOLS / "generate_keys", "--account", BUNDLE_ID, "-p"], text=True)
    if key.strip() != PUBLIC_KEY:
        raise SystemExit("Neon Ink Sparkle signing key mismatch.")


def sign(*args):
    return subprocess.check_output([TOOLS / "sign_update", "--account", BUNDLE_ID, *args], text=True).strip()


def build_number(version):
    """Encode release order within CFBundleVersion's three numeric components."""
    release_channel(version)
    major, minor, patch, _, beta = parse_version_key(version)
    # Reserve the range above legacy commit counts (beta 9 was build 711).
    if major > 89 or minor > 99 or patch > 99 or (beta or 0) > 98:
        raise ValueError("Build numbers support versions through 89.99.99 and betas 1–98.")
    return f"{1000 + major * 100 + minor}.{patch}.{beta or 99}"


def build_key(build):
    return tuple(map(int, build.split(".")))


def retained_items(version, build, arch):
    """Recheck the signed site state both before drafting and before staging."""
    if build != build_number(version):
        raise SystemExit("Unexpected build number for this version.")
    previous = Path("site/public/updates") / filename(arch)
    if not previous.exists():
        return []
    sign("--verify", previous)
    channel = ET.parse(previous).find("channel")
    if channel.findtext(SU + "bundleIdentifier") != BUNDLE_ID or not channel.findall("item"):
        raise SystemExit("Unexpected site feed.")
    retained = []
    target = release_channel(version)
    proposed = build_key(build)
    for item in channel.findall("item"):
        current = item.findtext(SU + "shortVersionString")
        source = release_channel(current)
        if item.findtext(SU + "channel") != source:
            raise SystemExit("Unexpected site feed channel.")
        # Legacy betas have integer builds. Check both version and actual build
        # order so a maintenance release can never downgrade beta installs.
        existing = build_key(item.findtext(SU + "version"))
        if target is None and source == "beta" and proposed < build_key(build_number(current)):
            if proposed >= existing:
                raise SystemExit(f"Build order conflicts with the newer beta {current}.")
            retained.append(item)
            continue
        if proposed <= existing or proposed <= build_key(build_number(current)):
            raise SystemExit(f"Choose a newer version than {current}.")
        if source is None and target == "beta":
            retained.append(item)
    return retained


def create(dmg, version, build, arch, notes_path=RELEASE_NOTES):
    highlights = extract_release_notes(version, notes_path=notes_path)
    feed = dmg.parent / filename(arch)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Neon Ink"
    ET.SubElement(channel, SU + "bundleIdentifier").text = BUNDLE_ID
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Neon Ink {version}"
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, "description", {SU + "format": "markdown"}).text = highlights
    ET.SubElement(item, SU + "version").text = str(build)
    ET.SubElement(item, SU + "shortVersionString").text = version
    if release_channel(version):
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
    channel.extend(retained_items(version, build, arch))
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
    if not (item.findtext("description") or "").strip():
        raise SystemExit("The feed must include embedded release notes highlights.")
    enclosure = item.find("enclosure")
    name = f"NeonInk-{version}-{arch}.dmg"
    base = f"https://github.com/{REPO}/releases/download/v{version}/"
    url = base + name
    if (channel.findtext(SU + "bundleIdentifier") != BUNDLE_ID or
            item.findtext(SU + "channel") != release_channel(version) or
            item.findtext(SU + "shortVersionString") != version or enclosure.get("url") != url):
        raise SystemExit("Unexpected feed target.")
    dmg = output / name
    sign("--verify", dmg, enclosure.attrib[SU + "edSignature"])
    release = json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/tags/v{version}"]))
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    if release["draft"] or release["prerelease"] != bool(release_channel(version)):
        raise SystemExit("Publish the matching GitHub release with the correct prerelease flag before staging its feed.")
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
    retained = retained_items(version, build, arch)
    actual = ET.parse(feed).findall("channel/item")[1:]
    # An offer moving from first to last has different trailing indentation.
    for item in actual + retained:
        item.tail = None
    if [ET.tostring(item) for item in actual] != [ET.tostring(item) for item in retained]:
        raise SystemExit("The signed feed does not preserve the current offer on the other channel.")
    if arch == "arm64" and (release_channel(version) is None or not retained):
        # The public Mac download is for Apple silicon. Keep unrelated redirect rules intact.
        redirects = public / "_redirects"
        rules = redirects.read_text().splitlines() if redirects.exists() else []
        rules = [line for line in rules if not line.split() or line.split()[0] not in links]
        rules.extend(f"{route} {url} 302" for route, url in links.items())
        redirects.write_text("\n".join(rules) + "\n")
        print(f"Review and deploy {redirects} with the site.")
    dest.write_bytes(feed.read_bytes())
    print(f"Review and deploy {dest} with the site.")
