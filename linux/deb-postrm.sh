#!/bin/sh
# Gemacast .deb postrm — best-effort firewall and port teardown.
#
# Remove only host configuration that postinst recorded as Gemacast-owned.
# Upgrade scriptlets are deliberately left untouched.
set -e

STATE_PARENT=/var/lib/gemacast
STATE_DIR=$STATE_PARENT/package-state
SYSCTL_FILE=/etc/sysctl.d/99-gemacast-ports.conf
SYSCTL_HASH_FILE=$STATE_DIR/sysctl-file.sha256

state_parent_is_safe() {
    [ -d "$STATE_PARENT" ] && [ ! -L "$STATE_PARENT" ] || return 1
    parent_owner=$(stat -c '%u' "$STATE_PARENT" 2>/dev/null || true)
    parent_mode=$(stat -c '%a' "$STATE_PARENT" 2>/dev/null || true)
    [ "$parent_owner" = 0 ] || return 1
    case "$parent_mode" in
        [0-7][0145][0145]) return 0 ;;
        *) return 1 ;;
    esac
}

case "$1" in
    remove|purge|0)
        if state_parent_is_safe &&
           [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] &&
           [ "$(stat -c '%u' "$STATE_DIR" 2>/dev/null || true)" = 0 ] &&
           [ "$(stat -c '%a' "$STATE_DIR" 2>/dev/null || true)" = 700 ]; then

            # Remove only firewalld zone entries that postinst recorded. Package
            # managers may delete /usr/lib/firewalld/services before postrm;
            # temporarily restore our saved definition when firewalld can no
            # longer resolve the service name.
            if [ -f "$STATE_DIR/firewalld-zones-owned" ] &&
               command -v firewall-cmd >/dev/null 2>&1 &&
               firewall-cmd --state >/dev/null 2>&1; then
                temporary_firewalld_service=0
                if ! firewall-cmd --permanent --info-service=gemacast >/dev/null 2>&1; then
                    if [ -f "$STATE_DIR/gemacast-firewalld.xml" ] &&
                       firewall-cmd --permanent --new-service-from-file="$STATE_DIR/gemacast-firewalld.xml" --name=gemacast >/dev/null 2>&1; then
                        temporary_firewalld_service=1
                    fi
                fi

                if firewall-cmd --permanent --info-service=gemacast >/dev/null 2>&1; then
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

                    if [ "$temporary_firewalld_service" -eq 1 ] &&
                       [ ! -f "$STATE_DIR/firewalld-zones-owned" ]; then
                        firewall-cmd --permanent --delete-service=gemacast >/dev/null 2>&1 || true
                    fi

                    if [ "$changed" -eq 1 ]; then
                        firewall-cmd --reload >/dev/null 2>&1 || true
                    fi
                else
                    echo "Gemacast: firewalld service definition is unavailable; recorded zone entries need manual cleanup." >&2
                fi
            fi

            # The package payload is already removed by the time postrm
            # runs. The pre-removal hook stopped the unit while its file was
            # present; refresh systemd state and use the protected helper copy
            # for reliable firewall cleanup.
            if command -v systemctl >/dev/null 2>&1; then
                # The pre-removal hook stops the unit and disables it only
                # when the protected marker proves this package enabled it.
                # Never unlink a systemd wants entry unconditionally: it may
                # have existed before Gemacast was installed.
                if [ -f "$STATE_DIR/systemd-unit-enabled-owned" ] &&
                   [ ! -L "$STATE_DIR/systemd-unit-enabled-owned" ]; then
                    echo "Gemacast: its systemd enablement could not be removed during pre-removal; inspect the multi-user.target.wants entry manually." >&2
                fi
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            iptables_helper="$STATE_DIR/iptables-helper.sh"
            if [ ! -x "$iptables_helper" ]; then
                iptables_helper=/usr/libexec/gemacast/iptables.sh
            fi
            if [ -x "$iptables_helper" ]; then
                "$iptables_helper" stop >/dev/null 2>&1 || true
            fi

            # Do not call UFW during upgrade or removal. Rules written by older
            # releases are outside this version's ownership and need manual
            # cleanup if UFW is still enabled on the host.
            if [ -f "$STATE_DIR/ufw-udp-owned" ] || [ -f "$STATE_DIR/ufw-tcp-owned" ]; then
                echo "Gemacast: legacy UFW rules from an earlier release were not changed; remove them manually if they are still active." >&2
                rm -f "$STATE_DIR/ufw-udp-owned" "$STATE_DIR/ufw-tcp-owned"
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

            # Keep the protected cleanup helper when a recorded iptables
            # chain could not be removed (for example, because an admin added
            # another rule to it). Otherwise no package state is needed.
            if [ ! -f "$STATE_DIR/iptables-ipv4-chain-owned" ] &&
               [ ! -f "$STATE_DIR/iptables-ipv4-jump-owned" ] &&
               [ ! -f "$STATE_DIR/iptables-ipv6-chain-owned" ] &&
               [ ! -f "$STATE_DIR/iptables-ipv6-jump-owned" ]; then
                rm -f "$STATE_DIR/iptables-helper.sh"
            else
                echo "Gemacast: a previously owned iptables chain remains; run /var/lib/gemacast/package-state/iptables-helper.sh stop after resolving the remaining rules." >&2
            fi

            # Retain the saved firewalld definition only while an owned zone
            # entry still needs removal on a later cleanup attempt.
            if [ ! -f "$STATE_DIR/firewalld-zones-owned" ]; then
                rm -f "$STATE_DIR/gemacast-firewalld.xml"
            fi

            rmdir "$STATE_DIR" 2>/dev/null || true
        fi
        ;;
esac

exit 0
