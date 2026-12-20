# SyncTask AI Studio — Project Specification

## Goal
One Flutter/Dart codebase (**SyncTask AI Studio & Sky Assistant**, `com.synctask.aistudio` / `SyncTask AI Studio`) for **Android** and **Windows** first, with later support planned for iOS, macOS, and Linux (**no web app**).

Tasks, assistant memories, and Studio project indexes are stored locally in SQLite and fully usable offline. Devices synchronize directly over LAN with **no hosted backend, no accounts, no ads, and no billing**. The commercial "Pure" (non-AI) edition has been removed from this repository.

Core principle: shared Dart application logic, a separate local database per device, isolated native adapters under `lib/platform/`, and direct peer-to-peer communication.

## Platform capability matrix
| Platform | Floating interface | Widgets | Clipboard sharing | AI Studio (`--studio`) |
|---|---|---|---|---|
| Android | Native overlay (`FloatingBubbleService`, `SYSTEM_ALERT_WINDOW`) | Native home-screen `AppWidgetProvider` | Polling via Flutter `Clipboard` | Not launched on mobile |
| Windows | Single-HWND Win32 mode switching (`normal` / `bubble` / `panel`) | Floating bubble/panel mode (no native tray yet) | Polling via Flutter `Clipboard` | Separate `--studio` process |
| iOS | No overlay over other apps | WidgetKit (planned) | Heavily restricted in background | Planned |
| macOS | Native floating window (planned) | Native widgets (planned) | Desktop clipboard (planned) | Planned |
| Linux | Desktop window (planned) | DE dependent | Desktop clipboard (planned) | Planned |

`lib/core/capabilities.dart` exposes OS capability flags (note: not yet wired consistently across every screen).

## Implemented features
- **Tasks:** note-first create/edit, complete/delete (soft tombstone), due dates, priorities (`0` Low, `1` Normal, `2` High), categories, daily/weekly recurrence, pending/done filter, search, 10 color themes + AMOLED black.
- **Local LAN sync:** UDP broadcast discovery (`43884`), 6-digit PIN pairing & QR scan, TCP JSON sync, version-vector delta sync, LWW conflict resolver, conflict log, device revocation.
- **Floating panel & bubble:** draggable bubble with pending badge, quick task entry/completion, Jarvis HUD banner (AI), Android home-screen widget.
- **Universal Clipboard:** opt-in, pauseable, plain-text only, SHA-256 loop guard, zero content logging.
- **Media Transfer & Quick Share:** chunked P2P file transfer (64 KB base64 JSON chunks) with SHA-256 check, bulk send queue, QR Quick Share, local task attachments.
- **Sky AI Assistant & Memory:** 6-mood animated `SkyMascotWidget`, regex task/status command routing, briefings, completion celebrations, overdue alerts, persistent `memory.db`, `ManagedModelGateway` (local Ollama HTTP with keyword fallback), `ResourceManager` (in-memory worker tracking).
- **AI Engineering Studio (`--studio`):** standalone dark desktop workspace with regex-based project indexing (`projects.db`), `flutter analyze --no-pub` runner, and session checkpoints.
- **Updates & Diagnostics:** GitHub Releases update checker/downloader (HTTP `Range` resume), rotating local action logs (`AppLogger`).

## Out of scope
Web target, cloud backend, user accounts, Firebase, ads, in-app purchases/billing, and central sync servers.

## Tech stack
Flutter `3.50.3` / Dart `3.14.3`, SQLite (`sqflite` / `sqflite_common_ffi`), `provider`, Kotlin (Android), C++ Win32 + Inno Setup (Windows), GitHub Actions CI.

## Status
Core app compiles, passes `flutter analyze` (0 errors, 0 warnings), and passes **87 / 87** unit/widget tests. Several features have security gaps or partial/simulated implementations — see [KNOWN_LIMITATIONS.md](KNOWN_LIMITATIONS.md).
