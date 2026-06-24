#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
# Wipe dist first: `zip` appends to an existing archive, so stale files (e.g. a
# removed script) would otherwise linger across rebuilds.
OUT="$ROOT/dist"; rm -rf "$OUT"; mkdir -p "$OUT"

# Compile pinhelper if not already present.
if [ ! -f prebuilt/pinhelper ]; then
  command -v aarch64-linux-android-clang >/dev/null || { echo "need aarch64-linux-android-clang"; exit 1; }
  aarch64-linux-android-clang -O2 -o prebuilt/pinhelper src/pin.c
fi

build_variant() {
  mb=$1; label=$2
  stage=$(mktemp -d)
  cp -a src/. "$stage"/
  cp prebuilt/pinhelper "$stage"/pinhelper
  rm -f "$stage"/pin.c
  mv "$stage"/module.prop.in "$stage"/module.prop
  sed -i "s/@SIZE_MB@/$mb/g" "$stage"/customize.sh
  sed -i "s/@SIZE_LABEL@/$label/g" "$stage"/module.prop
  ( cd "$stage" && zip -qr9 "$OUT/swapfile_magisk-$label.zip" . )
  rm -rf "$stage"
  echo "built dist/swapfile_magisk-$label.zip (SIZE_MB=$mb)"
}

build_variant 2048 2GB
build_variant 4096 4GB
build_variant 8192 8GB
