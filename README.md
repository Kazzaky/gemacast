> [!IMPORTANT]
> **Personal fork — not intended for use by others**
>
> This repository is a personal fork of Gemacast, maintained solely for the owner's own use. It is not an official Gemacast project and is not intended, maintained, or supported for use by others. Changes may be experimental, incomplete, or incompatible with upstream releases. No guarantees of reliability, security, or support are provided.
>
> This notice does not modify the repository's existing license.
>
<div align="center">

# <img src="assets/logo_transparent.svg" height="56" alt="Gemacast logo" valign="middle" /> Gemacast

[![Release](https://img.shields.io/github/v/release/Kazzaky/gemacast?label=release)](https://github.com/Kazzaky/gemacast/releases/latest)
[![License](https://img.shields.io/github/license/Kazzaky/gemacast)](LICENSE)

PC-to-Android audio streaming over Wi-Fi or USB tethering.

[Download](https://github.com/Kazzaky/gemacast/releases/latest) ·
[Architecture](ARCHITECTURE.md) · [Contributing](CONTRIBUTING.md) ·
[Changelog](CHANGELOG.md)

</div>

The desktop tray application captures system or per-application audio. Each
connected phone has independent source, bitrate, and playback-buffer settings.
Phones selecting the same source share capture, with separate encoders.

## Platforms

| Platform | Audio implementation |
| --- | --- |
| Windows | WASAPI desktop and per-process capture; cpal desktop fallback |
| Linux | PipeWire desktop and per-process capture; cpal desktop fallback |
| macOS 13+ | ScreenCaptureKit desktop and per-process capture; cpal desktop fallback |
| macOS 11–12 | cpal desktop capture; no per-process capture |
| Android 8.0+ (API 26) | Native playback through Oboe |

The macOS cpal path requires system audio routed to a capture device.
ScreenCaptureKit requires Screen Recording permission. iOS is not implemented.

## Installation

Packages are available on the [release page](https://github.com/Kazzaky/gemacast/releases/latest).

| Platform | Package |
| --- | --- |
| Windows | `.msi` installer or `.zip` archive |
| Linux | `.deb`, `.rpm`, `.AppImage`, or `.tar.xz` |
| macOS | `.dmg` |
| Android ARM64 | `gemacast-mobile.apk` |
| Android, multiple architectures | `gemacast-mobile-universal.apk` |

Linux package installation:

```bash
sudo apt install ./gemacast-pc_*.deb       # Debian / Ubuntu
sudo dnf install ./gemacast-pc-*.rpm      # Fedora
```

Linux archives require GTK3 and AppIndicator runtime libraries for the tray.
The Windows MSI installs firewall exceptions. Linux package scripts attempt
firewall configuration; portable archives and AppImages do not.

The macOS application is unsigned and unnotarized. To remove quarantine after
copying it into Applications:

```bash
xattr -d com.apple.quarantine /Applications/Gemacast.app
```

## Connection

1. Start the PC tray application and the Android application.
2. Configure a connection mode from the table below and select the PC on the phone.
3. During initial pairing, compare the six-digit code on both devices and approve.
4. Select desktop or application audio and start playback.

| Mode | Setup | Transport |
| --- | --- | --- |
| Wi-Fi | Connect both devices to the same reachable LAN | Encrypted/authenticated UDP audio; HTTPS/WSS control |
| USB tethering | Connect USB and enable Android USB tethering | Same encrypted UDP audio and HTTPS/WSS control as Wi-Fi |

LAN discovery can be blocked by client isolation, guest networks, VPN routing,
or firewall rules. USB tethering provides a direct IP network between the devices.

## Audio

All sources are converted to 48 kHz stereo. Each 10 ms frame contains 480 samples
per channel, or 960 interleaved samples.

| Format | Encoding | Audio payload rate |
| --- | --- | --- |
| Opus | LowDelay/CELT | 6–512 kbit/s |
| PCM | Native-endian `f32` stereo | 3.072 Mbit/s, excluding transport overhead |

Playback provides adaptive and fixed jitter-buffer presets, gain control,
optional PC-volume matching, and automatic reconnection. Each phone buffers
independently; playback is not synchronized across phones.

The displayed RTT and buffer depth do not measure capture-to-speaker latency.
Capture, encoding, network transport, decoding, and output buffers also
contribute to that delay.

## Authentication and privacy

- Control uses TLS with PC-certificate pinning and P-256 device authentication.
  Initial pairing requires explicit approval and comparison of a six-digit code.
  The phone remembers the approved PC certificate; the PC remembers approved
  device public keys.
- Each connection receives a random 256-bit session token over the TLS control
  channel. The token remains in memory, rotates on reconnection, and derives
  that session's UDP audio key.
- UDP audio packets (Opus, silence, and chunked PCM) use ChaCha20-Poly1305
  authenticated encryption. Payloads are encrypted and the clear packet headers
  are authenticated. The receiver rejects invalid authentication tags and
  replayed packets.
- RTT echo packets are encrypted and authenticated with a separate key derived
  from the session key. Their timestamps are not sent in clear text.
- Initial UDP/mDNS discovery presence and probe messages are unauthenticated
  discovery hints. They do not authorize a device or grant access to control
  operations; pairing and the authenticated TLS session do that.
- An authenticated phone can request the PC process list to select an audio source.

## Network ports

| Port | Protocol | Use |
| --- | --- | --- |
| 23555 | UDP | LAN discovery and probes |
| 23556 | UDP | Audio received by the phone |
| 23559 | TCP | HTTPS/WSS control received by the PC |

The PC sends audio from an ephemeral UDP port. The phone returns heartbeat and
RTT traffic to that sender port. Firewalls must allow the audio flow and replies.

Linux packages use the native [firewalld service](linux/gemacast.firewalld.xml)
when firewalld is active. Otherwise, they install a dedicated Gemacast chain
directly through `iptables` (and `ip6tables` when available), with a systemd
unit restoring those rules at boot. Gemacast does not configure UFW and will
not insert direct rules into a firewall that exposes UFW-managed kernel chains.
USB tethering uses the same IP ports as Wi-Fi; it is not a firewall bypass.

For manual setup on an iptables-managed host (for example, when using the
portable AppImage), open the ports with:

```bash
sudo iptables -A INPUT -p udp --dport 23555 -j ACCEPT
sudo iptables -A INPUT -p udp --dport 23556 -j ACCEPT
sudo iptables -A INPUT -p tcp --dport 23559 -j ACCEPT
```

These manual rules are runtime-only; persistence depends on the host's firewall
setup. If an earlier Gemacast release created UFW rules, remove those legacy
rules manually before disabling or uninstalling UFW.

## Interface

<div align="center">
  <img src="web/src/assets/images/mobile-stream-demo.gif" alt="Android audio playback while streaming from a PC" height="400" />
</div>

<details>
<summary>Application selection, settings, and desktop tray</summary>
<br />
<img src="assets/stream-choose-process-audio-demo.jpeg" alt="Application audio selection" height="400" />
<img src="assets/setting-panel-1.jpeg" alt="Mobile settings" height="400" />
<img src="assets/setting-panel-2.jpeg" alt="Additional mobile settings" height="400" />
<img src="assets/pc-system-tray.png" alt="Desktop tray menu" width="720" />
</details>

## Documentation

| Document | Content |
| --- | --- |
| [Architecture](ARCHITECTURE.md) | Components, session lifecycle, transport, and packet formats |
| [Contributing](CONTRIBUTING.md) | Setup, builds, checks, diagnostics, and issue/PR contents |
| [Development constraints](CLAUDE.md) | Repository-specific coding constraints |
| [Website](web/README.md) | Vue source map and commands |
| [Containers](docker/README.md) | Linux and Android check environments |

## License

[GPL-3.0-or-later](LICENSE). Third-party dependencies are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
