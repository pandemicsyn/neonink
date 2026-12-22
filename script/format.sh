#!/usr/bin/env bash
# Run the pinned SwiftFormat release so every Mac and CI format identically.
#
#   script/format.sh          format the package in place
#   script/format.sh --lint   check formatting without changing files (CI)
#
# The binary is downloaded once, checksum-verified and cached across worktrees
# in NEONINK_TOOL_CACHE_DIR (default: ~/Library/Caches/neonink/tools), falling
# back to .build/tools when the shared cache is unavailable.
set -euo pipefail

VERSION="0.64.8"
SHA256="0e72c4bbd35c795723fcb1d9baf672eecac1a9569fed1bd8afc2f79f0c0ce67b"

D="${BASH_SOURCE[0]}"; [[ "$D" == */* ]] && D="${D%/*}" || D="."
ROOT="$(cd "$D/.." && pwd)"
LOCAL_TOOLS="$ROOT/.build/tools/swiftformat-$VERSION"

if [[ -n "${NEONINK_TOOL_CACHE_DIR:-}" ]]; then
    CACHE_ROOT="$NEONINK_TOOL_CACHE_DIR"
elif [[ -n "${XDG_CACHE_HOME:-}" ]]; then
    CACHE_ROOT="$XDG_CACHE_HOME/neonink/tools"
elif [[ -n "${HOME:-}" ]]; then
    CACHE_ROOT="$HOME/Library/Caches/neonink/tools"
else
    CACHE_ROOT="$ROOT/.build/tools"
fi
SHARED_TOOLS="$CACHE_ROOT/swiftformat-$VERSION"

if [[ -x "$SHARED_TOOLS/swiftformat" ]]; then
    BIN="$SHARED_TOOLS/swiftformat"
elif [[ -x "$LOCAL_TOOLS/swiftformat" ]]; then
    BIN="$LOCAL_TOOLS/swiftformat"
else
    if mkdir -p "$SHARED_TOOLS" 2>/dev/null && [[ -w "$SHARED_TOOLS" ]]; then
        TOOLS="$SHARED_TOOLS"
    else
        TOOLS="$LOCAL_TOOLS"
        mkdir -p "$TOOLS"
    fi
    BIN="$TOOLS/swiftformat"
    TMP_DIR="$(mktemp -d "$TOOLS/.download.XXXXXX")"
    trap 'rm -rf "$TMP_DIR"' EXIT
    ZIP="$TMP_DIR/swiftformat.zip"
    echo "Downloading SwiftFormat ${VERSION}..." >&2
    curl --fail --silent --show-error --location --output "$ZIP" \
        "https://github.com/nicklockwood/SwiftFormat/releases/download/$VERSION/swiftformat.zip"
    echo "$SHA256  $ZIP" | shasum -a 256 --check --status || {
        echo "error: SwiftFormat $VERSION checksum mismatch" >&2
        exit 1
    }
    unzip -oq "$ZIP" -d "$TMP_DIR/out"
    chmod +x "$TMP_DIR/out/swiftformat"
    mv -f "$TMP_DIR/out/swiftformat" "$BIN"
    rm -rf "$TMP_DIR"
    trap - EXIT
fi

cd "$ROOT"
exec "$BIN" . "$@"
