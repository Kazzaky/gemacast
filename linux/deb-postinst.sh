#!/bin/sh
# Gemacast .deb postinst — best-effort firewall and port configuration.
#
# Host settings are changed only when their ownership can be recorded. A
# firewall or sysctl failure must never fail package installation.
set -e
umask 077

STATE_PARENT=/var/lib/gemacast
STATE_DIR=$STATE_PARENT/package-state
SYSCTL_FILE=/etc/sysctl.d/99-gemacast-ports.conf
SYSCTL_HASH_FILE=$STATE_DIR/sysctl-file.sha256
SYSCTL_MARKER='# Managed by Gemacast package scripts; do not edit.'
STATE_READY=0

# Ownership markers must live below a root-owned parent that cannot be
# renamed or replaced by an unprivileged user. Checking only package-state
# itself is insufficient: write access to its parent permits replacing it.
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

if [ ! -L "$STATE_PARENT" ]; then
    if [ -d "$STATE_PARENT" ] || mkdir -p "$STATE_PARENT" 2>/dev/null; then
        if state_parent_is_safe && [ ! -L "$STATE_DIR" ]; then
            if [ ! -e "$STATE_DIR" ]; then
                mkdir -m 700 "$STATE_DIR" 2>/dev/null || true
            fi
            if [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ]; then
                state_owner=$(stat -c '%u' "$STATE_DIR" 2>/dev/null || true)
                state_mode=$(stat -c '%a' "$STATE_DIR" 2>/dev/null || true)
                if [ "$state_owner" = 0 ] && [ "$state_mode" = 700 ]; then
                    STATE_READY=1
                fi
            fi
        fi
    fi
fi

case "$1" in
    configure|1|2)
        if [ "$STATE_READY" -eq 1 ]; then
            # Keep a root-only copy outside the package payload. dpkg/rpm may
            # remove /usr/libexec files before postrm runs, but this copy lets
            # the final removal script clean up only the rules we own.
            packaged_iptables_helper=/usr/libexec/gemacast/iptables.sh
            if [ -x "$packaged_iptables_helper" ]; then
                if cp "$packaged_iptables_helper" "$STATE_DIR/iptables-helper.sh" 2>/dev/null &&
                   chmod 700 "$STATE_DIR/iptables-helper.sh" 2>/dev/null; then
                    :
                else
                    rm -f "$STATE_DIR/iptables-helper.sh"
                    echo "Gemacast: could not preserve the firewall cleanup helper; direct iptables rules may need manual cleanup on removal." >&2
                fi
            fi

            # Keep a root-only copy so postrm can re-register the service
            # definition if package removal deletes /usr/lib/firewalld first.
            firewalld_service=/usr/lib/firewalld/services/gemacast.xml
            if [ -f "$firewalld_service" ] && [ ! -L "$firewalld_service" ]; then
                if cp "$firewalld_service" "$STATE_DIR/gemacast-firewalld.xml" 2>/dev/null &&
                   chmod 600 "$STATE_DIR/gemacast-firewalld.xml" 2>/dev/null; then
                    :
                else
                    rm -f "$STATE_DIR/gemacast-firewalld.xml"
                    echo "Gemacast: could not preserve the firewalld service definition for uninstall." >&2
                fi
            fi

            # Add the service only to the current default zone and remember
            # that exact zone only when Gemacast successfully adds the entry.
            if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
                zone=$(firewall-cmd --get-default-zone 2>/dev/null || true)
                case "$zone" in
                    ""|*[!A-Za-z0-9_-]*) ;;
                    *)
                        if ! firewall-cmd --permanent --zone="$zone" --query-service=gemacast >/dev/null 2>&1; then
                            if firewall-cmd --permanent --zone="$zone" --add-service=gemacast >/dev/null 2>&1; then
                                if ! grep -Fqx "$zone" "$STATE_DIR/firewalld-zones-owned" 2>/dev/null; then
                                    if ! printf '%s\n' "$zone" >> "$STATE_DIR/firewalld-zones-owned" 2>/dev/null; then
                                        firewall-cmd --permanent --zone="$zone" --remove-service=gemacast >/dev/null 2>&1 || true
                                    fi
                                fi
                            fi
                        fi
                        firewall-cmd --reload >/dev/null 2>&1 || true
                        ;;
                esac
            fi

            # Rules created by older releases through UFW are deliberately
            # not modified here. The current package no longer manages UFW.
            if [ -f "$STATE_DIR/ufw-udp-owned" ] || [ -f "$STATE_DIR/ufw-tcp-owned" ]; then
                echo "Gemacast: legacy UFW rules from an earlier release may remain; this release does not manage UFW." >&2
            fi

            # Use firewalld when its daemon is active; otherwise install the
            # package-owned iptables chain and persist it with systemd.
            iptables_helper=/usr/libexec/gemacast/iptables.sh
            if [ -x "$iptables_helper" ]; then
                if command -v systemctl >/dev/null 2>&1; then
                    systemctl daemon-reload >/dev/null 2>&1 || true

                    # Remember whether enablement already existed. Uninstall
                    # may disable only the symlink this package created.
                    unit_link=/etc/systemd/system/multi-user.target.wants/gemacast-iptables.service
                    unit_enabled_before=0
                    if [ -f "$STATE_DIR/systemd-unit-enabled-owned" ] ||
                       systemctl is-enabled --quiet gemacast-iptables.service 2>/dev/null ||
                       [ -e "$unit_link" ] || [ -L "$unit_link" ]; then
                        unit_enabled_before=1
                    fi

                    if systemctl enable gemacast-iptables.service >/dev/null 2>&1; then
                        if [ "$unit_enabled_before" -eq 0 ]; then
                            if ! : > "$STATE_DIR/systemd-unit-enabled-owned" 2>/dev/null; then
                                systemctl disable gemacast-iptables.service >/dev/null 2>&1 || true
                                echo "Gemacast: could not record systemd enablement ownership; rolled back the enablement." >&2
                            fi
                        fi
                        if ! systemctl restart gemacast-iptables.service >/dev/null 2>&1; then
                            "$iptables_helper" start >/dev/null 2>&1 || true
                        fi
                    else
                        "$iptables_helper" start >/dev/null 2>&1 || true
                    fi
                else
                    "$iptables_helper" start >/dev/null 2>&1 || true
                    echo "Gemacast: systemd is unavailable; direct iptables rules may not survive reboot." >&2
                fi
            else
                echo "Gemacast: iptables helper is missing; firewall rules were not installed." >&2
            fi

            # Reserve the port block at runtime and in a dedicated sysctl
            # drop-in. Never overwrite an unowned file at this path or the
            # legacy /etc/sysctl.d/99-gemacast.conf path.
            reserved=$(sysctl -n net.ipv4.ip_local_reserved_ports 2>/dev/null || true)
            reservation_overlap=$(printf '%s\n' "$reserved" | awk -F, '{
                for (i = 1; i <= NF; i++) {
                    if ($i == "") continue
                    parts = split($i, bounds, "-")
                    lower = bounds[1] + 0
                    upper = lower
                    if (parts > 1) upper = bounds[2] + 0
                    if (lower <= 23559 && upper >= 23555) overlap = 1
                }
            } END { print overlap + 0 }')

            # Treat any pre-existing overlap as administrator-owned. Avoid
            # adding a duplicate/overlapping range that could later be removed
            # together with an administrator's partial reservation.
            if [ ! -f "$STATE_DIR/reserved-range-added" ] &&
               [ ! -f "$STATE_DIR/reserved-range-preexisting" ]; then
                if [ "$reservation_overlap" = 1 ]; then
                    : > "$STATE_DIR/reserved-range-preexisting" 2>/dev/null || true
                else
                    : > "$STATE_DIR/reserved-range-added" 2>/dev/null || true
                fi
            fi

            reservation_managed=0
            if [ -f "$STATE_DIR/reserved-range-added" ]; then
                case ",${reserved}," in
                    *",23555-23559,"*)
                        reservation_managed=1
                        ;;
                    *)
                        if [ "$reservation_overlap" = 0 ]; then
                            reserved="${reserved:+${reserved},}23555-23559"
                            reservation_managed=1
                        else
                            echo "Gemacast: an administrator reservation overlaps ports 23555-23559; leaving it unchanged." >&2
                        fi
                        ;;
                esac
            elif [ "$reservation_overlap" = 1 ]; then
                echo "Gemacast: an existing reservation overlaps ports 23555-23559; leaving it unchanged." >&2
            fi

            if [ "$reservation_managed" -eq 1 ]; then
                # A previously managed file is replaceable only if its current
                # SHA-256 still matches the value recorded by the prior install.
                sysctl_file_owned=0
                if [ ! -e "$SYSCTL_FILE" ] && [ ! -L "$SYSCTL_FILE" ]; then
                    sysctl_file_owned=1
                elif [ -f "$SYSCTL_FILE" ] && [ ! -L "$SYSCTL_FILE" ] &&
                     [ -f "$SYSCTL_HASH_FILE" ] && command -v sha256sum >/dev/null 2>&1; then
                    expected_hash=$(cat "$SYSCTL_HASH_FILE" 2>/dev/null || true)
                    actual_hash=$(sha256sum "$SYSCTL_FILE" 2>/dev/null | awk '{print $1}')
                    if [ -n "$expected_hash" ] && [ "$expected_hash" = "$actual_hash" ]; then
                        sysctl_file_owned=1
                    fi
                fi

                if [ "$sysctl_file_owned" -eq 1 ] && command -v sha256sum >/dev/null 2>&1; then
                    mkdir -p /etc/sysctl.d 2>/dev/null || true
                    sysctl_tmp=$(mktemp "${SYSCTL_FILE}.tmp.XXXXXX" 2>/dev/null || true)
                    if [ -n "$sysctl_tmp" ] &&
                       {
                           printf '%s\n' "$SYSCTL_MARKER"
                           printf 'net.ipv4.ip_local_reserved_ports = %s\n' "$reserved"
                       } > "$sysctl_tmp" 2>/dev/null &&
                       chmod 644 "$sysctl_tmp" 2>/dev/null &&
                       mv -f "$sysctl_tmp" "$SYSCTL_FILE" 2>/dev/null; then
                        new_hash=$(sha256sum "$SYSCTL_FILE" 2>/dev/null | awk '{print $1}')
                        if [ -n "$new_hash" ]; then
                            hash_tmp=$(mktemp "${STATE_DIR}/sysctl-hash.XXXXXX" 2>/dev/null || true)
                            if [ -n "$hash_tmp" ] &&
                               printf '%s\n' "$new_hash" > "$hash_tmp" 2>/dev/null &&
                               mv -f "$hash_tmp" "$SYSCTL_HASH_FILE" 2>/dev/null; then
                                :
                            else
                                [ -z "$hash_tmp" ] || rm -f "$hash_tmp"
                                echo "Gemacast: could not record sysctl file ownership; the file will be preserved on removal." >&2
                            fi
                        else
                            rm -f "$SYSCTL_FILE" 2>/dev/null || true
                        fi
                    else
                        [ -z "$sysctl_tmp" ] || rm -f "$sysctl_tmp"
                        echo "Gemacast: persistent port reservation could not be written." >&2
                    fi
                else
                    echo "Gemacast: leaving existing $SYSCTL_FILE untouched; it is not verifiably Gemacast-owned." >&2
                fi

                sysctl -w "net.ipv4.ip_local_reserved_ports=$reserved" >/dev/null 2>&1 || true
            fi
        else
            echo "Gemacast: host firewall and port settings not changed because secure ownership state could not be stored." >&2
        fi
        ;;
esac

exit 0
