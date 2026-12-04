#!/usr/bin/env bash
# Build a .deb package from an extracted cargo-dist binary archive.
# Expects env vars: VERSION, ARCH, DIST_EXTRACTED (path to extracted binary dir)
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
ARCH="${ARCH:?ARCH is required}"
DIST_EXTRACTED="${DIST_EXTRACTED:-dist_extracted}"

case "$VERSION" in
  ""|*[!0-9A-Za-z.+~-]*)
    echo "::error::VERSION contains characters unsafe for a Debian package filename: $VERSION"
    exit 1
    ;;
esac
case "$ARCH" in
  amd64|arm64) ;;
  *)
    echo "::error::Unsupported Debian package architecture: $ARCH"
    exit 1
    ;;
esac

PKG_NAME="gemacast-pc_${VERSION}_${ARCH}"
# Stage from an empty private directory so stale files from an earlier build
# can never leak into a new package (including removed ADB binaries).
PKG_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gemacast-deb.XXXXXX")
trap 'rm -rf -- "$PKG_ROOT"' EXIT

mkdir -p "${PKG_ROOT}/DEBIAN"
mkdir -p "${PKG_ROOT}/usr/bin"
mkdir -p "${PKG_ROOT}/usr/lib/firewalld/services"
mkdir -p "${PKG_ROOT}/usr/share/applications"
mkdir -p "${PKG_ROOT}/usr/share/icons/hicolor/256x256/apps"
mkdir -p "${PKG_ROOT}/usr/libexec/gemacast"
mkdir -p "${PKG_ROOT}/usr/lib/systemd/system"

# Binary
cp "${DIST_EXTRACTED}/gemacast-pc" "${PKG_ROOT}/usr/bin/"
chmod 755 "${PKG_ROOT}/usr/bin/gemacast-pc"

# Direct iptables helper and persistent systemd unit.
cp linux/gemacast-iptables.sh "${PKG_ROOT}/usr/libexec/gemacast/iptables.sh"
cp linux/gemacast-iptables.service "${PKG_ROOT}/usr/lib/systemd/system/"
chmod 755 "${PKG_ROOT}/usr/libexec/gemacast/iptables.sh"
chmod 644 "${PKG_ROOT}/usr/lib/systemd/system/gemacast-iptables.service"

# Desktop entry & icon
cp linux/gemacast-pc.desktop "${PKG_ROOT}/usr/share/applications/"
cp linux/gemacast-pc.png "${PKG_ROOT}/usr/share/icons/hicolor/256x256/apps/"

# firewalld service definition (opens UDP 23555/23556 + TCP 23559 for LAN).
# Fedora/RHEL ship firewalld blocking-by-default, so without this a fresh install
# cannot be discovered. Named plainly `gemacast.xml` so `--add-service=gemacast`
# in the maintainer scripts resolves it.
cp linux/gemacast.firewalld.xml "${PKG_ROOT}/usr/lib/firewalld/services/gemacast.xml"

# Maintainer scripts: apply/remove the firewall rules on install/uninstall.
# Best-effort (they never fail the transaction) — see the scripts. alien's
# `--scripts` carries these into the .rpm, so Fedora gets them too.
cp linux/deb-postinst.sh "${PKG_ROOT}/DEBIAN/postinst"
cp linux/deb-prerm.sh "${PKG_ROOT}/DEBIAN/prerm"
cp linux/deb-postrm.sh "${PKG_ROOT}/DEBIAN/postrm"
chmod 755 "${PKG_ROOT}/DEBIAN/postinst" "${PKG_ROOT}/DEBIAN/prerm" "${PKG_ROOT}/DEBIAN/postrm"

# Control file — written field-by-field to avoid heredoc whitespace issues
{
  echo "Package: gemacast-pc"
  echo "Version: ${VERSION}"
  echo "Section: sound"
  echo "Priority: optional"
  echo "Architecture: ${ARCH}"
  echo "Depends: iptables"
  echo "Maintainer: Echa Apriliyanto <echa.apriliyanto.dev@gmail.com>"
  echo "Description: Low-latency real-time audio streaming from PC to Android"
  echo " Gemacast streams audio from your PC to Android devices over a local"
  echo " network with minimal latency using Opus codec and UDP transport."
  echo "Homepage: https://github.com/Kazzaky/gemacast"
} > "${PKG_ROOT}/DEBIAN/control"

dpkg-deb --build --root-owner-group "${PKG_ROOT}" "${PKG_NAME}.deb"
echo "Built: ${PKG_NAME}.deb"
