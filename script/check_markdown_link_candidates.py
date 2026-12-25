#!/usr/bin/env python3

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = Path("Sources/NeonInkDocuments/LibraryFileSystem.swift")
MD = re.compile(r'appendingPathExtension\("md"\)')
MARKDOWN = re.compile(r'appendingPathExtension\("markdown"\)')
PAIR_WINDOW = 8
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
        lines = path.read_text(encoding="utf-8").splitlines()
        md_lines = [number for number, line in enumerate(lines, start=1) if MD.search(line)]
        markdown_lines = [number for number, line in enumerate(lines, start=1) if MARKDOWN.search(line)]
        reported: set[int] = set()
        for md_line in md_lines:
            for markdown_line in markdown_lines:
                if abs(md_line - markdown_line) <= PAIR_WINDOW:
                    first = min(md_line, markdown_line)
                    if first not in reported:
                        found.append(f"{relative}:{first}: {MESSAGE}")
                        reported.add(first)
    return found


def main() -> int:
    found = violations()
    if found:
        print("\n".join(found), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
