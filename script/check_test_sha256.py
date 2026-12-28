#!/usr/bin/env python3

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CRYPTOKIT_ORACLE_TESTS = {Path("Tests/NeonInkTests/Changes/LibraryReconciliationTests.swift")}
# Match one line, or a map chained directly onto the hash across lines. Arguments can nest two levels.
COPIED_FORMAT = re.compile(
    r"SHA256\.hash(?:.*%02x|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)\s*\.\s*(?:compactM|m)ap\s*\{[^{}]*%02x)"
    r"|%02x.*SHA256\.hash"
)
MESSAGE = (
    "use DocumentRevisionHasher.sha256Hex(data:); "
    "copied SHA256.hash hex formatting drifts from the revision hasher"
)


def violations(root: Path = ROOT) -> list[str]:
    found: list[str] = []
    for path in sorted((root / "Tests").rglob("*.swift")):
        relative = path.relative_to(root)
        if relative in CRYPTOKIT_ORACLE_TESTS:
            continue
        text = path.read_text(encoding="utf-8")
        lines = {text.count("\n", 0, match.start()) + 1 for match in COPIED_FORMAT.finditer(text)}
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
