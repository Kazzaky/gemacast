#!/usr/bin/env bash
# Full .deb installer test: install → verify → smoke test → uninstall → verify cleanup.
# Expects env vars: VERSION, ARCH
set -euo pipefail

VERSION="${VERSION:?VERSION is required}"
ARCH="${ARCH:?ARCH is required}"

DEB_FILE="gemacast-pc_${VERSION}_${ARCH}.deb"

if [ ! -f "$DEB_FILE" ]; then
  echo "::error::$DEB_FILE not found"
  exit 1
fi

# ── Install ────────────────────────────────────────────────────────────────
echo "=== Installing .deb ==="
sudo apt-get update
sudo apt-get install -y iptables
sudo dpkg -i "$DEB_FILE"

# ── Verify Installation ───────────────────────────────────────────────────
echo ""
echo "=== Verifying .deb Installation ==="
ERRORS=0

# Binary installed
if command -v gemacast-pc &>/dev/null; then
  echo "PASS: gemacast-pc is on PATH at $(which gemacast-pc)"
else
  echo "FAIL: gemacast-pc not found on PATH"; ERRORS=$((ERRORS+1))
fi

# The desktop package must not bundle the removed ADB runtime.
PACKAGE_CONTENTS=$(dpkg-deb --contents "$DEB_FILE")
if echo "$PACKAGE_CONTENTS" | grep -Eiq '/(adb(\.exe)?|AdbWinApi\.dll|AdbWinUsbApi\.dll)([[:space:]]|$)'; then
  echo "FAIL: ADB binary found in the .deb package"; ERRORS=$((ERRORS+1))
else
  echo "PASS: no ADB runtime binaries are packaged"
fi
if [ -e /usr/lib/gemacast/adb ]; then
  echo "FAIL: legacy ADB binary was installed"; ERRORS=$((ERRORS+1))
else
  echo "PASS: no ADB runtime binary installed"
fi

# Desktop entry
if [ -f /usr/share/applications/gemacast-pc.desktop ]; then
  echo "PASS: Desktop entry installed"
else
  echo "FAIL: Desktop entry not found"; ERRORS=$((ERRORS+1))
fi

# Icon
if [ -f /usr/share/icons/hicolor/256x256/apps/gemacast-pc.png ]; then
  echo "PASS: Application icon installed"
else
  echo "FAIL: Application icon not found"; ERRORS=$((ERRORS+1))
fi

# firewalld service definition
if [ -f /usr/lib/firewalld/services/gemacast.xml ]; then
  echo "PASS: firewalld service definition installed"
else
  echo "FAIL: firewalld service definition not found"; ERRORS=$((ERRORS+1))
fi

# Direct iptables helper and systemd persistence unit.
if [ -x /usr/libexec/gemacast/iptables.sh ]; then
  echo "PASS: direct iptables helper installed"
else
  echo "FAIL: direct iptables helper missing"; ERRORS=$((ERRORS+1))
fi
if [ -f /usr/lib/systemd/system/gemacast-iptables.service ]; then
  echo "PASS: iptables systemd unit installed"
else
  echo "FAIL: iptables systemd unit missing"; ERRORS=$((ERRORS+1))
fi
if [ -x /var/lib/gemacast/package-state/iptables-helper.sh ]; then
  echo "PASS: protected uninstall helper retained outside package payload"
else
  echo "FAIL: protected uninstall helper missing"; ERRORS=$((ERRORS+1))
fi

STATE_PARENT_OWNER=$(stat -c '%u' /var/lib/gemacast 2>/dev/null || true)
STATE_PARENT_MODE=$(stat -c '%a' /var/lib/gemacast 2>/dev/null || true)
case "$STATE_PARENT_MODE" in
  [0-7][0145][0145])
    if [ "$STATE_PARENT_OWNER" = 0 ]; then
      echo "PASS: package-state parent is root-owned and not group/world writable"
    else
      echo "FAIL: package-state parent is not root-owned"; ERRORS=$((ERRORS+1))
    fi
    ;;
  *)
    echo "FAIL: package-state parent is group/world writable or has unexpected mode ($STATE_PARENT_MODE)"
    ERRORS=$((ERRORS+1))
    ;;
esac

# Confirm the package metadata declares the executable dependency.
if dpkg-deb --field "$DEB_FILE" Depends | grep -q "iptables"; then
  echo "PASS: iptables dependency declared"
else
  echo "FAIL: iptables dependency missing"; ERRORS=$((ERRORS+1))
fi

# Runtime rules may not be changeable in a restricted CI runner; inspect when
# the kernel exposes the dedicated chain, but do not require CAP_NET_ADMIN.
if sudo iptables -w -S GEMACAST 2>/dev/null | grep -q -- "--dport 23555"; then
  echo "PASS: Gemacast iptables chain is active"
else
  echo "SKIP: kernel does not expose the Gemacast iptables chain in this runner"
fi

# Port reservation against ephemeral allocation.
if [ -f /etc/sysctl.d/99-gemacast-ports.conf ]; then
  echo "PASS: sysctl drop-in installed"
else
  echo "FAIL: /etc/sysctl.d/99-gemacast-ports.conf not created"; ERRORS=$((ERRORS+1))
fi

if sysctl -n net.ipv4.ip_local_reserved_ports 2>/dev/null | grep -q "23555-23559"; then
  echo "PASS: 23555-23559 reserved in the running kernel"
else
  echo "FAIL: 23555-23559 not in ip_local_reserved_ports"; ERRORS=$((ERRORS+1))
fi

# Maintainer scripts present in the package (they run during install, so they are
# not left on disk — inspect the .deb's control archive instead).
CTRL_FILES=$(dpkg-deb --ctrl-tarfile "$DEB_FILE" | tar -tf - 2>/dev/null || true)
for script in postinst prerm postrm; do
  if echo "$CTRL_FILES" | grep -qE "(^|/)${script}\$"; then
    echo "PASS: DEBIAN/${script} present in package"
  else
    echo "FAIL: DEBIAN/${script} missing from package"; ERRORS=$((ERRORS+1))
  fi
done

# Maintainer-script ownership guards: the parent of package-state must also
# be root-owned and non-writable by group/others, and systemd enablement may
# only be disabled when the package recorded that it created the link.
check_control_script() {
  local script="$1"
  local pattern="$2"
  if dpkg-deb --ctrl-tarfile "$DEB_FILE" | tar -xOf - "./$script" | grep -F "$pattern" >/dev/null; then
    echo "PASS: packaged $script contains ownership guard '$pattern'"
  else
    echo "FAIL: packaged $script is missing ownership guard '$pattern'"; ERRORS=$((ERRORS+1))
  fi
}
check_control_script postinst "state_parent_is_safe()"
check_control_script postrm "state_parent_is_safe()"
check_control_script prerm "systemd-unit-enabled-owned"

if dpkg-deb --ctrl-tarfile "$DEB_FILE" | tar -xOf - ./postrm | grep -F 'rm -f /etc/systemd/system/multi-user.target.wants/gemacast-iptables.service' >/dev/null; then
  echo "FAIL: postrm unconditionally removes the systemd wants link"
  ERRORS=$((ERRORS+1))
else
  echo "PASS: postrm does not unlink pre-existing systemd enablement"
fi

if grep -Fq 'state_parent_is_safe()' /usr/libexec/gemacast/iptables.sh; then
  echo "PASS: installed firewall helper validates its state parent"
else
  echo "FAIL: installed firewall helper does not validate its state parent"; ERRORS=$((ERRORS+1))
fi

# Smoke test: run with xvfb (provides virtual display for the tray app)
echo ""
echo "Smoke test: starting gemacast-pc under xvfb..."
xvfb-run --auto-servernum gemacast-pc &
PID=$!
sleep 5

if kill -0 $PID 2>/dev/null; then
  echo "PASS: gemacast-pc is running (PID $PID)"
  kill $PID 2>/dev/null || true
  wait $PID 2>/dev/null || true
else
  echo "FAIL: gemacast-pc exited prematurely"; ERRORS=$((ERRORS+1))
fi

if [ $ERRORS -gt 0 ]; then
  echo ""
  echo "=== $ERRORS installation check(s) failed ==="
  exit 1
fi
echo ""
echo "All .deb installation checks passed"

# ── Uninstall ──────────────────────────────────────────────────────────────
echo ""
echo "=== Uninstalling .deb ==="
sudo dpkg -r gemacast-pc

# ── Verify Uninstall ──────────────────────────────────────────────────────
echo ""
echo "=== Verifying .deb Uninstall ==="
ERRORS=0

if command -v gemacast-pc &>/dev/null; then
  echo "FAIL: gemacast-pc still on PATH after uninstall"; ERRORS=$((ERRORS+1))
else
  echo "PASS: gemacast-pc removed from PATH"
fi

if [ -e /usr/lib/gemacast/adb ]; then
  echo "FAIL: legacy ADB binary still exists after uninstall"; ERRORS=$((ERRORS+1))
else
  echo "PASS: no ADB runtime binary remains"
fi

if [ -f /usr/share/applications/gemacast-pc.desktop ]; then
  echo "FAIL: Desktop entry still exists"; ERRORS=$((ERRORS+1))
else
  echo "PASS: Desktop entry removed"
fi

if [ -f /usr/lib/firewalld/services/gemacast.xml ]; then
  echo "FAIL: firewalld service definition still exists"; ERRORS=$((ERRORS+1))
else
  echo "PASS: firewalld service definition removed"
fi

if [ -e /usr/libexec/gemacast/iptables.sh ] || [ -e /usr/lib/systemd/system/gemacast-iptables.service ]; then
  echo "FAIL: iptables helper or systemd unit survived uninstall"; ERRORS=$((ERRORS+1))
else
  echo "PASS: iptables helper and systemd unit removed"
fi
if [ -e /var/lib/gemacast/package-state/iptables-helper.sh ]; then
  echo "FAIL: protected uninstall helper survived removal"; ERRORS=$((ERRORS+1))
else
  echo "PASS: protected uninstall helper cleaned up"
fi

if sudo iptables -w -S GEMACAST >/dev/null 2>&1; then
  echo "FAIL: Gemacast iptables chain survived uninstall"; ERRORS=$((ERRORS+1))
else
  echo "PASS: Gemacast iptables chain removed or unavailable"
fi

if [ -f /etc/sysctl.d/99-gemacast-ports.conf ]; then
  echo "FAIL: sysctl drop-in survived uninstall"; ERRORS=$((ERRORS+1))
else
  echo "PASS: sysctl drop-in removed"
fi

if sysctl -n net.ipv4.ip_local_reserved_ports 2>/dev/null | grep -q "23555-23559"; then
  echo "FAIL: 23555-23559 still reserved in the running kernel"; ERRORS=$((ERRORS+1))
else
  echo "PASS: port reservation cleared"
fi

if [ $ERRORS -gt 0 ]; then
  echo "=== $ERRORS uninstall check(s) failed ==="
  exit 1
fi
echo "All .deb uninstall checks passed"
