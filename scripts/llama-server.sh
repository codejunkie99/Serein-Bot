#!/bin/bash
# Puts the pinned llama.cpp `llama-server` (MIT, ggml-org) into the app, for Serein's built-in
# model (BuiltInModel): scripts/llama-server.sh <Serein.app>. The server goes to Contents/MacOS,
# its libraries to Contents/Frameworks; signing is build.sh's.
#
# The pins are BuiltInModel.Server's in Sources/SereinCore/BuiltInModel.swift (one source of
# truth). The archive comes from llama.cpp's own GitHub release and must match the pinned SHA-256.
# Apple silicon only: Intel Macs get no built-in model. SEREIN_BUILTIN_MODEL=0 builds without it.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:?usage: scripts/llama-server.sh <Serein.app>}"
PINS=Sources/SereinCore/BuiltInModel.swift
pin() { sed -n "s/.*static let $1 = \"\\([^\"]*\\)\".*/\\1/p" "$PINS" | head -1; }
TAG="$(pin tag)"
ARCHIVE="$(pin archive)"
ARCHIVE_SHA="$(pin archiveSHA256)"
[ -n "$TAG" ] && [ -n "$ARCHIVE" ] || { echo "llama-server: a pin is missing from $PINS" >&2; exit 1; }
[[ "$ARCHIVE_SHA" =~ ^[0-9a-f]{64}$ ]] || { echo "llama-server: $ARCHIVE_SHA is not a SHA-256" >&2; exit 1; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

MACOS="$APP/Contents/MacOS"
FRAMEWORKS="$APP/Contents/Frameworks"
mkdir -p "$MACOS" "$FRAMEWORKS"
# This release or none: nothing older stays in the bundle.
rm -f "$MACOS/llama-server" "$FRAMEWORKS"/libllama*.dylib "$FRAMEWORKS"/libggml*.dylib "$FRAMEWORKS"/libmtmd*.dylib
if [ "${SEREIN_BUILTIN_MODEL:-1}" = 0 ]; then
  echo "llama-server: SEREIN_BUILTIN_MODEL=0, building without the built-in model"
  exit 0
fi

CACHE=".build/llama-server/$TAG"
mkdir -p "$CACHE"
if [ ! -s "$CACHE/$ARCHIVE" ]; then
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$CACHE/$ARCHIVE.part" \
    "https://github.com/ggml-org/llama.cpp/releases/download/$TAG/$ARCHIVE"
  mv "$CACHE/$ARCHIVE.part" "$CACHE/$ARCHIVE"
fi
[ "$(sha256 "$CACHE/$ARCHIVE")" = "$ARCHIVE_SHA" ] || {
  rm -f "$CACHE/$ARCHIVE"
  echo "llama-server: $ARCHIVE is not the pinned file" >&2
  exit 1
}
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tar -xzf "$CACHE/$ARCHIVE" -C "$WORK"
SRC="$WORK/llama-$TAG"
[ -x "$SRC/llama-server" ] || { echo "llama-server: the archive has no llama-server" >&2; exit 1; }

install -m 0755 "$SRC/llama-server" "$MACOS/llama-server"
# The server's own libraries, by the names it links (@rpath/lib*.1.dylib), and what those link.
for lib in libllama-server-impl.dylib libllama-common.1.dylib libmtmd.1.dylib libllama.1.dylib libggml.1.dylib \
  libggml-cpu.1.dylib libggml-blas.1.dylib libggml-metal.1.dylib libggml-rpc.1.dylib libggml-base.1.dylib; do
  # Copy the file a symlink names, under the link's name.
  install -m 0644 "$(cd "$SRC" && python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$lib")" "$FRAMEWORKS/$lib"
done
# The release looks beside itself (@loader_path); in the app its libraries are in Frameworks.
install_name_tool -add_rpath @executable_path/../Frameworks "$MACOS/llama-server" 2>/dev/null
cmp -s "$SRC/LICENSE" docs/licenses/llama.cpp-MIT.txt || { echo "llama-server: the release licence differs from docs/licenses/llama.cpp-MIT.txt" >&2; exit 1; }
echo "llama-server: $TAG staged"
