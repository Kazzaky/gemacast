#!/usr/bin/env bash
# Build a .rpm package from an existing .deb using alien.
# Expects env vars: VERSION, ARCH, APPIMAGE_ARCH
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
ARCH="${ARCH:?ARCH is required}"
APPIMAGE_ARCH="${APPIMAGE_ARCH:?APPIMAGE_ARCH is required}"

DEB_FILE="gemacast-pc_${VERSION}_${ARCH}.deb"

if [ ! -f "$DEB_FILE" ]; then
  echo "::error::$DEB_FILE not found — build .deb first"
  exit 1
fi

# Keep Alien's generated files isolated. Searching the repository root could
# otherwise select an old or unrelated .spec file left by another build.
RPM_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gemacast-rpm.XXXXXX")
RPM_WORK_DIR=$(cd "$RPM_WORK_DIR" && pwd)
cleanup() {
  if [ -d "$RPM_WORK_DIR" ]; then
    sudo rm -rf -- "$RPM_WORK_DIR" || rm -rf -- "$RPM_WORK_DIR" || true
  fi
}
trap cleanup EXIT

DEB_PATH="$(pwd)/$DEB_FILE"
(
  cd "$RPM_WORK_DIR"
  sudo alien --generate --to-rpm --target="${APPIMAGE_ARCH}" --scripts "$DEB_PATH"
)

# Alien writes the spec inside its generated package tree. Require exactly one
# Gemacast spec and verify its Name field instead of accepting an arbitrary
# first .spec found anywhere below the current working directory.
mapfile -t SPEC_FILES < <(find "$RPM_WORK_DIR" -type f -name 'gemacast-pc-*.spec' -print)
if [ "${#SPEC_FILES[@]}" -ne 1 ]; then
  echo "::error::expected exactly one generated Gemacast spec, found ${#SPEC_FILES[@]}"
  exit 1
fi

SPEC_FILE="${SPEC_FILES[0]}"
if ! grep -Eq '^Name:[[:space:]]*gemacast-pc[[:space:]]*$' "$SPEC_FILE"; then
  echo "::error::generated spec does not describe the gemacast-pc package: $SPEC_FILE"
  exit 1
fi

# Build the RPM package from the uniquely identified spec file.
BUILD_DIR=$(dirname "$SPEC_FILE")
RPMBUILD_OUT=$(sudo rpmbuild --define "_rpmdir $RPM_WORK_DIR" --buildroot "$BUILD_DIR" --target "${APPIMAGE_ARCH}" -bb "$SPEC_FILE" 2>&1)
echo "$RPMBUILD_OUT"

# Parse the output path from rpmbuild's "Wrote:" line.
RPM_FILE=$(printf '%s\n' "$RPMBUILD_OUT" | sed -n 's/^Wrote: //p' | head -1)
if [ -z "$RPM_FILE" ] || [ ! -f "$RPM_FILE" ]; then
  echo "::error::rpmbuild did not produce an RPM file (parsed: '$RPM_FILE')"
  exit 1
fi

mv -f -- "$RPM_FILE" "gemacast-pc-${VERSION}.${APPIMAGE_ARCH}.rpm"
echo "Built: gemacast-pc-${VERSION}.${APPIMAGE_ARCH}.rpm"
