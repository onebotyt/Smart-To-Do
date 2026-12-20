<p align="center">
  <img src="assets/logo_ai.png" width="128" height="128" alt="SyncTask AI Studio Logo" />
</p>

<h1 align="center">SyncTask AI Studio &amp; Sky Assistant</h1>

<p align="center">
  <strong>Native, cross-platform, local-first AI task manager with direct device-to-device sync.</strong><br>
  <em>Exclusively the AI Studio edition — no cloud backend, no accounts, no ads.</em>
</p>

<p align="center">
  <a href="https://github.com/onebotyt/Smart-To-Do/releases/latest"><img src="https://img.shields.io/github/v/release/onebotyt/Smart-To-Do?label=Latest%20Release&color=indigo" alt="Latest Release" /></a>
  <a href="https://github.com/onebotyt/Smart-To-Do/actions"><img src="https://img.shields.io/github/actions/workflow/status/onebotyt/Smart-To-Do/build.yml?branch=main&label=Build%20Status" alt="Build Status" /></a>
  <img src="https://img.shields.io/badge/Tests-87%20Passing-brightgreen" alt="87 Passing Tests" />
  <img src="https://img.shields.io/badge/Platforms-Android%20%7C%20Windows-blue" alt="Supported Platforms" />
  <img src="https://img.shields.io/badge/License-MIT-green" alt="License" />
</p>

---

## Direct One-Click Downloads

**Android Package ID**: `com.synctask.aistudio` | **Windows Title**: `SyncTask AI Studio`

| Platform | Format / Architecture | Direct Download Link (Always Latest) | Notes |
| :--- | :--- | :--- | :--- |
| **Windows (Setup Installer)** | Official Setup `.exe` | [Download AI Studio Setup (.exe)](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Setup.exe) | Standard Windows Setup Wizard with Desktop & Start Menu icons |
| **Windows (Portable ZIP)** | Portable Bundle + Script | [Download AI Studio ZIP (.zip)](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Windows.zip) | Portable bundle with `Install-SyncTask.cmd` script |
| **Android (Recommended)** | `arm64-v8a` APK | [Download AI Studio APK (arm64)](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Android-arm64.apk) | Optimized for modern ARM64 Android phones |
| **Android (Universal)** | Multi-ABI APK | [Download AI Studio APK (Universal)](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Android.apk) | Compatible with all Android ABIs |

> *View changelogs and previous releases on the [GitHub Releases Page](https://github.com/onebotyt/Smart-To-Do/releases).*

---

## Installation Instructions

### Windows
**Option 1: Setup Installer (Easiest)**
1. Download [**SyncTask-AI-Studio-Setup.exe**](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Setup.exe).
2. Run the setup wizard. It installs to `%LOCALAPPDATA%\Programs\SyncTask AI Studio` with Desktop and Start Menu shortcuts.

**Option 2: Portable ZIP Package**
1. Download [**SyncTask-AI-Studio-Windows.zip**](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Windows.zip).
2. Right-click and choose **Extract All...**.
3. Run **`Install-SyncTask.cmd`** to create shortcuts and register the app.

### Android
1. Download [**SyncTask-AI-Studio-Android-arm64.apk**](https://github.com/onebotyt/Smart-To-Do/releases/latest/download/SyncTask-AI-Studio-Android-arm64.apk) on your phone.
2. Open the APK from notifications/files, allow installation from this source if prompted, and tap **Install** or **Update**.

---

## Features & Current Status

- **Local-First Tasks (`AppDatabase` v3)**: SQLite storage with atomic `TaskRepository` revisioning, soft-delete tombstones, conflict logging, daily/weekly recurrence, search, categories, and note-first editing.
- **Direct Phone–PC LAN Sync**: UDP broadcast discovery on port `43884` + TCP sync with 6-digit PIN pairing, version-vector delta sync, and conflict resolution. *(Note: currently plaintext TCP JSON — TLS + stronger peer auth are tracked in [docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md).)*
- **Universal Clipboard Sharing**: Opt-in, pauseable, plain-text clipboard sync with SHA-256 loop prevention.
- **Media Transfer & QR Quick Share**: Chunked P2P file transfer (64 KB base64 JSON chunks) with SHA-256 check, bulk send queue, and unpaired QR Quick Share.
- **Floating Bubble, Quick Panel & Android Widget**: Draggable overlay bubble (`FloatingBubbleService` on Android, Win32 mode switching on Windows), quick-entry task panel, Jarvis HUD banner, and Android home-screen `AppWidgetProvider`.
- **Sky AI Assistant & Mascot**: 6-mood animated `CustomPainter` mascot, voice/text command routing (regex), briefings, completion celebrations, and overdue alerts.
- **Model Gateway & Memory DB**: Connects to local Ollama-compatible endpoints (`http://127.0.0.1:11434/api/generate`) with local keyword fallback, persistent `memory.db`, and in-memory worker tracking (`ResourceManager`). *(Local model lifecycle & RAM accounting are currently simulated — see [docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md).)*
- **AI Engineering Studio (`--studio`)**: Standalone desktop workspace with regex-based project indexing (`projects.db`), `flutter analyze --no-pub` verification step, and session checkpoints.
- **10 Color Themes + AMOLED True Black**: Customizable Material 3 seed themes and pitch-black dark mode.
- **In-App Updates**: GitHub Releases update checker with resumable HTTP `Range` downloads.

---

## Technology Stack

- **Framework**: Flutter `3.50.3` (Stable) & Dart `3.14.3`
- **Databases**: SQLite via `sqflite` & `sqflite_common_ffi` (`synctask.db` v3, `memory.db` v1, `projects.db` v2)
- **Networking**: Raw UDP broadcast & TCP sockets (`dart:io`, port `43884`) — no cloud backend
- **State Management**: `provider` + `ChangeNotifier`
- **Native**: Android (Kotlin + Gradle) & Windows (C++ Win32 + Inno Setup)
- **CI/CD**: GitHub Actions (`.github/workflows/build.yml`) building Android APKs and Windows installers

---

## Getting Started & Local Development

See [docs/SETUP.md](docs/SETUP.md) for full toolchain instructions.

```bash
flutter pub get
flutter analyze
flutter test

# Run locally
flutter run -d windows        # requires Visual Studio C++ Build Tools + Developer Mode
flutter run -d <android-id>

# Release builds
flutter build apk --release --split-per-abi
flutter build windows --release
```

### Verification Snapshot
- `flutter analyze`: **0 errors, 0 warnings** *(28 `info` hints for Flutter 3.50 `material.dart` deprecation)*
- `flutter test`: **87 / 87 tests passing** (19 test files)

---

## Documentation
- [AGENTS.md](AGENTS.md) — rules & orientation for coding agents
- [docs/PROJECT_SPEC.md](docs/PROJECT_SPEC.md) — goals, features, platform capabilities
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — layers, DB schemas, state management
- [docs/CODEBASE_STRUCTURE.md](docs/CODEBASE_STRUCTURE.md) — exact folder map & platform channels
- [docs/SYNC_PROTOCOL.md](docs/SYNC_PROTOCOL.md) — implemented P2P protocol vs. target design
- [docs/SECURITY.md](docs/SECURITY.md) — security standards & known open gaps
- [docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md) — real vs. simulated features & bug backlog
- [docs/SETUP.md](docs/SETUP.md) — local setup on Windows/Android
- [docs/ROADMAP.md](docs/ROADMAP.md) — milestones & next priorities

---

## License
Open-source under the MIT License.
