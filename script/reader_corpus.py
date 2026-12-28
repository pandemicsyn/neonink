"""Build or verify the offline Neon Ink reader corpus."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import struct
import zlib

REPO = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO / ".build" / "reader-corpus"
MIB = 1 << 20
LIMITS = (MIB, MIB + 1, 2 * MIB, 2 * MIB + 1)


def marker(rgb):
    """A 96 × 48 RGB PNG with a white vertical stripe."""
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    header = struct.pack(">IIBBBBB", 96, 48, 8, 2, 0, 0, 0)
    row = b"\0" + rgb * 16 + b"\xff" * 24 + rgb * 72
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(row * 48, 0)) + chunk(b"IEND", b""))


def report(site, scripted):
    body = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>{site} survey</title></head>
<body><h1>{site} survey</h1><p>Six markers recovered.</p>
"""
    if scripted:
        body += """<p id="status">Script inactive</p>
<script>document.getElementById("status").textContent = "Script ran";</script>
"""
    return (body + "</body></html>\n").encode()


def reference(size):
    end = f"\n\n## End of survey {size}\n".encode()
    data = bytearray(b"# Survey archive\n\n")
    for number in range(1, size):
        entry = f"""### Station {number}

At dawn the crew measured {number % 17 + 3} °C by the north gate. A line of
foam traced the bend where the two channels meet. We marked the waterline
on the nearest post and returned at dusk to compare the two readings.

""".encode()
        if len(data) + len(entry) + len(end) > size:
            break
        data.extend(entry)
    # Pad with ASCII only so the last multibyte character stays intact.
    data.extend(b"." * (size - len(data) - len(end)))
    return bytes(data) + end


def fixtures():
    for site, color, rgb in (("Harbor", "blue", b"\x16\x61\xb0"),
                             ("Ridge", "orange", b"\xef\x72\x13")):
        library = Path(site)
        yield library / "Index.md", f"""# {site} log

Follow the [field guide](survey/Guide.md) to the first station.
""".encode()
        yield library / "assets/flag.png", marker(rgb)
        yield library / "survey/Guide.md", f"""# {site} field guide

[Back to the log](../Index.md)

![A {color} flag with a white stripe](../assets/flag.png)

## Morning rounds

- Check the gauge.
- Record the temperature.

| Shift | Samples |
| --- | ---: |
| Dawn | 4 |
| Dusk | 2 |

```python
samples = [4, 2]
print(sum(samples))
```

```mermaid
flowchart LR
    A[{site}] --> B[Gauge] --> C[Log]
```

""".encode() + "".join(
            f"## Round {i}\n\nAt {site} marker {i}, we checked the {color} flag "
            "against the map. The wind had shifted since the previous visit, "
            "so we tied the loose corner down before moving on.\n\n"
            for i in range(1, 51)
        ).encode()
        yield library / "Static.html", report(site, False)
        yield library / "Scripted.html", report(site, True)
    for size in LIMITS:
        yield Path(f"Harbor/archive/{size}.md"), reference(size)


def generate(root):
    # Refuse an existing path, including an empty directory or a dangling symlink.
    root = Path(root)
    if (root.name == DEFAULT_OUTPUT.name and root.parent.name == DEFAULT_OUTPUT.parent.name
            and ".." not in root.parts and root.parent.parent.resolve() == DEFAULT_OUTPUT.parent.parent.resolve()):
        if root.parent.is_symlink():
            raise ValueError(f"Expected a real directory at {root.parent}")
        root.parent.mkdir(exist_ok=True)
    root.mkdir(mode=0o700)
    for name, content in fixtures():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(content)
    with (root / "LICENSE").open("xb") as output:
        output.write((REPO / "LICENSE").read_bytes())


def fingerprint(root):
    """Hash regular files under Harbor/ and Ridge/ without following symlinks."""
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f"Expected a real directory at {root}")

    def scan_error(error):
        raise error

    files = []
    for library in ("Harbor", "Ridge"):
        lib_dir = root / library
        if lib_dir.is_symlink() or not lib_dir.is_dir():
            raise ValueError(f"Expected a real directory at {lib_dir}")
        for directory, subdirs, names in os.walk(lib_dir, onerror=scan_error):
            for name in subdirs + names:
                path = Path(directory) / name
                relative = path.relative_to(root)
                if path.is_symlink():
                    raise ValueError(f"Unexpected symlink at {relative}")
                if path.is_dir():
                    continue
                if not path.is_file():
                    raise ValueError(f"Unexpected non-file at {relative}")
                if path.name != ".DS_Store":
                    files.append((relative, path))
    digest = hashlib.sha256()
    for relative, path in sorted(files):
        digest.update(relative.as_posix().encode() + b"\0")
        content = hashlib.sha256()
        with path.open("rb") as source:
            for block in iter(lambda: source.read(128 * 1024), b""):
                content.update(block)
        digest.update(content.digest())
    return digest.hexdigest()


def validate(root):
    """Check only a synthetic tree. Return a stable workload ID for comparisons."""
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f"Expected a real directory at {root}")
    expected = dict(fixtures())
    expected[Path("LICENSE")] = (REPO / "LICENSE").read_bytes()
    directories = {p for name in expected for p in name.parents}
    actual = set()
    for path in root.rglob("*"):
        relative = path.relative_to(root)
        if path.is_symlink():
            raise ValueError(f"Unexpected symlink at {relative}")
        if path.is_dir():
            if relative not in directories:
                raise ValueError(f"Unexpected directory at {relative}")
        elif path.name != ".DS_Store":
            actual.add(relative)
    if actual != expected.keys():
        raise ValueError(f"Missing or unexpected files: {sorted(actual ^ expected.keys())}")

    digest = hashlib.sha256()
    for name, content in sorted(expected.items()):
        path = root / name
        if (not path.is_file() or path.stat().st_size != len(content)
                or path.read_bytes() != content):
            raise ValueError(f"Changed file: {name}")
        if name == Path("LICENSE"):
            continue
        digest.update(name.as_posix().encode() + b"\0")
        digest.update(hashlib.sha256(content).digest())
        if name.suffix == ".md":
            source = content.decode("utf-8")
            for target in re.findall(r"\]\(([^)]+)\)", source):
                resolved = (path.parent / target).resolve()
                resolved.relative_to(root.resolve() / name.parts[0])
                if not resolved.is_file():
                    raise ValueError(f"Broken link in {name}: {target}")
            if name.parent.name == "archive":
                size = int(name.stem)
                if (len(content) != size or len(source) >= size
                        or not source.endswith(f"\n\n## End of survey {size}\n")):
                    raise ValueError(f"Invalid boundary file: {name}")
    return digest.hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("generate", "validate"))
    parser.add_argument("output", type=Path, nargs="?", default=DEFAULT_OUTPUT,
                        help="Corpus directory (default: .build/reader-corpus). Generation needs a new path.")
    args = parser.parse_args()
    try:
        if args.command == "generate":
            generate(args.output)
        workload_id = validate(args.output)
        print(f"Verified reader corpus {workload_id} in {args.output}")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
