#!/bin/sh
# Install and remove Gemacast's dedicated iptables rules.
# firewalld remains the native backend when its daemon is active.
set -eu
umask 077

STATE_PARENT=/var/lib/gemacast
STATE_DIR=$STATE_PARENT/package-state
CHAIN=GEMACAST
INPUT_COMMENT=gemacast-input

state_parent_is_safe() {
    [ -d "$STATE_PARENT" ] && [ ! -L "$STATE_PARENT" ] || return 1
    [ "$(stat -c '%u' "$STATE_PARENT" 2>/dev/null || true)" = 0 ] || return 1
    parent_mode=$(stat -c '%a' "$STATE_PARENT" 2>/dev/null || true)
    case "$parent_mode" in
        [0-7][0145][0145]) return 0 ;;
        *) return 1 ;;
    esac
}

state_is_safe() {
    state_parent_is_safe &&
    [ -d "$STATE_DIR" ] &&
    [ ! -L "$STATE_DIR" ] &&
    [ "$(stat -c '%u' "$STATE_DIR" 2>/dev/null || true)" = 0 ] &&
    [ "$(stat -c '%a' "$STATE_DIR" 2>/dev/null || true)" = 700 ]
}

firewalld_is_active() {
    command -v firewall-cmd >/dev/null 2>&1 &&
    firewall-cmd --state >/dev/null 2>&1
}

start_family() {
    binary=$1
    family=$2
    chain_marker="$STATE_DIR/iptables-$family-chain-owned"
    jump_marker="$STATE_DIR/iptables-$family-jump-owned"

    if ! command -v "$binary" >/dev/null 2>&1; then
        echo "Gemacast: $binary is unavailable; skipping $family firewall rules." >&2
        return 0
    fi

    # Do not bypass an active UFW policy by inserting an earlier INPUT jump.
    # Detect its kernel chains directly; no UFW command is executed.
    if "$binary" -w -S ufw-before-input >/dev/null 2>&1 ||
       "$binary" -w -S ufw-user-input >/dev/null 2>&1; then
        # Remove only our previously recorded chain before handing control
        # back to the separately managed firewall.
        stop_family "$binary" "$family"
        echo "Gemacast: UFW-managed $family rules detected; leaving this firewall untouched." >&2
        return 0
    fi

    # Never adopt or modify a chain that existed before Gemacast recorded
    # ownership. This avoids taking over an administrator's identically named
    # chain.
    if [ ! -f "$chain_marker" ]; then
        if "$binary" -w -S "$CHAIN" >/dev/null 2>&1; then
            echo "Gemacast: existing $binary chain $CHAIN is not owned by this package; leaving it untouched." >&2
            return 0
        fi
        if ! "$binary" -w -N "$CHAIN" >/dev/null 2>&1; then
            echo "Gemacast: could not create $CHAIN with $binary." >&2
            return 0
        fi
        if ! : > "$chain_marker" 2>/dev/null; then
            "$binary" -w -X "$CHAIN" >/dev/null 2>&1 || true
            echo "Gemacast: could not record $CHAIN ownership; rolling back." >&2
            return 0
        fi
    elif ! "$binary" -w -S "$CHAIN" >/dev/null 2>&1; then
        if ! "$binary" -w -N "$CHAIN" >/dev/null 2>&1; then
            echo "Gemacast: could not recreate the previously owned $CHAIN chain." >&2
            return 0
        fi
    fi

    # Each rule has a unique comment so teardown removes only Gemacast's rules.
    if ! "$binary" -w -C "$CHAIN" -p udp --dport 23555 -m comment --comment gemacast-discovery -j ACCEPT >/dev/null 2>&1; then
        "$binary" -w -A "$CHAIN" -p udp --dport 23555 -m comment --comment gemacast-discovery -j ACCEPT >/dev/null 2>&1 || true
    fi
    if ! "$binary" -w -C "$CHAIN" -p udp --dport 23556 -m comment --comment gemacast-audio -j ACCEPT >/dev/null 2>&1; then
        "$binary" -w -A "$CHAIN" -p udp --dport 23556 -m comment --comment gemacast-audio -j ACCEPT >/dev/null 2>&1 || true
    fi
    if ! "$binary" -w -C "$CHAIN" -p tcp --dport 23559 -m comment --comment gemacast-control -j ACCEPT >/dev/null 2>&1; then
        "$binary" -w -A "$CHAIN" -p tcp --dport 23559 -m comment --comment gemacast-control -j ACCEPT >/dev/null 2>&1 || true
    fi

    if ! "$binary" -w -C INPUT -m comment --comment "$INPUT_COMMENT" -j "$CHAIN" >/dev/null 2>&1; then
        if "$binary" -w -A INPUT -m comment --comment "$INPUT_COMMENT" -j "$CHAIN" >/dev/null 2>&1; then
            if ! : > "$jump_marker" 2>/dev/null; then
                "$binary" -w -D INPUT -m comment --comment "$INPUT_COMMENT" -j "$CHAIN" >/dev/null 2>&1 || true
                echo "Gemacast: could not record INPUT jump ownership; rolling back." >&2
            fi
        fi
    fi
}

stop_family() {
    binary=$1
    family=$2
    chain_marker="$STATE_DIR/iptables-$family-chain-owned"
    jump_marker="$STATE_DIR/iptables-$family-jump-owned"

    if ! command -v "$binary" >/dev/null 2>&1; then
        if [ -f "$chain_marker" ] || [ -f "$jump_marker" ]; then
            echo "Gemacast: $binary is unavailable; owned $family rules require manual cleanup." >&2
        fi
        return 0
    fi

    # A recorded chain marker also authorizes cleanup of its uniquely tagged
    # jump. This recovers safely if the process was interrupted between
    # inserting the jump and writing the jump marker.
    if [ -f "$jump_marker" ] || [ -f "$chain_marker" ]; then
        if "$binary" -w -C INPUT -m comment --comment "$INPUT_COMMENT" -j "$CHAIN" >/dev/null 2>&1; then
            if "$binary" -w -D INPUT -m comment --comment "$INPUT_COMMENT" -j "$CHAIN" >/dev/null 2>&1; then
                rm -f "$jump_marker"
            else
                echo "Gemacast: could not remove the owned INPUT jump with $binary; preserving its ownership marker." >&2
                return 0
            fi
        else
            rm -f "$jump_marker"
        fi
    fi

    if [ -f "$chain_marker" ]; then
        if ! "$binary" -w -S "$CHAIN" >/dev/null 2>&1; then
            rm -f "$chain_marker"
            return 0
        fi

        "$binary" -w -D "$CHAIN" -p udp --dport 23555 -m comment --comment gemacast-discovery -j ACCEPT >/dev/null 2>&1 || true
        "$binary" -w -D "$CHAIN" -p udp --dport 23556 -m comment --comment gemacast-audio -j ACCEPT >/dev/null 2>&1 || true
        "$binary" -w -D "$CHAIN" -p tcp --dport 23559 -m comment --comment gemacast-control -j ACCEPT >/dev/null 2>&1 || true

        # If an administrator added other rules or references, -X fails and
        # the chain is retained rather than flushing those unrelated entries.
        if "$binary" -w -X "$CHAIN" >/dev/null 2>&1; then
            rm -f "$chain_marker"
        else
            echo "Gemacast: preserving non-empty $CHAIN chain; it contains rules or references not owned by this package." >&2
        fi
    fi
}

case "${1:-}" in
    start)
        if ! state_is_safe; then
            echo "Gemacast: refusing iptables changes because ownership state is not a secure root-owned directory." >&2
            exit 0
        fi
        if firewalld_is_active; then
            # Clean up only previously recorded Gemacast chains before handing
            # all new firewall management back to firewalld.
            stop_family iptables ipv4
            stop_family ip6tables ipv6
            echo "Gemacast: firewalld is active; using its native Gemacast service instead of direct iptables rules."
            exit 0
        fi
        start_family iptables ipv4
        start_family ip6tables ipv6
        ;;
    stop)
        if ! state_is_safe; then
            exit 0
        fi
        stop_family iptables ipv4
        stop_family ip6tables ipv6
        ;;
    *)
        echo "Usage: $0 {start|stop}" >&2
        exit 2
        ;;
esac

exit 0
