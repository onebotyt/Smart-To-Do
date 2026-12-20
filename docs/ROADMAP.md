# Roadmap

Targets: **Android (`com.synctask.aistudio`) + Windows (`SyncTask AI Studio`) first.**

## Completed / Implemented Foundation
- [x] **Milestone 1 — Core Task App**: SQLite persistence, note-first task editor, categories, recurrence, search, pending/done filter, widget test.
- [x] **Milestone 2 — Local Data Hardening**: `AppDatabase` v3 migrations (`v1 → v2 → v3`), `conflict_log`, soft-delete tombstones, offline `change_log` queue, `ConflictResolver`.
- [x] **Milestone 3 — Direct Phone–PC Sync (LAN v1)**: UDP discovery (`43884`), 6-digit PIN pairing, QR scan, TCP JSON delta sync, device revocation. *(Needs TLS + crypto auth hardening below.)*
- [x] **Milestone 4 — Native Productivity**: Floating bubble & quick task panel, Android `AppWidgetProvider`, Windows window mode switching, launch-at-startup, in-app update downloader.
- [x] **Milestone 5 — Universal Clipboard & Media Transfer**: Opt-in plain-text clipboard sync with SHA-256 loop guard, chunked P2P file transfer, bulk send queue, QR Quick Share.
- [x] **Milestone 6 — AI Studio Consolidation**: Removed Pure edition, ads/billing, MongoDB/Render cloud sync, and mocked Google Auth. Consolidated repo exclusively onto **SyncTask AI Studio & Sky Assistant** (`87 / 87` tests passing, `0` analyze errors/warnings).

## Next Priorities
- [ ] **Milestone 7 — Security & Release Hardening (Priority #1)**
  - Rotate exposed credentials/keystore from Git history (`DEPLOYMENT_AND_PLAYSTORE_GUIDE.md` removed; move `synctask_release.jks` out of Git).
  - Replace plaintext TCP sync with TLS (pinned peer certificates/public keys) and CSPRNG pairing PINs with rate limiting; remove PIN logging.
  - Fix PowerShell/batch injection risks (`flutter_window.cpp`, `update_dialog.dart`, `voice_service.dart`, `native_media_service.dart`, `Install-SyncTask.ps1`).
  - Add SHA-256/signature verification & HTTPS host allowlist to the auto-updater; lock down `file_paths.xml` and `transferId` sanitization.
  - Remove `|| true` from `flutter test` in `.github/workflows/build.yml`.
- [ ] **Milestone 8 — Native & Sync Bug Fixes**
  - Route Android `FloatingBubbleService.kt` writes safely (fix `revision = 0`, main-thread I/O, foreground notification).
  - Fix widget `+` button intent mismatch, boot/update wiping to `0`, and filtered list driving widget/badge counts.
  - Fix Sky priority scale mismatch (`0–2` vs `>= 3`), remove hardcoded personal device specs, wire real local model lifecycle & `ResourceManager.unloadModel()`.
  - Implement Windows `com.synctask/tray` natively and fix `project_workspace_page.dart` symbol search.
- [ ] **Milestone 9 — Real Local AI & Studio Depth**
  - Real local SLM inference integration (replacing simulated `load()`/`unload()` and keyword fallback) + real `AgentOrchestrator` planning/worktree execution.
- [ ] **Milestone 10 — Additional Platforms**
  - iOS (WidgetKit), macOS, Linux, and Flutter 3.50 `material_ui` migration.

Rule: verify with `flutter analyze`, `flutter test`, and real-device runs before marking a milestone complete.
