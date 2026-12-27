#!/usr/bin/env bash
# Build shared libev into lib/<os>-<arch>/ (Unix only).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBEV_VERSION="${LIBEV_VERSION:-4.33}"
# The tarball is checked against this before it is unpacked. Another
# LIBEV_VERSION needs its own hash in the environment.
if [[ "$LIBEV_VERSION" == 4.33 ]]; then
  LIBEV_SHA256="${LIBEV_SHA256:-507eb7b8d1015fbec5b935f34ebed15bf346bed04a11ab82b8eee848c4205aea}"
fi
: "${LIBEV_SHA256:?set LIBEV_SHA256 for libev $LIBEV_VERSION}"
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "libev is Unix-only" >&2; exit 1 ;;
esac
case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported arch: $uname_m" >&2; exit 1 ;;
esac

OUT="${DEST_DIR:-$ROOT/lib/${os}-${arch}}"
BUILD="$ROOT/build/libev-${LIBEV_VERSION}-${os}-${arch}"
SRC_TGZ="$ROOT/build/libev-${LIBEV_VERSION}.tar.gz"
SRC_URL="https://dist.schmorp.de/libev/Attic/libev-${LIBEV_VERSION}.tar.gz"
# mirror: the same file
SRC_URL2="https://deb.debian.org/debian/pool/main/libe/libev/libev_${LIBEV_VERSION}.orig.tar.gz"

mkdir -p "$ROOT/build" "$OUT"
if [[ ! -f "$SRC_TGZ" ]]; then
  echo "==> download libev ${LIBEV_VERSION}"
  curl -fsSL "$SRC_URL" -o "$SRC_TGZ.part" || curl -fsSL "$SRC_URL2" -o "$SRC_TGZ.part"
  mv "$SRC_TGZ.part" "$SRC_TGZ"
fi

if command -v sha256sum >/dev/null; then sum="$(sha256sum "$SRC_TGZ")"; else sum="$(shasum -a 256 "$SRC_TGZ")"; fi
if [[ "${sum%% *}" != "$LIBEV_SHA256" ]]; then
  echo "checksum mismatch: $SRC_TGZ is ${sum%% *}, want $LIBEV_SHA256" >&2
  exit 1
fi

rm -rf "$BUILD"
mkdir -p "$BUILD"
tar -xzf "$SRC_TGZ" -C "$BUILD" --strip-components=1

echo "==> configure/build libev ${LIBEV_VERSION} -> $OUT"
cd "$BUILD"
if [[ -x ./configure ]]; then
  ./configure --prefix="$BUILD/prefix" --enable-shared --disable-static
  make -j"$JOBS"
  make install
else
  echo "no configure; install libev via apt/brew for local-dev" >&2
  exit 1
fi

mkdir -p "$OUT"
# Only wildcard globs — literals like libev.dylib ignore nullglob and fail on Linux.
shopt -s nullglob
libs=(
  "$BUILD/prefix/lib"/libev.so*
  "$BUILD/prefix/lib"/libev*.dylib
  "$BUILD/prefix/lib64"/libev.so*
)
if ((${#libs[@]} == 0)); then
  echo "libev shared library not found under $BUILD/prefix/lib" >&2
  ls -la "$BUILD/prefix/lib" "$BUILD/prefix/lib64" 2>/dev/null || true
  exit 1
fi
cp -a "${libs[@]}" "$OUT/"
export EVENT_PROTOCOL_EV_INCLUDE="$BUILD/prefix/include"
echo "$EVENT_PROTOCOL_EV_INCLUDE" > "$ROOT/build/event-protocol-ev-include"
echo "EVENT_PROTOCOL_EV_INCLUDE=$EVENT_PROTOCOL_EV_INCLUDE"
ls -la "$OUT"
