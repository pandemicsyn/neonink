#!/usr/bin/env bash
# Run the pinned SwiftFormat release so every Mac and CI format identically.
#
#   script/format.sh          format the package in place
#   script/format.sh --lint   check formatting without changing files (CI)
#
# The binary is downloaded once, checksum-verified and cached in .build/tools.
set -euo pipefail

VERSION="0.64.8"
SHA256="0e72c4bbd35c795723fcb1d9baf672eecac1a9569fed1bd8afc2f79f0c0ce67b"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS="$ROOT/.build/tools/swiftformat-$VERSION"
BIN="$TOOLS/swiftformat"

if [[ ! -x "$BIN" ]]; then
    mkdir -p "$TOOLS"
    ZIP="$TOOLS/swiftformat.zip"
    echo "Downloading SwiftFormat ${VERSION}..." >&2
    curl --fail --silent --show-error --location --output "$ZIP" \
        "https://github.com/nicklockwood/SwiftFormat/releases/download/$VERSION/swiftformat.zip"
    echo "$SHA256  $ZIP" | shasum -a 256 --check --status || {
        echo "error: SwiftFormat $VERSION checksum mismatch" >&2
        rm -f "$ZIP"
        exit 1
    }
    unzip -oq "$ZIP" -d "$TOOLS"
    rm -f "$ZIP"
    chmod +x "$BIN"
fi

cd "$ROOT"
exec "$BIN" . "$@"
