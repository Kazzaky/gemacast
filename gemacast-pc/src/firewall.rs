//! Best-effort Linux firewall diagnostics.
//!
//! The deb/rpm packages open the LAN ports from their maintainer scripts
//! ([linux/deb-postinst.sh](../../linux/deb-postinst.sh)), but the portable
//! **AppImage runs no privileged install step**, so on a default-blocking
//! firewall an AppImage user's phone silently fails to discover or stream and
//! there is nothing on disk to tell them why. This module fills that gap: at
//! startup, on Linux, it inspects the live firewall and — only if it looks like
//! our ports are actually blocked — hands the caller a message naming the exact
//! unblock command, which the tray shows in a dialog.
//!
//! It must not log the message instead. `gemacast-pc` builds with
//! `release_max_level_off` ([Cargo.toml](../Cargo.toml)), so every `tracing::*`
//! call in this crate is compiled out of a release binary — a warning logged here
//! reaches nobody in the builds users actually download.
//!
//! Discovery + streaming need three **inbound** LAN openings: UDP
//! [`Ports::DISCOVERY`], UDP [`Ports::AUDIO_UDP`], TCP [`Ports::CONTROL`]. Both
//! Wi-Fi and USB/RNDIS tethering use the same IP transport and therefore need
//! the same firewall openings on the network interface carrying that traffic.
//!
//! The decision logic is a set of pure functions unit-tested on every platform;
//! only the process-shelling glue is Linux-gated. On uncertainty (daemon
//! present but config unreadable) we deliberately stay **silent** rather than
//! risk a false positive — notably on Fedora Workstation, whose default zone
//! opens `1025-65535` for both protocols, so our ports are already reachable
//! there and must not trigger a warning.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use gemacast_core::network::Ports;

/// Transport protocol of a required port.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Proto {
    Udp,
    Tcp,
}

impl Proto {
    fn as_str(self) -> &'static str {
        match self {
            Proto::Udp => "udp",
            Proto::Tcp => "tcp",
        }
    }
}

/// The inbound-LAN openings required by both Wi-Fi and USB/RNDIS IP transport.
const REQUIRED_PORTS: [(u16, Proto); 3] = [
    (Ports::DISCOVERY, Proto::Udp),
    (Ports::AUDIO_UDP, Proto::Udp),
    (Ports::CONTROL, Proto::Tcp),
];

/// Whether firewalld's `--list-ports` output covers `port`/`proto`, honoring
/// range entries (e.g. Fedora Workstation's `1025-65535/tcp`) as well as exact
/// single-port entries. Tokens are `PORT/proto` or `START-END/proto`.
fn firewalld_ports_cover(list_ports: &str, port: u16, proto: Proto) -> bool {
    list_ports.split_whitespace().any(|tok| {
        let Some((range, tok_proto)) = tok.split_once('/') else {
            return false;
        };
        if tok_proto != proto.as_str() {
            return false;
        }
        match range.split_once('-') {
            Some((start, end)) => match (start.parse::<u16>(), end.parse::<u16>()) {
                (Ok(start), Ok(end)) => (start..=end).contains(&port),
                _ => false,
            },
            None => range.parse::<u16>() == Ok(port),
        }
    })
}

/// Whether an active firewalld blocks us, given its active/default zone's
/// `--list-services` and `--list-ports` output. Our packaged `gemacast` service
/// opens exactly the ports we need, so its presence is an immediate pass;
/// otherwise every required port must be individually (or range-) covered.
fn firewalld_blocks(list_services: &str, list_ports: &str) -> bool {
    if list_services.split_whitespace().any(|s| s == "gemacast") {
        return false;
    }
    REQUIRED_PORTS
        .iter()
        .any(|&(port, proto)| !firewalld_ports_cover(list_ports, port, proto))
}

/// Whether a filter-table rule accepts one of Gemacast's inbound ports.
fn iptables_rule_accepts(rules: &str, chain: &str, port: u16, proto: Proto) -> bool {
    rules.lines().any(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() < 3 || fields[0] != "-A" || fields[1] != chain {
            return false;
        }
        let has_proto = fields
            .windows(2)
            .any(|pair| pair[0] == "-p" && pair[1] == proto.as_str());
        let has_port = fields
            .windows(2)
            .any(|pair| pair[0] == "--dport" && pair[1].parse::<u16>() == Ok(port));
        let accepts = fields
            .windows(2)
            .any(|pair| pair[0] == "-j" && pair[1] == "ACCEPT");
        has_proto && has_port && accepts
    })
}

/// Whether a simple iptables rule can match this destination port.
/// Unknown match extensions are skipped rather than treated as broad accepts.
fn input_rule_matches_port(fields: &[&str], port: u16, proto: Proto) -> bool {
    let mut index = 2;
    while index < fields.len() {
        match fields[index] {
            "-p" => {
                let Some(value) = fields.get(index + 1) else {
                    return false;
                };
                if *value != proto.as_str() {
                    return false;
                }
                index += 2;
            }
            "--dport" => {
                let Some(value) = fields.get(index + 1) else {
                    return false;
                };
                let matches = match value.split_once(':') {
                    Some((start, end)) => match (start.parse::<u16>(), end.parse::<u16>()) {
                        (Ok(start), Ok(end)) => (start..=end).contains(&port),
                        _ => false,
                    },
                    None => value.parse::<u16>() == Ok(port),
                };
                if !matches {
                    return false;
                }
                index += 2;
            }
            "-m" => {
                let Some(module) = fields.get(index + 1) else {
                    return false;
                };
                if !matches!(*module, "tcp" | "udp" | "comment") {
                    return false;
                }
                index += 2;
            }
            "--comment" | "-j" => {
                if fields.get(index + 1).is_none() {
                    return false;
                }
                index += 2;
            }
            _ => return false,
        }
    }
    true
}

/// Check INPUT rules in order so an earlier explicit DROP/REJECT is not
/// bypassed by a later Gemacast ACCEPT. Unknown rules are not assumed to allow.
fn iptables_input_allows(rules: &str, port: u16, proto: Proto) -> bool {
    let mut default_accept = false;

    for line in rules.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() >= 3 && fields[0] == "-P" && fields[1] == "INPUT" {
            default_accept = fields[2] == "ACCEPT";
            continue;
        }

        if fields.len() < 4 || fields[0] != "-A" || fields[1] != "INPUT" {
            continue;
        }
        let Some(target_index) = fields.iter().position(|field| *field == "-j") else {
            continue;
        };
        let Some(target) = fields.get(target_index + 1) else {
            continue;
        };
        if !input_rule_matches_port(&fields[..], port, proto) {
            continue;
        }

        match *target {
            "ACCEPT" => return true,
            "DROP" | "REJECT" => return false,
            "GEMACAST" if iptables_rule_accepts(rules, "GEMACAST", port, proto) => {
                return true;
            }
            "GEMACAST" => {
                // A non-matching Gemacast chain returns to the next INPUT rule.
            }
            _ => {}
        }
    }

    default_accept
}

/// Whether iptables has an accepting path for every required inbound port.
/// Understands rule order, direct INPUT rules, and Gemacast's dedicated chain.
fn iptables_blocks(rules: &str) -> bool {
    // Do not suggest bypassing a separate firewall manager's policy.
    if rules
        .lines()
        .any(|line| line.trim() == "-N ufw-before-input" || line.trim() == "-N ufw-user-input")
    {
        return false;
    }

    REQUIRED_PORTS
        .iter()
        .any(|&(port, proto)| !iptables_input_allows(rules, port, proto))
}

/// Decide whether to warn, and with what text.
///
/// If firewalld is active, it is authoritative and its native service/port
/// configuration is inspected. Otherwise, readable iptables rules are checked.
/// The command-line inspection may require elevated privileges; on permission
/// errors the caller stays silent rather than guessing.
fn firewall_advice(
    firewalld: Option<(&str, &str)>,
    iptables_v4: Option<&str>,
    iptables_v6: Option<&str>,
) -> Option<String> {
    let firewalld_blocking = firewalld.is_some_and(|(svc, ports)| firewalld_blocks(svc, ports));
    let iptables_v4_blocking = firewalld.is_none() && iptables_v4.is_some_and(iptables_blocks);
    let iptables_v6_blocking = firewalld.is_none() && iptables_v6.is_some_and(iptables_blocks);

    if !firewalld_blocking && !iptables_v4_blocking && !iptables_v6_blocking {
        return None;
    }

    let disc = Ports::DISCOVERY;
    let audio = Ports::AUDIO_UDP;
    let ctrl = Ports::CONTROL;

    let mut msg = String::from(
        "This PC's firewall looks like it is blocking Gemacast. Your phone may not find \
         this PC, or may connect but play no audio.\n\nOpen the ports by running:",
    );
    if firewalld_blocking {
        msg.push_str(&format!(
            "\n\nfirewalld:\nsudo firewall-cmd --permanent --add-port={disc}/udp \
             --add-port={audio}/udp --add-port={ctrl}/tcp && sudo firewall-cmd --reload"
        ));
    }
    if iptables_v4_blocking {
        msg.push_str(&format!(
            "\n\niptables (IPv4):\nsudo iptables -A INPUT -p udp --dport {disc} -j ACCEPT\n\
             sudo iptables -A INPUT -p udp --dport {audio} -j ACCEPT\n\
             sudo iptables -A INPUT -p tcp --dport {ctrl} -j ACCEPT"
        ));
    }
    if iptables_v6_blocking {
        msg.push_str(&format!(
            "\n\nip6tables (IPv6):\nsudo ip6tables -A INPUT -p udp --dport {disc} -j ACCEPT\n\
             sudo ip6tables -A INPUT -p udp --dport {audio} -j ACCEPT\n\
             sudo ip6tables -A INPUT -p tcp --dport {ctrl} -j ACCEPT"
        ));
    }
    msg.push_str(
        "\n\nDirect iptables commands are runtime rules and may need a separate persistence setup.\n\
         USB tethering uses the same IP ports, so its network interface must be allowed too.",
    );

    Some(msg)
}

/// Inspect the live Linux firewall and, if it looks like our LAN ports are
/// blocked, return a message naming the exact unblock command.
///
/// Never fails and never blocks meaningfully: each probe is a short-lived
/// read-only command, and any error (missing binary, permission denied, daemon
/// down) is treated as "cannot tell → stay silent". Called once, at engine
/// startup; the caller decides how to show the result.
#[cfg(target_os = "linux")]
pub fn firewall_warning() -> Option<String> {
    let firewalld = query_firewalld();
    let (iptables_v4, iptables_v6) = if firewalld.is_none() {
        (query_iptables("iptables"), query_iptables("ip6tables"))
    } else {
        (None, None)
    };
    firewall_advice(
        firewalld.as_ref().map(|(s, p)| (s.as_str(), p.as_str())),
        iptables_v4.as_deref(),
        iptables_v6.as_deref(),
    )
}

/// Run a read-only command, returning its stdout only on a clean (exit-0) run.
/// A missing binary, non-zero exit, or spawn failure all yield `None`.
#[cfg(target_os = "linux")]
fn run_ok(program: &str, args: &[&str]) -> Option<String> {
    let output = gemacast_core::process::quiet_command(program)
        .args(args)
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Query firewalld's active/default-zone config. `None` = not running or config
/// unreadable, which the caller treats as non-blocking.
#[cfg(target_os = "linux")]
fn query_firewalld() -> Option<(String, String)> {
    run_ok("firewall-cmd", &["--state"])?;
    let services = run_ok("firewall-cmd", &["--list-services"])?;
    let ports = run_ok("firewall-cmd", &["--list-ports"])?;
    Some((services, ports))
}

/// Query one iptables family. Listing the whole filter table is read-only but
/// often requires CAP_NET_ADMIN; permission failures intentionally yield None.
#[cfg(target_os = "linux")]
fn query_iptables(program: &str) -> Option<String> {
    run_ok(program, &["-w", "-t", "filter", "-S"])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn disc() -> String {
        Ports::DISCOVERY.to_string()
    }
    fn audio() -> String {
        Ports::AUDIO_UDP.to_string()
    }
    fn ctrl() -> String {
        Ports::CONTROL.to_string()
    }

    mod firewalld_ports_cover {
        use super::*;

        #[test]
        fn matches_an_exact_single_port_entry() {
            let ports = format!("{}/tcp", Ports::CONTROL);
            assert!(firewalld_ports_cover(&ports, Ports::CONTROL, Proto::Tcp));
        }

        #[test]
        fn matches_a_port_inside_a_range_entry() {
            let ports = "1025-65535/udp 1025-65535/tcp";
            assert!(firewalld_ports_cover(ports, Ports::CONTROL, Proto::Tcp));
            assert!(firewalld_ports_cover(ports, Ports::DISCOVERY, Proto::Udp));
        }

        #[test]
        fn rejects_a_matching_port_on_the_wrong_protocol() {
            let ports = format!("{}/tcp", Ports::DISCOVERY);
            assert!(!firewalld_ports_cover(&ports, Ports::DISCOVERY, Proto::Udp));
        }

        #[test]
        fn rejects_a_port_outside_every_range() {
            assert!(!firewalld_ports_cover(
                "1-1024/tcp 22/tcp",
                Ports::CONTROL,
                Proto::Tcp
            ));
        }

        #[test]
        fn ignores_malformed_tokens() {
            assert!(!firewalld_ports_cover(
                "garbage no-slash /tcp abc-def/tcp",
                Ports::CONTROL,
                Proto::Tcp
            ));
        }
    }

    mod firewalld_blocks {
        use super::*;

        #[test]
        fn passes_when_our_service_is_present() {
            assert!(!firewalld_blocks("ssh gemacast dhcpv6-client", ""));
        }

        #[test]
        fn passes_on_a_fedora_workstation_style_open_zone() {
            assert!(!firewalld_blocks(
                "dhcpv6-client ssh",
                "1025-65535/udp 1025-65535/tcp"
            ));
        }

        #[test]
        fn passes_when_every_required_port_is_listed_individually() {
            let ports = format!(
                "{}/udp {}/udp {}/tcp",
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            );
            assert!(!firewalld_blocks("ssh", &ports));
        }

        #[test]
        fn blocks_on_a_restrictive_zone_with_none_of_our_ports() {
            assert!(firewalld_blocks("dhcpv6-client ssh", ""));
        }

        #[test]
        fn blocks_when_only_some_required_ports_are_open() {
            let ports = format!("{}/tcp", Ports::CONTROL);
            assert!(firewalld_blocks("ssh", &ports));
        }
    }

    mod iptables_blocks {
        use super::*;

        fn direct_rules() -> String {
            format!(
                "-P INPUT DROP\n-A INPUT -p udp -m udp --dport {} -j ACCEPT\n-A INPUT -p udp -m udp --dport {} -j ACCEPT\n-A INPUT -p tcp -m tcp --dport {} -j ACCEPT\n",
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            )
        }

        fn gemacast_chain_rules() -> String {
            format!(
                "-P INPUT DROP\n-A INPUT -m comment --comment gemacast-input -j GEMACAST\n-N GEMACAST\n-A GEMACAST -p udp -m udp --dport {} -m comment --comment gemacast-discovery -j ACCEPT\n-A GEMACAST -p udp -m udp --dport {} -m comment --comment gemacast-audio -j ACCEPT\n-A GEMACAST -p tcp -m tcp --dport {} -m comment --comment gemacast-control -j ACCEPT\n",
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            )
        }

        #[test]
        fn passes_when_every_port_is_allowed_directly() {
            assert!(!iptables_blocks(&direct_rules()));
        }

        #[test]
        fn passes_when_input_jumps_to_the_owned_gemacast_chain() {
            assert!(!iptables_blocks(&gemacast_chain_rules()));
        }

        #[test]
        fn stays_silent_when_ufw_manages_the_kernel_chains() {
            assert!(!iptables_blocks("-P INPUT DROP\n-N ufw-before-input\n"));
        }

        #[test]
        fn treats_accept_default_policy_as_unblocked() {
            assert!(!iptables_blocks("-P INPUT ACCEPT\n"));
        }

        #[test]
        fn blocks_when_a_required_port_is_missing() {
            let rules = format!(
                "-P INPUT DROP\n-A INPUT -p udp --dport {} -j ACCEPT\n",
                Ports::DISCOVERY
            );
            assert!(iptables_blocks(&rules));
        }

        #[test]
        fn does_not_accept_a_port_opened_for_the_wrong_protocol() {
            let rules = format!(
                "-P INPUT DROP\n-A INPUT -p tcp --dport {} -j ACCEPT\n",
                Ports::DISCOVERY
            );
            assert!(iptables_blocks(&rules));
        }

        #[test]
        fn does_not_trust_a_gemacast_chain_without_an_input_jump() {
            let rules = gemacast_chain_rules().replace(
                "-A INPUT -m comment --comment gemacast-input -j GEMACAST\n",
                "",
            );
            assert!(iptables_blocks(&rules));
        }

        #[test]
        fn preserves_an_earlier_unconditional_drop() {
            let rules = format!(
                "-P INPUT DROP\n-A INPUT -j DROP\n-A INPUT -m comment --comment gemacast-input -j GEMACAST\n-N GEMACAST\n-A GEMACAST -p udp --dport {} -j ACCEPT\n-A GEMACAST -p udp --dport {} -j ACCEPT\n-A GEMACAST -p tcp --dport {} -j ACCEPT\n",
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            );
            assert!(iptables_blocks(&rules));
        }

        #[test]
        fn preserves_an_earlier_port_specific_drop() {
            let rules = format!(
                "-P INPUT DROP\n-A INPUT -p udp --dport {} -j DROP\n-A INPUT -m comment --comment gemacast-input -j GEMACAST\n-N GEMACAST\n-A GEMACAST -p udp --dport {} -j ACCEPT\n-A GEMACAST -p udp --dport {} -j ACCEPT\n-A GEMACAST -p tcp --dport {} -j ACCEPT\n",
                Ports::DISCOVERY,
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            );
            assert!(iptables_blocks(&rules));
        }
    }

    mod firewall_advice {
        use super::*;

        #[test]
        fn stays_silent_when_firewall_cannot_be_inspected() {
            assert!(firewall_advice(None, None, None).is_none());
        }

        #[test]
        fn stays_silent_when_firewalld_allows_all_required_ports() {
            let ports = format!(
                "{}/udp {}/udp {}/tcp",
                Ports::DISCOVERY,
                Ports::AUDIO_UDP,
                Ports::CONTROL
            );
            assert!(firewall_advice(Some(("gemacast", &ports)), None, None).is_none());
        }

        #[test]
        fn warns_with_the_firewalld_fix_when_firewalld_blocks() {
            let msg = firewall_advice(Some(("ssh", "")), None, None).expect("should warn");
            assert!(msg.contains("firewall-cmd --permanent"));
            assert!(msg.contains(&disc()));
            assert!(msg.contains(&audio()));
            assert!(msg.contains(&ctrl()));
            assert!(msg.contains("USB"));
        }

        #[test]
        fn warns_with_the_ipv4_iptables_fix_when_iptables_blocks() {
            let msg = firewall_advice(None, Some("-P INPUT DROP\n"), None).unwrap();
            assert!(msg.contains("sudo iptables -A INPUT"));
            assert!(!msg.contains("ufw"));
        }

        #[test]
        fn warns_with_the_ipv6_iptables_fix_when_ip6tables_blocks() {
            let msg = firewall_advice(None, None, Some("-P INPUT DROP\n")).unwrap();
            assert!(msg.contains("sudo ip6tables -A INPUT"));
        }

        #[test]
        fn active_firewalld_remains_authoritative() {
            let msg = firewall_advice(Some(("ssh", "")), Some("-P INPUT ACCEPT\n"), None).unwrap();
            assert!(msg.contains("firewall-cmd"));
            assert!(!msg.contains("iptables -A INPUT"));
        }

        #[test]
        fn formats_commands_on_separate_unindented_lines() {
            let msg = firewall_advice(None, Some("-P INPUT DROP\n"), None).unwrap();
            assert!(!msg.lines().any(|line| line.starts_with(' ')));
            assert!(
                msg.lines()
                    .any(|line| line.starts_with("sudo iptables -A INPUT"))
            );
        }
    }
}
