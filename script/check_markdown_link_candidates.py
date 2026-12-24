#!/usr/bin/env python3

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = Path("Sources/NeonInkDocuments/LibraryFileSystem.swift")
PATTERN = re.compile(r'appendingPathExtension\("(md|markdown)"\)')
MESSAGE = (
    "use LibraryFileSystem.markdownLinkCandidates(for:); "
    "extensionless Markdown link fallbacks belong in one helper"
)


def violations(root: Path = ROOT) -> list[str]:
    found: list[str] = []
    for path in sorted((root / "Sources").rglob("*.swift")):
        relative = path.relative_to(root)
        if relative == CANONICAL:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if PATTERN.search(line):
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
