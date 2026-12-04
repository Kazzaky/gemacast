#!/usr/bin/env bash
# Verify RPM package metadata, contents, firewall helper, and scriptlets.
# Expects env vars: VERSION, APPIMAGE_ARCH
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
APPIMAGE_ARCH="${APPIMAGE_ARCH:?APPIMAGE_ARCH is required}"
RPM_FILE="gemacast-pc-${VERSION}.${APPIMAGE_ARCH}.rpm"

if [ ! -f "$RPM_FILE" ]; then
  echo "::error::$RPM_FILE not found"
  exit 1
fi

echo "=== RPM metadata ==="
rpm -qip "$RPM_FILE"

echo ""
echo "=== RPM contents ==="
CONTENTS=$(rpm -qlp "$RPM_FILE")
printf '%s\n' "$CONTENTS"

ERRORS=0

if printf '%s\n' "$CONTENTS" | grep -qE '/gemacast-pc([[:space:]]|$)'; then
  echo "PASS: Gemacast executable found in RPM"
else
  echo "FAIL: Gemacast executable not found in RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$CONTENTS" | grep -Eiq '/(adb(\.exe)?|AdbWinApi\.dll|AdbWinUsbApi\.dll)([[:space:]]|$)'; then
  echo "FAIL: ADB runtime binary found in RPM"
  ERRORS=$((ERRORS + 1))
else
  echo "PASS: no ADB runtime binaries are packaged"
fi

if printf '%s\n' "$CONTENTS" | grep -q '/firewalld/services/gemacast.xml$'; then
  echo "PASS: firewalld service found in RPM"
else
  echo "FAIL: firewalld service not found in RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$CONTENTS" | grep -q '/usr/libexec/gemacast/iptables.sh$'; then
  echo "PASS: direct iptables helper found in RPM"
else
  echo "FAIL: direct iptables helper not found in RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$CONTENTS" | grep -q '/systemd/system/gemacast-iptables.service$'; then
  echo "PASS: iptables systemd unit found in RPM"
else
  echo "FAIL: iptables systemd unit not found in RPM"
  ERRORS=$((ERRORS + 1))
fi

if rpm -qpR "$RPM_FILE" | grep -qi 'iptables'; then
  echo "PASS: iptables runtime dependency declared"
else
  echo "FAIL: iptables runtime dependency missing"
  ERRORS=$((ERRORS + 1))
fi

# alien --scripts must carry both maintainer scripts into RPM scriptlets.
SCRIPTLETS=$(rpm -qp --scripts "$RPM_FILE" 2>/dev/null || true)

# Alien maps Debian prerm to RPM %preun. Verify that stopping the service is
# performed before the payload (including the systemd unit file) is removed.
PREUN_SCRIPTLET=$(printf '%s\n' "$SCRIPTLETS" | awk '
  /^preuninstall scriptlet/ { capture = 1; next }
  capture && /^[[:alnum:]_-]+ scriptlet/ { exit }
  capture { print }
')
if printf '%s\n' "$PREUN_SCRIPTLET" | grep -F 'systemctl stop gemacast-iptables.service' >/dev/null; then
  echo "PASS: systemd stop is carried by the RPM pre-uninstall scriptlet"
else
  echo "FAIL: RPM pre-uninstall scriptlet does not stop the systemd unit"
  ERRORS=$((ERRORS + 1))
fi
if printf '%s\n' "$PREUN_SCRIPTLET" | grep -F 'systemd-unit-enabled-owned' >/dev/null &&
   printf '%s\n' "$PREUN_SCRIPTLET" | grep -F 'systemctl disable gemacast-iptables.service' >/dev/null; then
  echo "PASS: RPM pre-uninstall disables only package-owned systemd enablement"
else
  echo "FAIL: RPM pre-uninstall does not protect pre-existing systemd enablement"
  ERRORS=$((ERRORS + 1))
fi

# The RPM payload's package-state path must be guarded at every root-run entry point.
for marker in 'state_parent_is_safe()' 'STATE_PARENT=/var/lib/gemacast' 'systemd-unit-enabled-owned'; do
  if printf '%s\n' "$SCRIPTLETS" | grep -F "$marker" >/dev/null; then
    echo "PASS: RPM scriptlets include '$marker'"
  else
    echo "FAIL: RPM scriptlets are missing '$marker'"
    ERRORS=$((ERRORS + 1))
  fi
done
if printf '%s\n' "$SCRIPTLETS" | grep -F 'rm -f /etc/systemd/system/multi-user.target.wants/gemacast-iptables.service' >/dev/null; then
  echo "FAIL: RPM post-uninstall scriptlet unconditionally removes systemd enablement"
  ERRORS=$((ERRORS + 1))
else
  echo "PASS: RPM post-uninstall does not unlink pre-existing systemd enablement"
fi

# Check the scriptlet's argument guard without touching the host systemd state.
LIFECYCLE_TEST_DIR=$(mktemp -d)
trap 'rm -rf "$LIFECYCLE_TEST_DIR"' EXIT
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cat > "$LIFECYCLE_TEST_DIR/systemctl" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "$GEMACAST_SYSTEMCTL_LOG"
MOCK
chmod 755 "$LIFECYCLE_TEST_DIR/systemctl"
run_prerm() {
  PATH="$LIFECYCLE_TEST_DIR:$PATH" \
    GEMACAST_SYSTEMCTL_LOG="$LIFECYCLE_TEST_DIR/systemctl.log" \
    sh "$REPO_ROOT/linux/deb-prerm.sh" "$1"
}
run_prerm 1
run_prerm upgrade
if [ -s "$LIFECYCLE_TEST_DIR/systemctl.log" ]; then
  echo "FAIL: pre-removal hook stopped the service during upgrade"
  ERRORS=$((ERRORS + 1))
else
  echo "PASS: pre-removal hook leaves the service running during upgrade"
fi
run_prerm 0
run_prerm remove
STOP_CALLS=$(grep -Fxc 'stop gemacast-iptables.service' "$LIFECYCLE_TEST_DIR/systemctl.log" 2>/dev/null || true)
if [ "$STOP_CALLS" = 2 ]; then
  echo "PASS: pre-removal hook stops the unit on final removal"
else
  echo "FAIL: pre-removal hook did not issue exactly two removal stop calls (found $STOP_CALLS)"
  ERRORS=$((ERRORS + 1))
fi
DISABLE_CALLS=$(grep -Fxc 'disable gemacast-iptables.service' "$LIFECYCLE_TEST_DIR/systemctl.log" 2>/dev/null || true)
if [ "$DISABLE_CALLS" = 0 ]; then
  echo "PASS: pre-removal hook preserves enablement when no package ownership marker exists"
else
  echo "FAIL: pre-removal hook disabled a unit without an ownership marker"
  ERRORS=$((ERRORS + 1))
fi
if printf '%s\n' "$SCRIPTLETS" | grep -q 'add-service=gemacast'; then
  echo "PASS: firewalld post-install scriptlet carried into RPM"
else
  echo "FAIL: firewalld post-install scriptlet missing from RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$SCRIPTLETS" | grep -q 'remove-service=gemacast'; then
  echo "PASS: firewalld post-uninstall scriptlet carried into RPM"
else
  echo "FAIL: firewalld post-uninstall scriptlet missing from RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$SCRIPTLETS" | grep -q 'iptables_helper=/usr/libexec/gemacast/iptables.sh' &&
   printf '%s\n' "$SCRIPTLETS" | grep -Fq '"$iptables_helper" start'; then
  echo "PASS: direct iptables install hook carried into RPM"
else
  echo "FAIL: direct iptables install hook missing from RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$SCRIPTLETS" | grep -q 'iptables_helper=/usr/libexec/gemacast/iptables.sh' &&
   printf '%s\n' "$SCRIPTLETS" | grep -Fq '"$iptables_helper" stop'; then
  echo "PASS: direct iptables removal hook carried into RPM"
else
  echo "FAIL: direct iptables removal hook missing from RPM"
  ERRORS=$((ERRORS + 1))
fi

if printf '%s\n' "$SCRIPTLETS" | grep -Eiq '(^|[[:space:]])ufw[[:space:]]+(allow|delete|status)'; then
  echo "FAIL: RPM scriptlets still invoke UFW"
  ERRORS=$((ERRORS + 1))
else
  echo "PASS: RPM scriptlets do not invoke UFW"
fi

if [ "$ERRORS" -gt 0 ]; then
  echo "=== $ERRORS RPM structure check(s) failed ==="
  exit 1
fi

echo "All RPM structure checks passed"
