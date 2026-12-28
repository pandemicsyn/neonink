#!/usr/bin/env bash
# Run the pinned SwiftFormat release so every machine and CI format identically.
#
#   script/format.sh          format the package in place
#   script/format.sh --lint   check formatting without changing files (CI)
#
# The binary is downloaded once, checksum-verified and cached across worktrees
# in NEONINK_TOOL_CACHE_DIR (default: ~/Library/Caches/neonink/tools, or
# ~/.cache/neonink/tools on Linux), falling back to .build/tools when the shared
# cache is unavailable. Update every checksum below when changing VERSION.
set -euo pipefail

VERSION="0.64.8"
CACHE_HOME="${HOME:-}/.cache"
case "$(uname -s)/$(uname -m)" in
    Darwin/*)
        ASSET="swiftformat"
        SHA256="0e72c4bbd35c795723fcb1d9baf672eecac1a9569fed1bd8afc2f79f0c0ce67b"
        CACHE_HOME="${HOME:-}/Library/Caches"
        ;;
    Linux/x86_64)
        ASSET="swiftformat_linux"
        SHA256="948ceac1e546861725c884027d67af936ceeea0e28ef52d269893e625559ce32"
        ;;
    Linux/aarch64)
        ASSET="swiftformat_linux_aarch64"
        SHA256="ea69b64331f3ea01a508198fee2eb62c1888ac2af1e20e07a3b85458428db996"
        ;;
    *)
        echo "error: no pinned SwiftFormat build for $(uname -s)/$(uname -m)" >&2
        exit 1
        ;;
esac

D="${BASH_SOURCE[0]}"; [[ "$D" == */* ]] && D="${D%/*}" || D="."
ROOT="$(cd "$D/.." && pwd)"
LOCAL_TOOLS="$ROOT/.build/tools/swiftformat-$VERSION-$ASSET"

if [[ -n "${NEONINK_TOOL_CACHE_DIR:-}" ]]; then
    CACHE_ROOT="$NEONINK_TOOL_CACHE_DIR"
elif [[ -n "${XDG_CACHE_HOME:-}" ]]; then
    CACHE_ROOT="$XDG_CACHE_HOME/neonink/tools"
elif [[ -n "${HOME:-}" ]]; then
    CACHE_ROOT="$CACHE_HOME/neonink/tools"
else
    CACHE_ROOT="$ROOT/.build/tools"
fi
SHARED_TOOLS="$CACHE_ROOT/swiftformat-$VERSION-$ASSET"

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
        "https://github.com/nicklockwood/SwiftFormat/releases/download/$VERSION/$ASSET.zip"
    echo "$SHA256  $ZIP" | shasum -a 256 --check --status || {
        echo "error: SwiftFormat $VERSION checksum mismatch" >&2
        exit 1
    }
    unzip -oq "$ZIP" -d "$TMP_DIR/out"
    chmod +x "$TMP_DIR/out/$ASSET"
    mv -f "$TMP_DIR/out/$ASSET" "$BIN"
    rm -rf "$TMP_DIR"
    trap - EXIT
fi

cd "$ROOT"
if [[ "${1:-}" == "stdin" ]]; then
    exec "$BIN" "$@"
fi
if [[ "${1:-}" == "--files" ]]; then
    shift
    if [[ $# -eq 0 || "$1" == -* ]]; then
        echo "usage: script/format.sh --files PATH... [--lint]" >&2
        exit 2
    fi
    # SwiftFormat splits even quoted paths on commas. Never edit the fragments.
    for path in "$@"; do
        if [[ "$path" == *,* ]]; then
            echo "error: --files cannot handle commas. Run script/format.sh on the repository or use stdin for a single file." >&2
            exit 2
        fi
    done
    exec "$BIN" "$@" --config "$ROOT/.swiftformat"
fi
exec "$BIN" . "$@"
