#!/usr/bin/env bash
# Build an AppImage from an extracted cargo-dist binary archive.
# The AppImage contains only Gemacast; runtime transport does not use ADB.
# Expects env vars: VERSION, ARCH, DIST_EXTRACTED (path to extracted binary dir)
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
ARCH="${ARCH:?ARCH is required}"
DIST_EXTRACTED="${DIST_EXTRACTED:-dist_extracted}"

case "$VERSION" in
  ""|*[!0-9A-Za-z.+~-]*)
    echo "::error::VERSION contains characters unsafe for an AppImage filename: $VERSION"
    exit 1
    ;;
esac
case "$ARCH" in
  x86_64|aarch64) ;;
  *)
    echo "::error::Unsupported AppImage architecture: $ARCH"
    exit 1
    ;;
esac

# Build from a fresh private directory so stale AppDir files (including
# removed runtimes) cannot be carried into the release image.
BUILD_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gemacast-appimage-build.XXXXXX")
trap 'rm -rf -- "$BUILD_ROOT"' EXIT
APPDIR="$BUILD_ROOT/Gemacast.AppDir"
APPIMAGETOOL="$BUILD_ROOT/appimagetool"
APPIMAGE_RUNTIME="$BUILD_ROOT/runtime"

# Pin the official AppImage tooling to immutable release tags and verify
# both downloads against the SHA-256 digests published by GitHub Releases.
APPIMAGETOOL_VERSION=1.9.1
APPIMAGE_RUNTIME_VERSION=20251108
case "$ARCH" in
  x86_64)
    APPIMAGETOOL_SHA256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
    APPIMAGE_RUNTIME_SHA256=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d
    ;;
  aarch64)
    APPIMAGETOOL_SHA256=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
    APPIMAGE_RUNTIME_SHA256=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444
    ;;
esac

mkdir -p "$APPDIR/usr/bin"
mkdir -p "$APPDIR/usr/share/applications"
mkdir -p "$APPDIR/usr/share/icons/hicolor/256x256/apps"

cp "${DIST_EXTRACTED}/gemacast-pc" "$APPDIR/usr/bin/"

# The desktop AppImage contains only Gemacast; device transport does not use ADB.
chmod 755 "$APPDIR/usr/bin/gemacast-pc"

cp linux/gemacast-pc.desktop "$APPDIR/"
cp linux/gemacast-pc.desktop "$APPDIR/usr/share/applications/"
cp linux/gemacast-pc.png "$APPDIR/gemacast-pc.png"
cp linux/gemacast-pc.png "$APPDIR/usr/share/icons/hicolor/256x256/apps/gemacast-pc.png"
cp linux/gemacast-pc.png "$APPDIR/.DirIcon"

# Create AppRun — written via printf to avoid heredoc/YAML conflicts
printf '#!/bin/bash\nSELF="$(readlink -f "$0")"\nHERE="${SELF%/*}"\nexport PATH="${HERE}/usr/bin:${PATH}"\nexec "${HERE}/usr/bin/gemacast-pc" "$@"\n' > "$APPDIR/AppRun"
chmod +x "$APPDIR/AppRun"

# Download immutable, versioned releases rather than the mutable continuous tag.
wget -q --tries=3 --timeout=30 \
  "https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VERSION}/appimagetool-${ARCH}.AppImage" \
  -O "$APPIMAGETOOL"
wget -q --tries=3 --timeout=30 \
  "https://github.com/AppImage/type2-runtime/releases/download/${APPIMAGE_RUNTIME_VERSION}/runtime-${ARCH}" \
  -O "$APPIMAGE_RUNTIME"

printf '%s  %s\n' "$APPIMAGETOOL_SHA256" "$APPIMAGETOOL" | sha256sum --check --status
printf '%s  %s\n' "$APPIMAGE_RUNTIME_SHA256" "$APPIMAGE_RUNTIME" | sha256sum --check --status
chmod 755 "$APPIMAGETOOL" "$APPIMAGE_RUNTIME"

"$APPIMAGETOOL" --appimage-extract-and-run --no-appstream \
  --runtime-file "$APPIMAGE_RUNTIME" "$APPDIR" \
  "gemacast-pc-${VERSION}-${ARCH}.AppImage"

echo "Built: gemacast-pc-${VERSION}-${ARCH}.AppImage"
