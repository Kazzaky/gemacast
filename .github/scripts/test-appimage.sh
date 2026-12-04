#!/usr/bin/env bash
# Verify AppImage structure, absence of bundled ADB, and smoke test.
# Expects env vars: VERSION, ARCH
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
ARCH="${ARCH:?ARCH is required}"

APPIMAGE="gemacast-pc-${VERSION}-${ARCH}.AppImage"
APPIMAGE_PATH="$(cd "$(dirname "$APPIMAGE")" && pwd)/$(basename "$APPIMAGE")"
ERRORS=0

# AppImage's --appimage-extract creates ./squashfs-root. Run it inside a
# unique private directory instead of deleting a predictable path in the
# caller's working directory.
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gemacast-appimage-test.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT
EXTRACT_DIR="$TEST_ROOT/extract"
mkdir -p "$EXTRACT_DIR"

# Guard the AppImage build toolchain against regressions to mutable, unverified
# downloads. These checks are static and do not execute or download build tools.
BUILD_SCRIPT="$(dirname "${BASH_SOURCE[0]}")/build-appimage.sh"
if grep -F 'releases/download/continuous' "$BUILD_SCRIPT" >/dev/null; then
  echo "FAIL: AppImage build still downloads a mutable continuous release"
  ERRORS=$((ERRORS+1))
else
  echo "PASS: AppImage build uses immutable release tags"
fi
if grep -F 'APPIMAGETOOL_SHA256=' "$BUILD_SCRIPT" >/dev/null &&
   grep -F 'APPIMAGE_RUNTIME_SHA256=' "$BUILD_SCRIPT" >/dev/null &&
   grep -F 'sha256sum --check --status' "$BUILD_SCRIPT" >/dev/null &&
   grep -F -- '--runtime-file "$APPIMAGE_RUNTIME"' "$BUILD_SCRIPT" >/dev/null; then
  echo "PASS: AppImage tool and runtime downloads are SHA-256 verified"
else
  echo "FAIL: AppImage build toolchain is missing checksum/runtime verification"
  ERRORS=$((ERRORS+1))
fi

if [ ! -f "$APPIMAGE" ]; then
  echo "::error::$APPIMAGE not found"
  exit 1
fi

# Downloaded files from GitHub releases don't have +x permission
chmod +x "$APPIMAGE"

# Verify file exists and is executable
if [ -x "$APPIMAGE" ]; then
  echo "PASS: AppImage is executable"
else
  echo "FAIL: AppImage is not executable"; ERRORS=$((ERRORS+1))
fi

# Verify it's a valid AppImage (has magic bytes)
if file "$APPIMAGE" | grep -qi "elf\|appimage\|executable"; then
  echo "PASS: AppImage is a valid ELF binary"
else
  echo "FAIL: AppImage doesn't appear to be a valid binary"; ERRORS=$((ERRORS+1))
fi

# Extract and verify contents in a private temporary directory.
(
  cd "$EXTRACT_DIR"
  "$APPIMAGE_PATH" --appimage-extract >/dev/null 2>&1
)
if [ -f "$EXTRACT_DIR/squashfs-root/usr/bin/gemacast-pc" ]; then
  echo "PASS: gemacast-pc binary found inside AppImage"
else
  echo "FAIL: gemacast-pc binary not found inside AppImage"; ERRORS=$((ERRORS+1))
fi

if [ -e "$EXTRACT_DIR/squashfs-root/usr/bin/adb" ]; then
  echo "FAIL: unexpected ADB binary bundled inside AppImage"; ERRORS=$((ERRORS+1))
else
  echo "PASS: no ADB binary is bundled"
fi

# Smoke test: run under xvfb
echo ""
echo "Smoke test: running AppImage under xvfb..."
xvfb-run --auto-servernum "$APPIMAGE_PATH" --appimage-extract-and-run &
PID=$!
sleep 5

if kill -0 $PID 2>/dev/null; then
  echo "PASS: AppImage process is running (PID $PID)"
  kill $PID 2>/dev/null || true
  wait $PID 2>/dev/null || true
else
  echo "FAIL: AppImage process exited prematurely"; ERRORS=$((ERRORS+1))
fi

if [ $ERRORS -gt 0 ]; then
  echo "=== $ERRORS AppImage check(s) failed ==="
  exit 1
fi
echo "All AppImage checks passed"
