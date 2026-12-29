# KTake · Cross-Platform Offline AI Karaoke, Vocal Rack & Short-Video Studio

<p align="center">
  <strong>Play-While-Separating Offline AI Stems · Studio-Grade Vocal Rack & Native AU/VST3 Host · Live Screen Capture Karaoke · PCVR KTV Rooms & Transparent OBS Widgets · Local/Cloud Library · One-Click Pitch Correction & Video Export</strong>
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <a href="README_EN.md"><strong>English</strong></a> · <a href="FAQ.md">FAQ (CN)</a> · <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <a href="https://github.com/rifflelin/ktake/releases/tag/v1.1.1"><img alt="Version" src="https://img.shields.io/badge/release-v1.1.1-ff4e8a" /></a>
  <a href="https://ko-fi.com/rifflelin"><img alt="Support on Ko-fi" src="https://img.shields.io/badge/Ko--fi-Support%20Author-FF5E5B?logo=ko-fi&logoColor=white" /></a>
  <a href="https://afdian.com/a/rifflelin"><img alt="Sponsor on Afdian" src="https://img.shields.io/badge/Afdian-Support%20Author-946ce6" /></a>
  <img alt="License" src="https://img.shields.io/badge/license-All%20Rights%20Reserved-red" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%2F11%20x64-0078D6?logo=windows" />
  <img alt="Android" src="https://img.shields.io/badge/Android-8.0%2B%20%26%20TV-3DDC84?logo=android&logoColor=white" />
  <img alt="iOS" src="https://img.shields.io/badge/iOS-16%2B-007AFF?logo=apple" />
</p>

**KTake v1.1.1** is an offline-first vocal recording, karaoke, live-streaming, and music short-video studio across **macOS, Windows, Android, Android TV, and iOS**. Core audio and video pipelines—**adaptive play-while-separating AI vocal removal, studio-grade vocal rack with native AU/VST3 plugin hosting, live screen capture vocal removal, lossless ±6 semitone pitch shifting, ultra-low-latency monitoring, automatic pitch correction & mixing, external video MV muxing, and lip-sync MP4 export**—run locally on your device with no mandatory cloud uploads and no subscriptions.

> **Downloads & License**:
> - Prebuilt installers for all 5 platforms are published on **[GitHub Releases (v1.1.1)](https://github.com/rifflelin/ktake/releases/tag/v1.1.1)**.
> - This public repository provides the **macOS reference source code** (including the cross-platform C++17 `ThirdParty/ktake-pro-dsp/` vocal DSP engine and Pro Rack source) for personal learning. KTake is **All Rights Reserved (Source-Available)** for personal non-commercial use only—commercial use and redistribution are strictly prohibited. See [LICENSE](LICENSE).

---

## 📦 Download KTake v1.1.1

> 💡 **Windows Upgrade Note**: Users on `v1.1.0` can upgrade directly in-app via the lightweight **`KTP1` hotfix** (`coreVersion` remains `1.1.0`). Users upgrading from `v1.0.2` or earlier will jump straight to the full `KTake-1.1.1-Windows-x64-Setup.exe` installer (which includes the native C++ audio engine and Steinberg VST 3 host while preserving your library, recordings, and settings).

| Platform | Installer | Size | Requirements & Notes | SHA-256 |
| --- | --- | :---: | --- | --- |
| **macOS** | [`KTake-1.1.1-macOS-universal.dmg`](https://github.com/rifflelin/ktake/releases/download/v1.1.1/KTake-1.1.1-macOS-universal.dmg) | `235.4 MB` | **macOS 14+** (Apple Silicon & Intel Universal), offline dual-stem AI engine, Pro Vocal Rack + AUv2/AUv3 host, GarageBand `.band` export. Unsigned/unnotarized: see [Apple Gatekeeper guide](https://support.apple.com/en-us/102445). | `344a642d6fa40f228ece19418843293326128218759c2437a8046bf5aa0fa7ae` |
| **Windows** | [`KTake-1.1.1-Windows-x64-Setup.exe`](https://github.com/rifflelin/ktake/releases/download/v1.1.1/KTake-1.1.1-Windows-x64-Setup.exe) | `484.0 MB` | **Windows 10/11 x64** (Inno Setup 6; `v1.1.0` supports in-app `KTP1` hotfix), native WASAPI/ASIO engine, Pro Vocal Rack + 64-bit VST3 host, DirectML discrete-GPU-first AI stems, PCVR 5 rooms, OBS widgets & VRChat streaming. | `0fc07375f82933ee8cce0676e88ec435683855c1c40899a25ada050fd6768516` |
| **Android** | [`KTake-1.1.1-Android.apk`](https://github.com/rifflelin/ktake/releases/download/v1.1.1/KTake-1.1.1-Android.apk) | `93.2 MB` | **Android 8.0+ (`arm64-v8a`)**, R8 Release build with offline hardware-accelerated AI stems, native C++ AAudio Pro Vocal Rack (+0 ms core overhead), O(1) streaming export (OOM-free), multi-format KTV MV & KTake Cast sender. | `9bb241eaccc3edb4eb6daefa9040f37102e6877438a4b2202f5db2afe96534ba` |
| **Android TV** | [`KTake-1.1.1-Android-TV.apk`](https://github.com/rifflelin/ktake/releases/download/v1.1.1/KTake-1.1.1-Android-TV.apk) | `1.4 MB` | **Android TV 8.0+ (`arm64-v8a / armeabi-v7a`)**, ultra-light R8 streaming KTake Cast receiver + low-latency C++ AAudio wireless mic output (zero Pro DSP size overhead). | `b6bd4eda65369d29b7e6300ef94d7ad917803a7af7c808b46492c20797426bed` |
| **iOS** | [`KTake-1.1.1-iOS-unsigned.ipa`](https://github.com/rifflelin/ktake/releases/download/v1.1.1/KTake-1.1.1-iOS-unsigned.ipa) | `57.2 MB` | **iOS 16.0+** (ARM64 unsigned IPA) with native low-latency Pro Vocal Rack. Copy and add the official source URL `https://ktake-update.rosewoodrin.com/altstore-source.json` inside AltStore / SideStore, or sideload with TrollStore / Sideloadly / Xcode. | `8bddb793c02a4b508a69737c1481c0a983a858ec11cbbf9db606493028abf07a` |

---

## 🆕 What's New in v1.1.1 & v1.1.0

- **v1.1.1 MVSEP Germany Direct Node (`de.mvsep.com`), Smart `de → de2` Fallback & 4-Platform Node Switcher**
  - All 4 platforms (macOS, Windows, iOS, Android) now default to the direct Germany MVSEP endpoint (`de.mvsep.com`) to avoid unstable regional routing and download drops, with automatic fallback to `de2.mvsep.com` exclusively on network/timeout/`5xx` failures during job creation or balance checks (never retrying on `401/403/429` or credit errors to prevent duplicate charges).
  - Added a 4-option **MVSEP Server Node** selector (`Germany / Germany 2 / Auto / Singapore`) in Settings across all 4 platforms with synchronized API-key/tariff links, 3-attempt download retries on macOS/iOS/Android, transient polling fault tolerance on Android & Windows, and in-app `KTP1` hotfix upgrades for Windows `v1.1.0` users.

- **Unified Studio-Grade "Pro Vocal Rack" Across All 4 Platforms + Desktop Native AU / VST3 Host**
  - Clean separation between **Simple Mode** (beginner-friendly) and **Pro Mode** across **macOS, Windows, iOS, and Android**. All 4 platforms share the same C++17 `KTakeProDSP` core across live monitoring, take review, and offline export for 1:1 sonic parity.
  - **Mobile ultra-low-latency architecture (iOS & Android)**: iOS runs natively on low-latency `AVAudioEngine` in-place callbacks; Android embeds `KTakeProDSP` directly inside the C++ `AAudio` real-time callback (zero JVM / zero JNI / zero GC jitter, O(1) streaming offline export, zero size impact on Android TV). All 6 core studio modules + delay/reverb + limiter add **`+0 ms` dry-path latency**; optional Spectral Denoise (`+5.3 ms`) and `LiveAutoTuner V2` (`+13.0 ms`) display live `DSP +0 / +5 / +13 ms` badges in the header.
  - **8 reorderable DSP modules**: AI Spectral Noise Reduction + Hysteresis Gate, rebuilt **`LiveAutoTuner V2`** live pitch correction (Chromatic default, decoupled hysteresis with zero vibrato chatter, true 4–8 Hz Flex-Tune, zero octave lock-on, formant preservation, 13 ms latency alignment, full 96 kHz coverage), 6-Band Dynamic EQ + 64-band live FFT, Split/Wideband De-Esser, **1176 FET + LA-2A Opto** dual-stage compressor, Tube/Tape/Console Saturation + Air Exciter, BPM-synced stereo ping-pong ducking delay, and 8-channel FDN Reverb + custom `.wav` IR convolution reverb—plus True-Peak Limiter, ITU-R BS.1770 LUFS metering, and vocal-triggered backing-track sidechain ducking.
  - **Desktop 4-slot third-party plugin host**: native **AUv2 / AUv3** on macOS (with CoreAudio buffer/sample-rate controls) and **64-bit VST3** via the Steinberg VST 3 SDK on Windows (with isolated scanning, SEH crash isolation, native UI, and Waves `WaveShell` expansion).
  - **8 studio presets**, **5-Second Smart Voice Match**, **4-platform `.ktpreset` interchange** (mobile gracefully restores all native modules while skipping desktop AU/VST3 slots with a notice), and automatic Pro parameter mapping after one-click Auto-Tune & Mix.
- **3 New Cross-Platform Creator Features (All 4 Platforms)**
  - **Mute & Mux External Video into MV**: attach any local video to a song (muted automatically) to create a new MV—supports loop-to-end or freeze-last-frame, in-place replacement (preserving stems, lyrics, and takes), or saving as a separate song.
  - **Import External Recordings**: import external audio into My Recordings as either **Dry Vocal** (48 kHz mono—mix with any library instrumental, auto-tune, punch-in, and export) or **Finished Mix** (48 kHz stereo passthrough—pair with lyrics and MV for video export).
  - **Instant Simplified / Traditional Chinese Lyrics Toggle**: non-destructive global `Original / Simplified / Traditional` switch synced across stage, fullscreen MV, review, exported video subtitles, OBS/PCVR/VRChat, and Android TV—while automatically protecting Japanese Kanji lines.
- **Windows PCVR 5 Luxury Rooms, 7 VRM Companions, OBS Widgets & VRChat World**
  - **PCVR**: 5 instant-switch 3D KTV rooms, 7 selectable companions (6 CC0 VRM characters + 3D Hana-chan) with 20 optical mocap animations, interactive champagne/dice/glowsticks, and automatic controller/hand-tracking support across Meta Quest, PICO, PSVR2, Valve Index, HTC VIVE, and WMR (plus desktop 3D preview without a headset).
  - **OBS Studio Integration**: 4 true-alpha transparent browser source widgets served at a fixed local URL (`http://127.0.0.1:18423/obs.html`), ASIO side-channel routing to virtual mic, and driverless `.ts` stream fallback.
  - **VRChat Streaming & World Project**: single-stream A/V muxed broadcast (`.ts` / `.m3u8` / RTMP with automatic vocal-backing delay compensation) + `<250 ms` virtual mic mode, paired with a 12.66 MB 5-room Unity/VCC `VRChatWorld` project.
- **High-Impact Stability & Community Fixes**
  - **Windows**: discrete-GPU-first DXGI adapter selection for AI stem separation (fixes integrated-GPU slowdown on dual-GPU laptops), real-time mic noise suppression + pre-gain + noise-floor alert, VB-Cable 3-step guided setup for desktop app capture, and power-loss JSON self-healing.
  - **Android**: R8 minified Release APKs (`93.2 MB` mobile, `1.4 MB` TV), O(1) constant-heap streaming audio/video export (eliminates OOM crashes on long tracks), light-theme readability fixes, persistent backing-track pairing on the review screen, and WebDAV `PROPFIND` compatibility fix.
  - **macOS**: 10 main-thread hitch/beachball fixes and stereo passthrough WAV export for finished mixes.

---

## Platform Feature Matrix

| Capability | macOS (SwiftUI) | Windows (Electron) | iOS (SwiftUI) | Android / TV (Kotlin) |
| --- | :---: | :---: | :---: | :---: |
| **Offline Play-While-Separating AI Stems** | ✅ Dual-stem HQ + Fast | ✅ Discrete-GPU HQ + Fast | ✅ Harmony / Pure / Fast | ✅ Harmony / Pure / Fast |
| **Continuous Guide-Vocal Slider (0%–100%)** | ✅ | ✅ | ✅ | ✅ |
| **Low-Latency Monitoring Engine** | ✅ AVAudioEngine | ✅ Native C++ WASAPI / ASIO | ✅ AVAudioEngine | ✅ Full-Duplex AAudio |
| **Pro Vocal Rack (8 Modules + `.ktpreset` Sync)** | ✅ 8 Modules + 4 AU Slots | ✅ 8 Modules + 4 VST3 Slots | ✅ 8 Modules Native (+0 ms core) | ✅ 8 Modules C++ AAudio (+0 ms core) |
| **Live Screen Capture + AI Vocal Removal** | ✅ ScreenCaptureKit | ✅ Process Loopback / In-App Web | Desktop only | Desktop only |
| **Multi-Format KTV MV & Video Muxing** | ✅ 18 formats | ✅ 18 formats | ✅ Pure Swift MKV/FLV | ✅ Multi-format |
| **Import External Audio (Dry / Finished)** | ✅ | ✅ | ✅ | ✅ |
| **Chinese S/T Lyrics + Auto Japanese Romaji** | ✅ | ✅ | ✅ | ✅ incl. TV Cast |
| **Local Watch + Baidu / WebDAV / Subsonic** | ✅ | ✅ | ✅ | ✅ |
| **Universal `.zip` Plugin Center (`js_web`)** | ✅ | ✅ | ✅ | ✅ |
| **Offline Auto-Tune & Mix v2 + A–B Punch-In** | ✅ | ✅ | ✅ | ✅ |
| **MP4 / M4A / WAV Export** | ✅ + GarageBand `.band` | ✅ Canvas + FFmpeg | ✅ AVAssetWriter | ✅ O(1) MediaCodec |
| **PCVR 5 Rooms / OBS Widgets / VRChat** | — | ✅ | — | — |
| **Android TV KTake Cast & Wireless Mic** | — | — | — | ✅ Mobile + 1.4 MB TV |
| **3 Themes + EN/ZH-Hans/ZH-Hant + Signed Updates** | ✅ | ✅ incl. `KTP1` hotfix | ✅ + AltStore Source | ✅ |

---

## Plugin Ecosystem & Reference Source

- **Third-Party Plugins (MIT SDK)**: Build cross-platform `js_web` `.zip` plugins (one bundle works on macOS, Windows, iOS, and Android) without needing KTake's source code via **[KTake Plugin SDK](https://github.com/rifflelin/ktake-plugin-sdk)**.
- **macOS Reference Source**: This repository includes the macOS SwiftUI app source (`Sources/`), the shared C++17 vocal DSP core (`ThirdParty/ktake-pro-dsp/`), and Signalsmith Stretch (`ThirdParty/signalsmith-stretch/`).

---

## ☕ Support the Author

KTake is free for personal use with no subscriptions. If it saves you time making covers, practicing, or streaming, consider starring the repo ⭐ or buying the author a coffee:

- **Ko-fi (International · PayPal / Card)**: **[https://ko-fi.com/rifflelin](https://ko-fi.com/rifflelin)**
- **Afdian (China · WeChat / Alipay)**: **[https://afdian.com/a/rifflelin](https://afdian.com/a/rifflelin)**

> Voluntary donations only; they do not represent software licenses, paid unlocks, or commercial support commitments.

---

## Privacy, Disclaimer, Trademarks & Legal

- **Offline-First & Privacy**: Core separation, vocal DSP, pitch shifting, mixing, and export run locally on-device with no official KTake cloud server. Network access is used only for signed update checks, public lyrics/metadata lookup, or user-configured third-party services (e.g., personal MVSEP API tokens, WebDAV/Subsonic/Baidu Netdisk, or user-installed plugins).
- **Pure Tool Disclaimer**: KTake is strictly a local recording and audio-processing tool. Neither the app nor its official repositories bundle or distribute copyrighted music or videos. Please ensure you have legal rights to all imported media.
- **Trademarks**: `VST is a registered trademark of Steinberg Media Technologies GmbH, registered in Europe and other countries.`
- **License**: **[LICENSE](LICENSE)** — `Copyright © 2026 rifflelin. All Rights Reserved.` Source-Available for personal non-commercial study and use only. Commercial use and any form of redistribution are strictly prohibited without prior written authorization (`@rifflelin`).
- **Third-Party Notices & Windows FFmpeg Source**: See **[ThirdPartyNotices.txt](scripts/distribution/ThirdPartyNotices.txt)**. The Windows installer invokes unmodified LGPL v2.1+ `ffmpeg.exe` (`FFmpeg N-129333-g7fdb4c2341` / `autobuild-2026-11-27-12-42`): [FFmpeg Source `7fdb4c2341` (tar.gz)](https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/7fdb4c2341) · [FFmpeg-Builds Recipe](https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/tag/autobuild-2026-11-27-12-42).
