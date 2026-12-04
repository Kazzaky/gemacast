#!/bin/sh
# Gemacast .deb prerm / RPM %preun — stop the unit before package files vanish.
#
# RPM calls %preun with $1=0 on final removal and a positive value on upgrade.
# dpkg calls prerm with "remove" on removal and "upgrade" during upgrades.
set -e

STATE_PARENT=/var/lib/gemacast
STATE_DIR=$STATE_PARENT/package-state
UNIT_ENABLE_MARKER=$STATE_DIR/systemd-unit-enabled-owned

package_state_is_safe() {
    [ -d "$STATE_PARENT" ] && [ ! -L "$STATE_PARENT" ] || return 1
    [ "$(stat -c '%u' "$STATE_PARENT" 2>/dev/null || true)" = 0 ] || return 1
    parent_mode=$(stat -c '%a' "$STATE_PARENT" 2>/dev/null || true)
    case "$parent_mode" in
        [0-7][0145][0145]) ;;
        *) return 1 ;;
    esac
    [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] &&
    [ "$(stat -c '%u' "$STATE_DIR" 2>/dev/null || true)" = 0 ] &&
    [ "$(stat -c '%a' "$STATE_DIR" 2>/dev/null || true)" = 700 ]
}

case "${1:-}" in
    remove|0)
        if command -v systemctl >/dev/null 2>&1; then
            # Stop the package service on removal, but preserve enablement
            # that pre-dated Gemacast. Disable only when our protected marker
            # proves this package created the systemd wants symlink.
            systemctl stop gemacast-iptables.service >/dev/null 2>&1 || true
            if package_state_is_safe &&
               [ -f "$UNIT_ENABLE_MARKER" ] && [ ! -L "$UNIT_ENABLE_MARKER" ]; then
                if systemctl disable gemacast-iptables.service >/dev/null 2>&1; then
                    rm -f "$UNIT_ENABLE_MARKER"
                else
                    echo "Gemacast: could not disable its systemd unit; ownership marker retained for manual cleanup." >&2
                fi
            fi
        fi
        ;;
esac

exit 0
