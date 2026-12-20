# Architecture

## Layers (top depends on bottom)
1. **Presentation** — pages, dialogs, overlays, mascot, Studio UI (`lib/features/*/*_page.dart`, `widgets/`)
2. **Application state & orchestration** — `ChangeNotifier` controllers (`TaskController`, `SettingsController`, `SyncController`, `ClipboardController`, `MediaTransferController`, `SkyController`, `MemoryController`, `AgentOrchestrator`)
3. **Data** — SQLite databases, models, repositories, conflict resolver (`lib/data/`)
4. **Connectivity & AI services** — LAN discovery, TCP sync engine (`lib/features/sync/`), model gateway & resource manager (`lib/core/`)
5. **Native platform adapters** — Dart interfaces and OS implementations (`lib/platform/`) backed by `android/` (Kotlin) and `windows/` (C++ Win32)

State management: `provider` + `ChangeNotifier` (`MultiProvider` in `lib/main.dart`).
Window modes on Windows (`normal`, `bubble`, `panel`) are driven by `PlatformWindowService.currentMode` in `lib/app/app.dart`.
Launching with `--studio` runs the standalone `StudioApp` (`ProjectsDatabase`) instead of the task app.

## Entry points
- `lib/main.dart` — main app (always initializes `AppDatabase`, `TaskRepository`, `DeviceRepository`, `SyncController`, `ClipboardController`, `MediaTransferController`, `SettingsController`, `MemoryRepository`, `ManagedModelGateway`, `SkyController`, `MemoryController`)
- `lib/main_studio.dart` — standalone entry point for `StudioApp`

## Databases (SQLite)

### 1. `synctask.db` (`AppDatabase`, `version = 3`)
- **v1 (`onCreate`):**
  - `tasks`: `id` (PK, UUID v4), `title`, `notes`, `due_at` (epoch ms UTC), `priority` (`0` Low / `1` Normal / `2` High), `category`, `completed`, `recurrence` (`none`/`daily`/`weekly`), `created_at`, `updated_at`, `revision`, `device_id`, `deleted` (tombstone) + `idx_tasks_due`
  - `change_log`: `seq` (PK AUTOINC), `task_id`, `op`, `revision`, `device_id`, `at`, `synced`
  - `meta`: `key` (PK), `value` (holds `device_id`, `device_name`)
- **v2 (`_migrateToV2`):**
  - `conflict_log`: `id` (PK), `task_id`, `field`, `local_value`, `remote_value`, `resolved_value`, `created_at`
  - Indexes: `idx_tasks_deleted`, `idx_change_log_synced`, `idx_conflict_log_task`
- **v3 (`_migrateToV3`):**
  - `devices`: `id` (PK), `name`, `fingerprint`, `ip_address`, `port` (default `43884`), `paired_at`, `last_seen`, `trusted`
  - Index: `idx_devices_trusted`

**Invariant (Dart side):** every task write goes through `TaskRepository._save`, which increments `revision`, stamps UTC `updated_at` and `device_id`, and inserts a `change_log` row in the same transaction. Deletes are soft tombstones.
*(Known violation: Android `FloatingBubbleService.kt` currently writes directly to `synctask.db` with `revision = 0`; see `KNOWN_LIMITATIONS.md`.)*

### 2. `memory.db` (`MemoryDatabase`, `version = 1`, WAL enabled)
- `memories`: `id` (PK), `content`, `category`, `source`, `confidence`, `created_at`, `updated_at`, `meta_json` + `idx_memories_cat`, `idx_memories_updated`
- `conversations`: `id` (PK), `session_id`, `role`, `content`, `created_at` + `idx_conv_session`

### 3. `projects.db` (`ProjectsDatabase`, `version = 2`, WAL enabled)
- **v1:** `projects`, `sessions` (FK CASCADE), `checkpoints` (FK CASCADE)
- **v2:** `project_files` (FK CASCADE), `project_symbols` (FK CASCADE)

## Conflict Resolution (`lib/data/database/conflict_resolver.dart`)
- **Delete vs edit:** tombstone wins unless `edit.updatedAt > tombstone.updatedAt` (resurrects).
- **Both active / both deleted:** compares 7 task fields; includes a 3-way merge branch when `base != null` (currently dead because `TaskRepository.applyRemoteTask` never passes `base`), otherwise Last-Write-Wins by `updatedAt` with `deviceId` tie-breaker and logs conflicts to `conflict_log`.
- **Known gaps:** see `KNOWN_LIMITATIONS.md` (timestamp stamped to `now`, global `synced` flag, no per-peer tombstone purge).

## Native Integration
- **Android (`android/app/src/main/kotlin/com/synctask/synctask/`):**
  - `MainActivity.kt`: handles `MethodChannel`s for `native_settings`, `widget`, `floating_panel`, `installer`, `voice`, and `media_share`; holds `WifiManager.MulticastLock`.
  - `FloatingBubbleService.kt`: `SYSTEM_ALERT_WINDOW` overlay bubble + panel (reads/writes `synctask.db` directly; needs refactor to respect sync invariant and foreground service rules).
  - `SyncTaskWidgetProvider.kt`: `AppWidgetProvider` rendering up to 6 task pills + badge.
  - `BootReceiver.kt`: widget refresh trigger on boot.
- **Windows (`windows/runner/`):**
  - `main.cpp`: single-instance mutex (`SyncTask_AI_Studio_Mutex`), window title `"SyncTask AI Studio"`, `--floating-bubble` / `--bubble` startup args.
  - `flutter_window.cpp`: handles `com.synctask/window`, `com.synctask/startup`, `com.synctask/native_update`, and `com.synctask/native_settings`.
  - **Not yet implemented natively on Windows:** `com.synctask/tray` and `com.synctask/floating_panel`.
