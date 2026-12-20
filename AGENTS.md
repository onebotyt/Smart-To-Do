# AGENTS.md — Read this first (Antigravity / any coding agent)

You are helping build **SyncTask AI Studio & Sky Assistant**: a native, cross-platform,
local-first AI task manager (**Flutter + Dart**) for **Android** and **Windows** with
direct device-to-device LAN sync, floating bubble/panel, Android home-screen widget,
Universal Clipboard, P2P media transfer, Sky assistant, and AI Engineering Studio.

**This repository is exclusively the AI Studio edition (`com.synctask.aistudio` / `SyncTask AI Studio`).**
The commercial "Pure" (non-AI) edition, ads/billing, MongoDB/Render cloud sync, and mocked
Google Auth have been removed from this repo. **No web app. No cloud backend. No accounts.**

## Read in this order
1. `docs/PROJECT_SPEC.md` — scope, capabilities, and features
2. `docs/ARCHITECTURE.md` — layers, databases, and state management
3. `docs/CODEBASE_STRUCTURE.md` — exact folders, platform channels, and native modules
4. `docs/SYNC_PROTOCOL.md` and `docs/SECURITY.md` — protocol rules and current security gaps
5. `docs/KNOWN_LIMITATIONS.md` — implemented vs. partial vs. simulated features, bugs, and security backlog
6. `docs/SETUP.md` and `docs/ROADMAP.md` — toolchain setup and milestone status

## Current status
- **Active edition:** SyncTask AI Studio only (`com.synctask.aistudio` / `SyncTask AI Studio`).
- **Platforms present:** `android/` (Kotlin + Gradle) and `windows/` (C++ Win32 + Inno Setup).
- **Verified baseline (local):** Flutter `3.50.3` (Dart `3.14.3`), `flutter analyze`: **0 errors, 0 warnings** (28 `info` hints for Flutter 3.50 `material.dart` deprecation), `flutter test`: **87 / 87 passing** across 19 test files.
- **Unverified / not done yet:** Windows desktop build requires Visual Studio C++ Build Tools + Developer Mode; TLS transport encryption and several security/reliability fixes are still open (see `docs/KNOWN_LIMITATIONS.md`).

## Working rules
- Work in **small, testable changes**.
- **Before any major architectural change, explain the plan and wait for approval.**
- After every change run `flutter analyze` and `flutter test`. Fix all errors and warnings before continuing.
- Build for the target when possible (`flutter build apk --release --split-per-abi`, `flutter build windows --release`).
- Do **not** commit or push unless the user asks.
- All task writes from Dart must go through `TaskRepository` (maintains `revision` + `change_log` atomically). Never write to SQLite from UI code.
- Schema changes require a new migration and a bumped DB version (`AppDatabase.version`, `MemoryDatabase`, or `ProjectsDatabase`). Never edit an existing migration in place after release.
- Platform-specific code lives behind Dart interfaces in `lib/platform/`. UI/feature code must not call platform channels directly.
- Never log task titles, notes, clipboard contents, or pairing PINs.
- Do not add a web target, server, Firebase, cloud backend, ads, or billing back into this repo.
- Never commit keystores (`.jks`/`.keystore`), passwords, API keys, or tokens.
- Prefer well-maintained packages; justify each new dependency.
- **Never claim a native feature or simulated AI feature is complete until it is real and tested on a device/emulator.** Record gaps and stubs in `docs/KNOWN_LIMITATIONS.md`.

## Targets
Primary: **Android (`com.synctask.aistudio`) + Windows (`SyncTask AI Studio`)**.
Later: iOS, macOS, Linux (iOS/macOS require a Mac + Xcode).

## Definition of done (per task/milestone)
`flutter analyze` clean (0 errors, 0 warnings), `flutter test` passing, verified on target platform where available, and docs updated.
