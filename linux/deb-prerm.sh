#!/bin/sh
# Gemacast .deb prerm / RPM %preun — stop the unit before package files vanish.
#
# RPM calls %preun with $1=0 on final removal and a positive value on upgrade.
# dpkg calls prerm with "remove" on removal and "upgrade" during upgrades.
set -e

case "${1:-}" in
    remove|0)
        if command -v systemctl >/dev/null 2>&1; then
            systemctl disable --now gemacast-iptables.service >/dev/null 2>&1 || true
        fi
        ;;
esac

exit 0
