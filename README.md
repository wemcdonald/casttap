<p align="center">
  <img src="docs/assets/icon.png" width="128" height="128" alt="CastTap Icon" />
</p>

<h1 align="center">CastTap</h1>

<p align="center">
  <strong>Turn Google Nest speakers &amp; Cast speaker groups into native, low-latency macOS audio outputs.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
  <img src="https://img.shields.io/badge/Swift-5.9-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9" />
  <img src="https://img.shields.io/badge/Protocol-Cast%20Streaming%20Opus%20~400ms-00B4D8?style=flat-square" alt="Cast Streaming Opus ~400ms" />
  <img src="https://img.shields.io/badge/CoreAudio-HAL%20Virtual%20Driver-6E56CF?style=flat-square" alt="CoreAudio HAL Driver" />
  <img src="https://img.shields.io/badge/License-MIT-30D158?style=flat-square" alt="MIT License" />
</p>

<p align="center">
  <a href="#why-casttap">Why CastTap</a> •
  <a href="#features">Features</a> •
  <a href="#quick-start">Quick Start</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#development">Development</a>
</p>

<br />

<p align="center">
  <img src="docs/assets/hero-showcase.png" width="860" alt="CastTap appearing natively in macOS Sound output menu alongside the CastTap menu bar popover" />
</p>

---

## Why CastTap?

macOS has AirPlay built in, but Google Nest speakers and Cast stereo pairs don't appear in **System Settings → Sound**—and existing workarounds typically rely on progressive HTTP streaming (`CC1AD845`) with 2–4 seconds of buffering lag that makes YouTube, Plex, and movies unwatchable.

**CastTap** pairs a lightweight CoreAudio virtual driver (`CastTap.driver`) with a native Swift menu bar app that speaks **Google's real-time Cast Streaming protocol (`85CDB22F` / `0F5096E8`)**—the same encrypted UDP/RTP Opus protocol Chrome uses—delivering **~400 ms end-to-end latency** and reporting that latency directly to macOS CoreAudio so video players automatically stay in tight lip-sync.

---

## Features

| | Feature | Details |
| :--- | :--- | :--- |
| 🔊 | **Native macOS Sound Outputs** | Every configured Nest speaker or stereo group appears directly in **System Settings → Sound**, the **macOS Sound menu**, and app output pickers—just like AirPlay or Bluetooth speakers. |
| ⚡ | **Real-Time ~400 ms Cast Streaming** | Streams 48 kHz stereo **10 ms Opus** frames encrypted with **AES-128-CTR** over UDP/RTP with RTCP clock synchronization and NACK packet recovery—the same protocol Chrome uses (`85CDB22F` / `0F5096E8`). |
| 🎬 | **Automatic Video Lip-Sync** | Reports configurable output latency via `kAudioDevicePropertyLatency` so Safari, Chrome, YouTube, Plex, QuickTime, VLC, and IINA delay video frames to match your speakers automatically. |
| 🎛️ | **Speaker Groups & Stereo Pairs** | Discovers `_googlecast._tcp` speakers and multi-room Cast groups (including dynamic group ports and leader IP handoffs) via mDNS/Bonjour. |
| ☁️ | **Persists Offline & Across Networks** | Saved virtual devices stay visible in macOS even when speakers are powered off or you're away from home Wi-Fi, and reconnect automatically when you return. |
| 🎚️ | **Bidirectional Volume & Mute Sync** | Mac keyboard volume keys, Sound menu sliders, and Google Home / voice volume changes stay seamlessly synchronized. |
| 🎙️ | **Zero Microphone Clutter** | Loopback capture uses paired hidden CoreAudio devices (`kAudioDevicePropertyIsHidden = 1`), so your Nest speakers never pollute microphone pickers in Zoom, Meet, or Slack. |
| 🔄 | **Automatic HTTP Fallback** | Devices that don't advertise Cast Streaming automatically fall back to `CC1AD845` progressive HTTP streaming (native WAV, or FLAC/MP3/AAC via `ffmpeg`). |

---

## Settings & Controls

<p align="center">
  <img src="docs/assets/settings-audio.png" width="760" alt="CastTap Settings — Audio & Driver configuration" />
</p>

- **Cast Playout Buffer (`200–1000 ms`)**: Tune the receiver's real-time jitter buffer (`400 ms` default matches Chrome Cast Streaming).
- **Video Lip-Sync Offset (`0–3000 ms`)**: Adjust the CoreAudio-reported latency on the fly (`450 ms` typical for Cast Streaming; pause & resume video after changing).
- **One-Click HAL Driver Management**: Install, update, or uninstall `/Library/Audio/Plug-Ins/HAL/CastTap.driver` directly from Settings or the menu bar.
- **Custom Names**: Rename any speaker or group inline in Settings—macOS updates the virtual audio device name live without restarting `coreaudiod`.

---

## Architecture

```mermaid
flowchart LR
    Apps["macOS Audio & Video Apps<br/>(YouTube, Plex, Spotify, Safari)"] -->|"CoreAudio Output +<br/>Lip-Sync Latency Hint"| HAL["CastTap.driver<br/>(CoreAudio HAL Plug-In)"]
    HAL -->|"Hidden Capture Loopback<br/>48 kHz Float32 Stereo"| App["CastTap Menu Bar App<br/>(Swift + libopus)"]
    App -->|"TLS Cast v2 Signaling<br/>GET_APP_AVAILABILITY / OFFER / ANSWER"| Cast["Google Nest Speakers<br/>&amp; Cast Speaker Groups"]
    App -->|"UDP Real-Time Media (~400 ms)<br/>10 ms Opus + AES-128-CTR RTP + RTCP SR/NACK"| Cast
```

### Under the Hood

- **`Driver/CastTapDriver.c`** — Pure C CoreAudio `AudioServerPlugIn` exposing paired visible Output + hidden Capture ring-buffer devices, live renaming via custom HAL property `'ctcf'`, and dynamic `kAudioDevicePropertyLatency` updates via `'ctlt'`.
- **`Sources/CastTapCore/CastStreaming/`** — Native Swift implementation of Cast Streaming:
  - `CastStreamingSession` — `GET_APP_AVAILABILITY` (`85CDB22F` → `0F5096E8` → `CC1AD845` fallback) & WebRTC `OFFER`/`ANSWER` negotiation.
  - `CastFrameCrypto` — Hardware-accelerated AES-128-CTR (`CommonCrypto`) with OpenScreen `frameId ⊕ aesIvMask` nonce derivation.
  - `CastRtpPacketizer` & `CastRtcp` — 12-byte RTP + 7-byte Cast payload headers, 256-frame retransmission ring buffer, EMA-smoothed NTP↔RTP Sender Reports, and `"CAST"` PSFB NACK handling.
- **`Sources/CastTapCore/Streaming/OpusFrameEncoder.swift`** — Real-time 10 ms (480-sample) stereo Opus encoder loading `libopus` dynamically via an arm64/x86_64 variadic-safe C shim (`COpusShim`).

---

## Quick Start

### Prerequisites

- **macOS 13.0 (Ventura) or later** (Apple Silicon)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **`libopus`** for real-time Cast Streaming:
  ```bash
  brew install opus
  ```
- *(Optional)* **`ffmpeg`** only if you want legacy HTTP FLAC/MP3/AAC streaming:
  ```bash
  brew install ffmpeg
  ```

### Build & Install

```bash
git clone https://github.com/wemcdonald/casttap.git
cd casttap

# Build CastTap.driver and signed CastTap.app (bundles libopus automatically)
make build

# Install the CoreAudio HAL driver (one-time sudo prompt, restarts coreaudiod)
make install-driver

# Install CastTap.app into /Applications and launch
make install-app
open /Applications/CastTap.app
```

> **Tip:** You can also install or update `CastTap.driver` directly from inside the CastTap menu bar popover or **Settings → Audio & Driver**.

### First-Time Setup

1. Click the **CastTap** icon in your menu bar → **Settings…**
2. Under **Speakers & Groups**, click **Add** next to your Google Nest speaker or stereo speaker group.
3. *(Optional)* Give it any custom name you like and press **Return**.
4. Select your speaker from **System Settings → Sound**, the **macOS Sound menu**, or **CastTap**.
5. Grant **Microphone / Audio Capture** and **Local Network** permissions when macOS prompts (used exclusively to read audio from CastTap's hidden loopback device and discover speakers on your LAN).

---

## Development

### Running Tests

Runs both the C CoreAudio HAL loopback/persistence test harness and the Swift Testing suite (Cast protobuf framing, AES-128-CTR crypto, Cast RTP packetizer & NACKs, RTCP SR/PSFB parsing, Opus 10 ms framing, WAV encoder, and config persistence):

```bash
make test
```

### Make Targets

| Command | Description |
| :--- | :--- |
| `make build` | Build & ad-hoc sign `build/CastTap.driver` and `build/CastTap.app` |
| `make driver` | Build only `build/CastTap.driver` |
| `make test` | Run HAL driver tests and Swift unit tests |
| `make install-driver` | Install `CastTap.driver` to `/Library/Audio/Plug-Ins/HAL/` |
| `make install-app` | Copy `build/CastTap.app` to `/Applications/CastTap.app` |
| `make uninstall-driver` | Remove `CastTap.driver` and restart `coreaudiod` |
| `make clean` | Remove `build/` and `.build/` artifacts |

---

## Uninstalling

```bash
make uninstall-driver
rm -rf /Applications/CastTap.app
rm -rf ~/Library/Application\ Support/CastTap
```

---

## License

MIT License — see [LICENSE](LICENSE) for details.
