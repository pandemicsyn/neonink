#!/usr/bin/env python3

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CRYPTOKIT_ORACLE_TESTS = {Path("Tests/NeonInkTests/Changes/LibraryReconciliationTests.swift")}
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
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if "SHA256.hash" in line and "%02x" in line:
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
