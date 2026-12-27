#!/usr/bin/env bash
# build-libev.sh stops on a tarball with the wrong checksum, before unpacking (#57).
# With a genuine libev-4.33.tar.gz as $1: also that it builds, and stops when one byte differs.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/scripts" "$TMP/build"
cp "$HERE/build-libev.sh" "$TMP/scripts/"
TGZ="$TMP/build/libev-4.33.tar.gz"

refused() {
  if "$TMP/scripts/build-libev.sh" >"$TMP/log" 2>&1; then
    echo "FAIL: $1 was built" >&2; exit 1
  fi
  grep -q 'checksum mismatch' "$TMP/log" || { cat "$TMP/log" >&2; exit 1; }
  if compgen -G "$TMP/build/libev-4.33-*" >/dev/null; then
    echo "FAIL: $1 was unpacked" >&2; exit 1
  fi
  echo "ok: $1 is refused"
}

echo "not libev" >"$TGZ"
refused "another file"

if [[ -n "${1:-}" ]]; then
  cp "$1" "$TGZ"
  printf 'X' | dd of="$TGZ" bs=1 seek=1000 conv=notrunc 2>/dev/null
  refused "a tarball with one byte changed"
  cp "$1" "$TGZ"
  "$TMP/scripts/build-libev.sh" >"$TMP/log" 2>&1 || { tail -20 "$TMP/log" >&2; exit 1; }
  echo "ok: the genuine tarball builds"
fi
