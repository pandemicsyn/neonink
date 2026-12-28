#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow>=11,<14", "pydantic>=2.10,<3"]
# ///
"""Assemble an audit locally. Nothing here launches the app, uploads files or modifies evidence."""

import argparse
import base64
import hashlib
import html
import json
import math
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from xml.etree import ElementTree as ET

sys.dont_write_bytecode = True
from model import Audit, public_link
from PIL import Image
from pydantic import ValidationError

ASSETS = Path(__file__).resolve().parents[1] / "assets"
RASTER = {"JPEG": (".jpg", ".jpeg"), "PNG": (".png",)}
SVG = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG)


def read_asset(name):
    return (ASSETS / name).read_text(encoding="utf-8")


def data_url(kind, content):
    return f"data:image/{kind};base64," + base64.b64encode(content).decode("ascii")


def read_image(path):
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError(
            f"copy the original image into the audit folder instead of linking {path}"
        )
    with Image.open(path) as image:
        if path.suffix not in RASTER.get(image.format, ()):
            raise ValueError(f"{path}: expected a matching JPEG or PNG extension")
        if image.getexif().get(274, 1) != 1 or getattr(image, "is_animated", False):
            raise ValueError(
                f"{path}: capture a single frame in its displayed orientation"
            )
        if image.getexif().get(34853):
            raise ValueError(
                f"{path}: contains GPS metadata, recapture on a clean synthetic profile"
            )
        image.load()
        return image.size, image.format.lower()


def image_path(directory, key):
    files = [
        directory / (key + ext) for extensions in RASTER.values() for ext in extensions
    ]
    matches = [path for path in files if path.is_file()]
    if len(matches) != 1:
        raise ValueError(
            f"expected one {directory.name}/{key}.jpg, .jpeg or .png, found {len(matches)}"
        )
    return matches[0]


def inventory(root):
    """Show authors a convenient basis for annotating without resizing any files."""
    files = sorted(
        p for p in (root / "captures").iterdir() if not p.name.startswith(".")
    )
    if not files:
        raise ValueError("no originals in captures/")
    for path in files:
        if not re.fullmatch(r"[a-z][a-z0-9-]{0,62}", path.stem):
            raise ValueError(
                f"rename {path.name} to a lowercase slug such as quick-open.jpg"
            )
        if image_path(path.parent, path.stem) != path:
            raise ValueError(f"unexpected capture {path.name}")
        (w, h), _ = read_image(path)
        print(
            f"{path.name:<36} {w} × {h}   at 670 wide: {670 * h / w:.2f} high   "
            f"SHA256 {hashlib.sha256(path.read_bytes()).hexdigest()}"
        )


def check_positions(screen, size):
    w, h = size
    width = screen.basis or w
    height = width * h / w
    for i, finding in enumerate(screen.findings, 1):
        for name, box in (
            ("box", finding.box),
            ("witness", finding.witness),
            ("pin", finding.pin),
        ):
            if box is None:
                continue
            x, y, a, b = (*box, 0, 0)[:4]
            if x + a > width + 1e-6 or y + b > height + 1e-6:
                raise ValueError(
                    f"{screen.key}#{i} {name} exceeds {width:g} × {height:g} on {screen.shot}"
                )
    return width


# The template inlines the studies so its detail view retains vector text. Only
# allow a drawing vocabulary and named, local image references. Never execute a
# supplied file or accept arbitrary HTML, CSS, script, or external image URLs.
TAGS = {
    "svg",
    "g",
    "rect",
    "path",
    "circle",
    "ellipse",
    "text",
    "tspan",
    "line",
    "polyline",
    "polygon",
    "image",
    "title",
    "desc",
}
ATTRS = {
    "viewBox",
    "width",
    "height",
    "x",
    "y",
    "x1",
    "y1",
    "x2",
    "y2",
    "cx",
    "cy",
    "r",
    "rx",
    "ry",
    "dx",
    "dy",
    "d",
    "points",
    "transform",
    "fill",
    "stroke",
    "opacity",
    "stroke-width",
    "stroke-linecap",
    "stroke-linejoin",
    "stroke-dasharray",
    "fill-opacity",
    "stroke-opacity",
    "fill-rule",
    "font-family",
    "font-size",
    "font-style",
    "font-weight",
    "letter-spacing",
    "text-anchor",
    "text-decoration",
    "dominant-baseline",
    "text-rendering",
    "preserveAspectRatio",
    "overflow",
    "class",
    "role",
    "aria-label",
    "aria-hidden",
}


def study(root, key, label, images):
    path = root / "proposals" / (key + ".svg")
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError(f"copy the proposal into {path}")
    raw = path.read_text(encoding="utf-8")
    if re.search(r"<!DOCTYPE|<!ENTITY", raw, re.IGNORECASE):
        raise ValueError(f"{path}: remove XML declarations for documents and entities")
    try:
        node = ET.fromstring(raw)
    except ET.ParseError as error:
        raise ValueError(f"{path}: {error}") from error
    if node.tag != f"{{{SVG}}}svg":
        raise ValueError(f'{path}: use an svg root with xmlns="{SVG}"')
    coords = [float(n) for n in node.get("viewBox", "").replace(",", " ").split()]
    if len(coords) != 4 or not all(map(math.isfinite, coords)) or min(coords[2:]) <= 0:
        raise ValueError(f"{path}: supply a viewBox with positive width and height")
    for element in node.iter():
        tag = element.tag.removeprefix(f"{{{SVG}}}")
        if tag not in TAGS or element.tag != f"{{{SVG}}}{tag}":
            raise ValueError(f"{path}: unsupported drawing element {tag}")
        for name, value in list(element.attrib.items()):
            if tag == "image" and name == "href":
                continue
            if name not in ATTRS or "@@" in value:
                raise ValueError(
                    f"{path}: unsupported attribute or placeholder in {name}"
                )
            if name in ("fill", "stroke") and not re.fullmatch(
                r"#(?:[0-9a-fA-F]{3,4}|(?:[0-9a-fA-F]{2}){3,4})|[A-Za-z]+", value
            ):
                raise ValueError(f"{path}: use a solid named or hex color for {name}")
            if name == "class":
                del element.attrib[name]
        if "@@" in (element.text or "") + (element.tail or ""):
            raise ValueError(f"{path}: only image href can contain @@name@@")
        if tag == "image":
            match = re.fullmatch(r"@@([a-z][a-z0-9-]{0,62})@@", element.get("href", ""))
            if not match:
                raise ValueError(f"{path}: image href must be a local @@name@@")
            asset = match[1]
            if asset != "logo" and asset not in images:
                file = image_path(root / "art", asset)
                read_image(file)
                images[asset] = file
    node.set("class", "study")
    node.set("role", "img")
    node.set("aria-label", "Proposed design for " + label)
    return ET.tostring(node, encoding="unicode")


def prepare(root):
    audit = Audit.model_validate_json((root / "audit.json").read_text(encoding="utf-8"))
    data = audit.model_dump(mode="json")
    images, sizes, designs = {}, {}, {}
    filenames = {}
    for screen in audit.screens:
        for key in (screen.shot, *(item.shot for item in screen.more)):
            if key == "logo":
                raise ValueError("'logo' is reserved for the app icon")
            if key not in images:
                file = image_path(root / "captures", key)
                sizes[key], _ = read_image(file)
                filenames[key] = file.name
                images[key] = file
    index = 0
    for screen, row in zip(audit.screens, data["screens"]):
        row["basis"] = check_positions(screen, sizes[screen.shot])
        if screen.idea:
            designs[screen.key] = study(root, screen.key, screen.short, images)
        for n, finding in enumerate(row["findings"], 1):
            index += 1
            finding.update(index=n, id=index)
    if audit.plan:
        for concept in audit.plan.concepts:
            designs[concept.key] = study(root, concept.key, concept.title, images)
    data.update(
        sizes=sizes,
        files=filenames,
        mock=designs,
        icons=json.loads(read_asset("icons.json")),
    )
    counts = [
        (len(sizes), "original capture"),
        (len(audit.screens), "screen"),
        (index, "finding"),
        (len(designs), "proposal"),
    ]
    print(" · ".join(f"{n} {label}{'' if n == 1 else 's'}" for n, label in counts))
    return data, images


def page(data, media, canonical=None, *, embedded=False):
    escape = html.escape
    title = escape(data["title"])
    description = escape(data["summary"])
    social = ""
    if canonical:
        cover = urljoin(canonical, media[data["screens"][0]["shot"]])
        social = f"""<link rel="canonical" href="{escape(canonical)}">
<meta property="og:url" content="{escape(canonical)}">
<meta property="og:type" content="website">
<meta property="og:title" content="{title}">
<meta property="og:description" content="{description}">
<meta property="og:image" content="{escape(cover)}">
<meta name="twitter:card" content="summary_large_image">"""
    # A JSON script is still inside the HTML tokenizer. A quote from a Markdown
    # file can legitimately contain the literal sequence that ends a script.
    payload = json.dumps(
        {**data, "media": media},
        ensure_ascii=False,
        separators=(",", ":"),
        allow_nan=False,
    )
    payload = (
        payload.replace("<", r"\u003c")
        .replace("\u2028", r"\u2028")
        .replace("\u2029", r"\u2029")
    )
    css = read_asset("report.css")
    if embedded:
        # T3 fits its frame to content. Viewport-relative heights loop there.
        css = css.replace("88vh", "820px").replace("95vh", "780px")
    return f"""<!doctype html>
<html lang="en" class="{"embed" if embedded else "local"}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>{title}</title>
<meta name="color-scheme" content="light dark">
<meta name="referrer" content="no-referrer">
<meta name="robots" content="noindex">
<meta name="description" content="{description}">
{social}
<link rel="icon" href="{media["logo"]}">
<style>{css}</style>
</head>
<body data-pagefind-ignore>
<noscript><h1>{title}</h1><p>Enable JavaScript to browse the evidence and design proposals.</p></noscript>
<a class="skip" href="#main">Skip to content</a>
<header id="masthead"></header>
<main id="main" tabindex="-1"></main>
<div id="live" class="sr" role="status" aria-live="polite"></div>
<dialog id="overlay" aria-labelledby="dialog-title"></dialog>
<div id="print"></div>
<script id="payload" type="application/json">{payload}</script>
<script>{read_asset("report.js")}</script>
<!-- {read_asset("lucide-license.txt").replace("--", "—")} -->
</body>
</html>
"""


def selection(data, media, keys):
    screens = {s["key"]: s for s in data["screens"]}
    if len(keys) != len(set(keys)) or set(keys) - screens.keys():
        raise ValueError("--inline expects distinct screen keys separated by commas")
    selected = [screens[key] for key in keys]
    shots = {s["shot"] for s in selected}
    shots.update(item["shot"] for s in selected for item in s["more"])
    studies = {key: data["mock"][key] for key in keys if key in data["mock"]}
    assets = set(re.findall(r' href="@@([a-z0-9-]+)@@"', "".join(studies.values())))
    subset = dict(
        data,
        screens=selected,
        mock=studies,
        plan=None,
        priorities=[],
        keep=[],
        tests=[],
        principles=[],
    )
    for name in ("sizes", "files"):
        subset[name] = {k: v for k, v in data[name].items() if k in shots}
    images = {
        k: v for k, v in media.items() if k in shots or k in assets or k == "logo"
    }
    return page(subset, images, embedded=True)


def build(out, data, images, site_url, keys):
    if site_url:
        url = urlsplit(public_link(site_url))
        if not url.path.endswith("/") or url.query or url.fragment:
            raise ValueError("--site-url needs a clean https:// URL ending with /")
    if out.exists() or out.is_symlink():
        raise ValueError(f"{out} already exists. Choose a new output directory.")
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        folder = Path(tmp)
        inline = {"logo": data_url("svg+xml", (ASSETS / "logo.svg").read_bytes())}
        web = inline.copy()
        if site_url:
            (folder / "web").mkdir()
        for key, path in images.items():
            content = path.read_bytes()
            inline[key] = data_url("png" if path.suffix == ".png" else "jpeg", content)
            if site_url:
                (folder / "web" / path.name).write_bytes(content)
                web[key] = "./" + path.name
        (folder / "report.html").write_text(page(data, inline), encoding="utf-8")
        if keys:
            (folder / "inline.html").write_text(
                selection(data, inline, keys.split(",")), encoding="utf-8"
            )
        if site_url:
            (folder / "web" / "index.html").write_text(
                page(data, web, site_url), encoding="utf-8"
            )
        folder.rename(out)
    print(out / "report.html")
    if keys:
        print(out / "inline.html")
    if site_url:
        print(f"{out / 'web' / 'index.html'} (local staging only)")


def receiver(root):
    """Prepare an optional paste target beside captures/. Does not launch it."""
    if not (root / "captures").is_dir() or (root / "captures").is_symlink():
        raise ValueError(
            "initialize a workspace with its own captures/ directory first"
        )
    app = root / "Neon Ink Audit Receiver.app"
    if not app.exists():
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            contents = Path(tmp) / "Contents"
            (contents / "MacOS").mkdir(parents=True)
            metadata = {
                "CFBundleExecutable": "Receiver",
                "CFBundleIdentifier": "local.neonink.audit."
                + hashlib.sha256(str(root).encode()).hexdigest()[:12],
                "CFBundleName": app.stem,
                "CFBundlePackageType": "APPL",
                "NSHighResolutionCapable": True,
            }
            (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
            subprocess.run(
                [
                    "xcrun",
                    "swiftc",
                    "-swift-version",
                    "6",
                    "-warnings-as-errors",
                    Path(__file__).with_name("receiver.swift"),
                    "-o",
                    contents / "MacOS" / "Receiver",
                ],
                check=True,
            )
            Path(tmp).rename(app)
    print(app)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="task", required=True)
    for name, help_text in [
        ("init", "create an empty audit workspace"),
        ("receiver", "compile a local macOS paste target for Computer Use screenshots"),
        ("inventory", "inspect original image dimensions and hashes"),
        ("check", "validate content, captures, boxes, mockups and links"),
        ("build", "write the offline report and optional website directory"),
    ]:
        command = sub.add_parser(name, help=help_text)
        command.add_argument("workspace", type=Path)
        if name == "build":
            command.add_argument(
                "--out", required=True, type=Path, help="a new directory"
            )
            command.add_argument(
                "--site-url", help="also stage a web copy with this canonical URL"
            )
            command.add_argument(
                "--inline", help="also write an inline selection, e.g. reader,inbox"
            )
    args = parser.parse_args()
    root = args.workspace.absolute()
    if args.task == "init":
        root.mkdir(parents=True, exist_ok=False)
        for directory in ("captures", "proposals", "art"):
            (root / directory).mkdir()
        (root / "audit.json").write_text(read_asset("starter.json"), encoding="utf-8")
        print(root / "audit.json")
    elif args.task == "receiver":
        receiver(root)
    elif args.task == "inventory":
        inventory(root)
    else:
        data, images = prepare(root)
        if args.task == "build":
            build(args.out.absolute(), data, images, args.site_url, args.inline)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except ValidationError as exc:
        for error in exc.errors(include_url=False, include_input=False):
            print(
                "audit.json",
                ".".join(map(str, error["loc"])),
                error["msg"],
                file=sys.stderr,
            )
        sys.exit(1)
    except (
        OSError,
        ValueError,
        Image.DecompressionBombError,
        subprocess.CalledProcessError,
    ) as exc:
        sys.exit(f"Audit error: {exc}")
