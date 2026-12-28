#!/usr/bin/env python3

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = Path("Sources/NeonInkDocuments/LibraryModels.swift")
PATTERNS = (
    re.compile(r'\[\s*"md",\s*"markdown"'),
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
        text = path.read_text(encoding="utf-8")
        lines = {text.count("\n", 0, match.start()) + 1 for pattern in PATTERNS for match in pattern.finditer(text)}
        found.extend(f"{relative}:{number}: {MESSAGE}" for number in sorted(lines))
    return found


def main() -> int:
    found = violations()
    if found:
        print("\n".join(found), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
