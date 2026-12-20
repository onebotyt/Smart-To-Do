# SyncTask AI Studio — Codebase Structure

This document maps the **actual** repository layout and every `MethodChannel` contract between Dart (`lib/platform/`), Android (Kotlin), and Windows (C++ Win32).

---

## 1. Repository Layout

```text
e:\to-do\
├── .github/workflows/build.yml   # GitHub Actions CI/CD (Android + Windows, AI Studio only)
├── android/                      # Native Android (Kotlin + Gradle, com.synctask.aistudio)
│   └── app/src/main/kotlin/com/synctask/synctask/
│       ├── MainActivity.kt
│       ├── FloatingBubbleService.kt
│       ├── SyncTaskWidgetProvider.kt
│       └── BootReceiver.kt
├── windows/                      # Native Windows (C++ Win32 + Inno Setup)
│   ├── runner/
│   │   ├── main.cpp              # Single-instance mutex & edition args
│   │   ├── flutter_window.cpp    # Window modes, startup, updater, native settings
│   │   ├── win32_window.cpp
│   │   └── resources/app_icon_ai.ico (copied to app_icon.ico)
│   ├── installer.iss             # Inno Setup script (SyncTask AI Studio)
│   ├── Install-SyncTask.cmd/.ps1 # Portable ZIP installer scripts
│   └── sign.ps1                  # Self-signed Authenticode helper (not CA-signed)
├── assets/
│   ├── logo_ai.png               # App logo bundled in pubspec.yaml
│   └── logo.svg
├── lib/
│   ├── main.dart                 # Main app entry point (AI Studio + --studio + --floating-bubble)
│   ├── main_studio.dart          # Standalone Studio entry point
│   ├── app/
│   │   └── app.dart              # SyncTaskApp shell, themes, window mode switch
│   ├── core/
│   │   ├── capabilities.dart     # Static OS capability flags
│   │   ├── ai/model_gateway.dart # ManagedModelGateway (Ollama HTTP + fallback)
│   │   ├── lifecycle/            # resource_manager.dart, resource_state.dart
│   │   └── logger/app_logger.dart# Memory ring buffer + rotating file logs + GitHub issue helper
│   ├── data/
│   │   ├── database/             # app_database.dart (v3), conflict_resolver.dart,
│   │   │                         # memory_database.dart (v1), projects_database.dart (v2)
│   │   ├── models/               # task.dart, device.dart, memory_item.dart, conflict_log_entry.dart
│   │   └── repositories/         # task_repository.dart, device_repository.dart, memory_repository.dart
│   ├── features/
│   │   ├── tasks/                # tasks_page.dart, task_controller.dart, task_edit_page.dart
│   │   ├── settings/             # settings_page.dart, settings_controller.dart,
│   │   │                         # widgets/diagnostic_log_sheet.dart
│   │   ├── sync/                 # sync_controller.dart, devices_page.dart, qr_scan_page.dart,
│   │   │                         # discovery/lan_discovery.dart, models/sync_message.dart,
│   │   │                         # transport/sync_engine.dart
│   │   ├── clipboard/            # clipboard_controller.dart
│   │   ├── media_transfer/       # media_sharing_page.dart, media_transfer_controller.dart,
│   │   │                         # media_storage_helper.dart, task_attachment_helper.dart,
│   │   │                         # models/, widgets/
│   │   ├── floating_panel/       # desktop_floating_bubble.dart, desktop_floating_panel.dart,
│   │   │                         # floating_bubble_overlay.dart, floating_task_panel.dart
│   │   ├── memory/               # memory_controller.dart
│   │   ├── sky/                  # sky_controller.dart, widgets/sky_mascot_widget.dart
│   │   ├── studio/               # studio_app.dart, studio_dashboard_page.dart,
│   │   │                         # project_workspace_page.dart, project_graph_service.dart,
│   │   │                         # agent_orchestrator.dart
│   │   └── update/               # update_dialog.dart (HTTP Range resumable downloader)
│   └── platform/                 # Dart abstractions & OS implementations (see §2)
├── test/                         # 19 test files (87 tests total)
├── tool/                         # check_build.dart / .bat / .ps1 (GitHub Actions watcher)
└── docs/                         # Project specs, architecture, security, limitations
```

*(Note: there is no `lib/domain/` folder, and no `monetization/`, `auth/`, or `cloud_sync_service.dart` — those Pure-edition features were removed.)*

---

## 2. Platform Abstraction Layer (`lib/platform/`)

| File | Scope | Notes |
|---|---|---|
| `clipboard_service.dart` | All | Flutter `Clipboard.getData`/`setData` with 1s polling timer |
| `update_service.dart` | All | GitHub Releases API check (`HttpClient`) + `url_launcher` fallback |
| `floating_panel_service.dart` | Android/Win | Channel `com.synctask/floating_panel` (Windows native handler missing) |
| `widget_service.dart` | Android | Channel `com.synctask/widget` |
| `tray_service.dart` | Desktop | Channel `com.synctask/tray` (Windows native handler missing) |
| `startup_service.dart` | Desktop | Channel `com.synctask/startup` |
| `window_service.dart` | Desktop | Channel `com.synctask/window` |
| `voice_service.dart` | Android/Win | Android `com.synctask/voice`; Windows PowerShell `System.Speech` |
| `native_media_service.dart` | Android/Win | Android `com.synctask/media_share`; Windows PowerShell toast |
| `native_network_service.dart` | All | Channel `com.synctask/native_settings` (duplicated in `common/native_network_service.dart`) |
| `android/android_floating_service.dart` | Android | Wraps `com.synctask/floating_panel` |
| `android/android_installer_service.dart` | Android | Wraps `com.synctask/installer` (`installApk` via `FileProvider`) |
| `android/android_widget_service.dart` | Android | Wraps `com.synctask/widget` |
| `windows/windows_window_service.dart` | Windows | Wraps `com.synctask/window` |
| `windows/windows_update_service.dart` | Windows | Wraps `com.synctask/native_update` |
| `windows/windows_settings_service.dart` | Windows | Wraps `com.synctask/native_settings` |
| `windows/windows_startup_service.dart` | Windows | Wraps `com.synctask/startup` |
| `windows/windows_tray_service.dart` | Windows | Wraps `com.synctask/tray` (no native handler yet) |

---

## 3. MethodChannel Contract Matrix

No `EventChannel`s are used. All 10 channels are `MethodChannel`s:

| Channel | Android (`MainActivity.kt`) | Windows (`flutter_window.cpp`) | Notes |
|---|---|---|---|
| `com.synctask/floating_panel` | Implemented (8 methods) | **Missing** | Android never emits `onVisibilityChanged` |
| `com.synctask/tray` | N/A | **Missing** | Dart mismatch: `dispose` vs `destroyTray` |
| `com.synctask/widget` | Implemented (`updateWidget`) | N/A | Max 6 task titles |
| `com.synctask/installer` | Implemented (`installApk`) | N/A | Needs path/signature/permission checks |
| `com.synctask/native_settings` | Implemented (4 methods) | Implemented (4 methods) | Windows `isBluetoothEnabled` is stubbed `true` |
| `com.synctask/media_share` | Implemented (`shareFile`, `getClipboardImage`) | N/A | Android only |
| `com.synctask/voice` | Implemented (`speak`, `stop`, `startListening`) | N/A | Windows uses PowerShell TTS |
| `com.synctask/startup` | N/A | Implemented (`isEnabled`, `setEnabled`) | `HKCU\...\Run\SyncTask` |
| `com.synctask/window` | N/A | Implemented (8 methods + callback) | Single-HWND mode switching |
| `com.synctask/native_update` | N/A | Implemented (`installUpdate`) | Silent EXE or PowerShell ZIP extract |

---

## 4. In-App Update Flow (`lib/features/update/update_dialog.dart` + `lib/platform/update_service.dart`)
- Queries GitHub Releases API for `onebotyt/Smart-To-Do`.
- Downloads APK/EXE/ZIP with HTTP `Range` resumption (up to 5 retries) to a temp file.
- Triggers `com.synctask/installer` on Android or `com.synctask/native_update` on Windows.
- *(Security gap: lacks HTTPS/host allowlist, SHA-256 checksum, and signature verification — tracked in `KNOWN_LIMITATIONS.md`.)*
