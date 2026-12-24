#!/usr/bin/env python3

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = Path("Sources/NeonInkDocuments/LibraryModels.swift")
PATTERNS = (
    re.compile(r'\["md",\s*"markdown"'),
    re.compile(r'hasSuffix\("\.md"\)'),
)
MESSAGE = (
    "use DocumentFormat.from(fileExtension:) or DocumentFormat.markdownExtensions; "
    "hardcoded Markdown extension lists drift from the supported set"
)


def violations(root: Path = ROOT) -> list[str]:
    found: list[str] = []
    sources = root / "Sources"
    for path in sorted(sources.rglob("*.swift")):
        relative = path.relative_to(root)
        if relative == CANONICAL:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if any(pattern.search(line) for pattern in PATTERNS):
                found.append(f"{relative}:{number}: {MESSAGE}")
    return found


def main() -> int:
    found = violations()
    if found:
        print("\n".join(found), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
