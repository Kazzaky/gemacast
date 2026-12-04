#!/bin/sh
# Gemacast .deb postrm — best-effort firewall and port teardown.
#
# Remove only host configuration that postinst recorded as Gemacast-owned.
# Upgrade scriptlets are deliberately left untouched.
set -e

STATE_DIR=/var/lib/gemacast/package-state
SYSCTL_FILE=/etc/sysctl.d/99-gemacast-ports.conf
SYSCTL_HASH_FILE=$STATE_DIR/sysctl-file.sha256

case "$1" in
    remove|purge|0)
        if [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] &&
           [ "$(stat -c '%u' "$STATE_DIR" 2>/dev/null || true)" = 0 ] &&
           [ "$(stat -c '%a' "$STATE_DIR" 2>/dev/null || true)" = 700 ]; then

            # Remove only firewalld zone entries that postinst recorded.
            # Do not query the service first: the package's service XML may
            # already have been removed by the package manager at postrm time.
            if [ -f "$STATE_DIR/firewalld-zones-owned" ]; then
                if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
                    zones_tmp="$STATE_DIR/firewalld-zones-owned.tmp.$$"
                    : > "$zones_tmp"
                    changed=0
                    while IFS= read -r zone; do
                        case "$zone" in
                            ""|*[!A-Za-z0-9_-]*) continue ;;
                        esac
                        if firewall-cmd --permanent --zone="$zone" --remove-service=gemacast >/dev/null 2>&1; then
                            changed=1
                        else
                            printf '%s\n' "$zone" >> "$zones_tmp"
                        fi
                    done < "$STATE_DIR/firewalld-zones-owned"
                    if [ -s "$zones_tmp" ]; then
                        mv -f "$zones_tmp" "$STATE_DIR/firewalld-zones-owned"
                    else
                        rm -f "$zones_tmp" "$STATE_DIR/firewalld-zones-owned"
                    fi
                    if [ "$changed" -eq 1 ]; then
                        firewall-cmd --reload >/dev/null 2>&1 || true
                    fi
                fi
            fi

            # Delete only UFW rules that postinst successfully created.
            if command -v ufw >/dev/null 2>&1; then
                if [ -f "$STATE_DIR/ufw-udp-owned" ]; then
                    if ufw delete allow 23555,23556/udp >/dev/null 2>&1; then
                        rm -f "$STATE_DIR/ufw-udp-owned"
                    fi
                fi
                if [ -f "$STATE_DIR/ufw-tcp-owned" ]; then
                    if ufw delete allow 23559/tcp >/dev/null 2>&1; then
                        rm -f "$STATE_DIR/ufw-tcp-owned"
                    fi
                fi
            fi

            # Remove the dedicated sysctl drop-in only if its content is still
            # byte-for-byte the version recorded by postinst. Manual edits are
            # preserved. The ambiguous legacy file is never touched.
            if [ -f "$SYSCTL_FILE" ] && [ ! -L "$SYSCTL_FILE" ] &&
               [ -f "$SYSCTL_HASH_FILE" ] && command -v sha256sum >/dev/null 2>&1; then
                expected_hash=$(cat "$SYSCTL_HASH_FILE" 2>/dev/null || true)
                actual_hash=$(sha256sum "$SYSCTL_FILE" 2>/dev/null | awk '{print $1}')
                if [ -n "$expected_hash" ] && [ "$expected_hash" = "$actual_hash" ]; then
                    rm -f "$SYSCTL_FILE"
                else
                    echo "Gemacast: preserving modified $SYSCTL_FILE; remove it manually if no longer needed." >&2
                fi
            fi

            # Undo the runtime reservation only when Gemacast introduced it.
            if [ -f "$STATE_DIR/reserved-range-added" ] &&
               [ ! -f "$STATE_DIR/reserved-range-preexisting" ]; then
                reserved=$(sysctl -n net.ipv4.ip_local_reserved_ports 2>/dev/null || true)
                remaining=$(printf '%s\n' "$reserved" | awk -F, '{
                    for (i = 1; i <= NF; i++) {
                        if ($i != "" && $i != "23555-23559") {
                            if (out != "") out = out ","
                            out = out $i
                        }
                    }
                } END { print out }')
                if [ -n "$remaining" ]; then
                    sysctl -w "net.ipv4.ip_local_reserved_ports=$remaining" >/dev/null 2>&1 || true
                else
                    printf '\n' > /proc/sys/net/ipv4/ip_local_reserved_ports 2>/dev/null || true
                fi
            fi

            rm -f "$STATE_DIR/reserved-range-added" \
                  "$STATE_DIR/reserved-range-preexisting" \
                  "$SYSCTL_HASH_FILE"
            rmdir "$STATE_DIR" 2>/dev/null || true
        fi
        ;;
esac

exit 0
