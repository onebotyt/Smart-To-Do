# Known Limitations & Implementation Status (SyncTask AI Studio)

Last updated after consolidating the repo to **SyncTask AI Studio & Sky Assistant only** (`com.synctask.aistudio` / `SyncTask AI Studio`). The Pure edition, ads/billing, MongoDB/Render cloud sync, and mocked Google Auth have been removed.

## Verification Snapshot
- **Toolchain (local):** Flutter `3.50.3` (stable), Dart `3.14.3`, Microsoft OpenJDK `17.0.21.1+2-LTS`, Android SDK API `36` (`build-tools 36.0.0`, `platform-tools 37.0.3`).
- **`flutter analyze`:** **0 errors, 0 warnings** *(23 `info` hints from Flutter 3.50 deprecating `package:flutter/material.dart` in favor of `package:material_ui/material_ui.dart`)*.
- **`flutter test`:** **76 / 76 passing** (includes `lan_security_test.dart` and `local_control_server_test.dart`).
- **Windows desktop build:** Not yet run on this machine (requires enabling Developer Mode and installing Visual Studio 2022 C++ Build Tools).

---

## 1. Real / Implemented Features
- **Local Tasks & SQLite (`AppDatabase` v3):** `tasks`, `change_log`, `meta`, `conflict_log`, `devices`; `v1 → v2 → v3` migrations; transactional `TaskRepository` revisioning & tombstones; daily/weekly recurrence; note-first task editor; categories; search; 10 color themes + AMOLED true black.
- **Direct Phone–PC LAN Sync (`lib/features/sync/`):** UDP broadcast discovery on port `43884`, 6-digit PIN pairing, QR scan, TCP JSON delta sync with version vectors, `ConflictResolver`, device revocation. *(Transport is currently plaintext — see §3.)*
- **Universal Clipboard (`lib/features/clipboard/`):** Opt-in, pauseable, plain-text only, 1s polling, SHA-256 50-hash echo loop guard, zero clipboard logging.
- **Media Transfer & QR Quick Share (`lib/features/media_transfer/`):** Chunked TCP transfer (64 KB base64 JSON chunks) with SHA-256 verification, bulk send queue, unpaired QR Quick Share, local task attachments (`[attachment:<path>]` in `task.notes` — files do **not** sync across devices).
- **Android Native:** `FloatingBubbleService.kt` (`SYSTEM_ALERT_WINDOW` overlay), `SyncTaskWidgetProvider.kt` (home-screen widget), `MainActivity.kt` (TTS/STT, `FileProvider` APK install & share, network settings, `MulticastLock`), `BootReceiver.kt`.
- **Windows Native:** Single-HWND `normal`/`bubble`/`panel` mode switching, single-instance mutex (`SyncTask_AI_Studio_Mutex`), startup registry key (`HKCU\...\Run\SyncTask`), Inno Setup installer script, silent update launcher.
- **Memory DB (`MemoryDatabase` v1):** Real SQLite storage (`memories`, `conversations`, WAL mode) via `MemoryRepository` / `MemoryController`.
- **In-App Updates (`update_service.dart`, `update_dialog.dart`):** GitHub Releases check + resumable HTTP `Range` download (5 retries).
- **Diagnostics (`AppLogger`):** In-memory ring buffer (600) + rotating file log (`2 MB`).

---

## 2. Partial, Simulated, or Unimplemented Features
- **Sky AI & `ManagedModelGateway` (`sky_controller.dart`, `model_gateway.dart`):**
  - Task commands use regex routing; optional local HTTP call to `http://127.0.0.1:11434/api/generate` (1.2s/1.5s timeout, ignores conversation `history`) falls back to hardcoded keyword replies.
  - `load()` / `unload()` are simulated `Future.delayed` calls.
  - Hardcoded personal hardware specs/persona (`RTX 2050`, `Lenovo IdeaPad Gaming 3`, `Vivo T3 Lite`, `"sir"`) appear in UI/responses.
- **`ResourceManager` (`lib/core/lifecycle/resource_manager.dart`):**
  - Simulated in-memory accounting only — does not inspect real OS memory, and `unloadModel()` / `stopAllWorkers()` do not invoke `ManagedModelGateway.unload()` or kill processes.
- **AI Engineering Studio (`lib/features/studio/`):**
  - `ProjectGraphService` is a **real regex-based indexer** (not AST) into `projects.db`.
  - `AgentOrchestrator` steps 1–2 ("Analyze Context", "Formulate Plan") are `Future.delayed` stubs; step 3 runs real `flutter analyze --no-pub` (skips non-Flutter); step 4 writes a summary string checkpoint (no git worktrees/commits/diffs).
- **Windows Unimplemented Native Channels:**
  - `com.synctask/tray` — **no C++ handler** (Dart method mismatch: `dispose` vs `destroyTray`).
  - `com.synctask/floating_panel` — **no C++ handler** (silently swallowed).
  - `com.synctask/native_settings` `isBluetoothEnabled` — hardcoded `true` on Windows.
- **Windows Code Signing (`windows/sign.ps1`):** Creates a **self-signed** cert only (no CA, no timestamp server, ignores failure exit codes).
- **Additional Platforms:** iOS (WidgetKit), macOS, and Linux are not implemented yet.

---

## 3. Security Status & Remaining Open Issues
**Fixed in LAN security hardening pass:**
- **Encrypted LAN Sync & Mutual Auth (`sync_engine.dart`, `tls_identity.dart`):** Upgraded from plaintext TCP to TLS (`SecureServerSocket` / `SecureSocket`) with persistent RSA-2048 X.509 certificates, pinned SHA-256 server fingerprints, and per-message channel-bound RSA-SHA256 client proof-of-possession signatures (±120s window). *(Dart's `SecureServerSocket` lacks `onBadCertificate` for self-signed client certs — Dart SDK #52609.)*
- **Pairing & Auth Hardening:** CSPRNG 6-digit pairing PIN (`Random.secure()`), **5-attempt brute-force lockout**, zero PIN logging, post-auth replay cache (`_processedMessageIds`), stopped overwriting paired device IP/port from unauthenticated UDP beacons, and removed IP-collision deletion in `DeviceRepository.save()`.
- **File Transfer & Quick Share Hardening:** 128-bit CSPRNG Quick Share tokens (`qs_<32hex>`) with `revokeQuickShareToken()`, `transferId` regex allowlist (`^[a-zA-Z0-9_-]{1,80}$`), `fileSize` (≤ 500 MB) and `totalChunks` (1–10000) bounds, `senderId` ownership check on `file_chunk`, and hardened `sanitizeFileName` (blocks `..`, null/control chars, trailing dots, Windows reserved names).

**Remaining open security issues (High Priority):**
1. **Git-tracked Release Keystore & Historical Secrets:** `android/app/synctask_release.jks` is tracked in Git with hardcoded passwords in `android/app/build.gradle.kts`. Deleted `docs/DEPLOYMENT_AND_PLAYSTORE_GUIDE.md` left MongoDB Atlas & `JWT_SECRET` in Git history — **rotate those credentials**.
2. **PowerShell / Batch Command Injection:** Unescaped path/text interpolation in `flutter_window.cpp:422-423`, `update_dialog.dart:247-257`, `windows/Install-SyncTask.ps1:65`, and `native_media_service.dart:51-61` (Unicode smart quotes break out of PS 5.1 single quotes).
3. **Unverified Auto-Updater & Broad `FileProvider`:** `update_dialog.dart` / `update_service.dart` lack HTTPS/host allowlist and checksum/signature verification; `android/app/src/main/res/xml/file_paths.xml` exposes internal `files-path` (incl. `synctask.db`); `MainActivity.kt` lacks path allowlisting.
4. **Synced Attachment Execution:** `[attachment:<path>]` from synced notes passed straight to `OpenFilex.open` without path allowlisting.
5. **Remaining LAN Hardening Nice-to-Haves:** Max inbound JSON frame size cap, persistent replay cache across restarts, monotonic `counter` verification, and encrypting local `tls_key.pem` / `synctask.db` at rest via OS Keystore/DPAPI.

---

## 4. Known Functional Bugs & Tech Debt
- **Android `FloatingBubbleService.kt`:** Writes directly to `synctask.db` with `revision = 0` on the main thread (breaks sync invariant), lacks `startForeground()`, leaks cursors on exceptions.
- **Android Widget (`SyncTaskWidgetProvider.kt` & `task_controller.dart`):** `+` button sets action `com.synctask.CREATE_TASK` while `MainActivity.kt` checks extra `open_create_task`; `onUpdate`/`BootReceiver` reset widget to `0`/empty; `TaskController` updates widget & badge counts from the *filtered* task list.
- **Priority Scale Mismatch:** UI uses `0` Low / `1` Normal / `2` High; `SkyController` checks/creates `priority >= 3`.
- **Conflict Resolution / Sync Edge Cases:** `TaskRepository.applyRemoteTask` never passes `base` (3-way merge is dead); `ConflictResolver` stamps `updatedAt = now` instead of winning/max timestamp; `purgeTombstones` uses global `synced = 0` rather than per-peer acks; `DeviceRepository.save()` deletes paired devices sharing an IP; `sendFileToPeer` calls `Socket.connect` outside `try`; `readAsBytes()` loads whole files into RAM.
- **UI / Crash Bugs:**
  - `studio_app.dart` crashes with `_db!` if `ProjectsDatabase.open()` fails.
  - `project_workspace_page.dart` computes filtered `visibleSymbols` then ignores it.
  - `DeckOfCardsGalleryModal` can throw `RangeError` when the 6s timer clears `recentReceived`.
  - `MemoryItem` writes invalid JSON (`metadata.toString()`) to `meta_json` and ignores it on read.
  - `MainActivity.kt` leaks `TextToSpeech` in `onNewIntent()`.
  - `windows/runner/flutter_window.cpp` lacks null check in `WM_FONTCHANGE`; fixed `MAX_PATH` buffers.
  - Dangling `SyncEngine` callbacks in `clipboard_controller.dart`, `media_transfer_controller.dart`, and `sky_controller.dart`.
  - `tool/check_build.dart:127` calls `.substring(0, 7)` without `.clamp(0, 7)`.
- **CI Hardening:** `.github/workflows/build.yml` currently uses `flutter test --reporter=expanded || true`, allowing failing tests to pass CI. Remove `|| true` once all target checks are locked in.
- **Test Coverage Gaps:** No tests for `lan_discovery.dart`, TLS/security/replay/clock-skew, `v2 → v3` migrations, weekly recurrence, `SettingsController`, `TasksPage` edit/delete/search, `QrScanPage`, `UpdateDialog` HTTP 206 resume, or native Kotlin/C++. *(Also several weak/mock tests noted in audit: `clipboard_test.dart`, `productivity_services_test.dart`, `update_service_test.dart`, `sky_controller_test.dart` watchdog test.)*
- **Untested on Physical Devices:** Dual-device P2P sync, clipboard, Quick Share, overlay bubble, and widget need fresh verification on physical Android + Windows hardware after recent changes.
