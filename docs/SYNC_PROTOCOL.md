# Sync Protocol (v1 — Current Implementation vs. Target)

## Principles
Each device owns its local SQLite DB (`synctask.db`). No central server or cloud account. Direct same-Wi-Fi LAN sync first.

## Per-task consistency fields
UUID v4 `id`, `created_at` / `updated_at` (epoch ms UTC), `revision`, `device_id` (last modifier), `deleted` (tombstone), and `change_log` entry (written atomically via `TaskRepository._save`).

## Current Implementation (`lib/features/sync/`)
1. **Discovery (`lan_discovery.dart`):** Raw UDP broadcast beacons to `255.255.255.255:43884` every 5s (`proto: 'synctask_discovery_v1'`, peer expiry 20s). Plaintext JSON containing `id`, `name`, `tcp_port`, `ts`, `platform`, `has_gpu`.
2. **Transport & framing (`sync_engine.dart`, `tls_identity.dart`):** TLS 1.3 (`SecureServerSocket` / `SecureSocket`) on `0.0.0.0:43884` with persistent per-device RSA-2048 self-signed X.509 certificates, newline-delimited JSON (`\n` + `LineSplitter`).
   - Server identity is verified by **pinned SHA-256 X.509 DER fingerprint** (`_connectSecure`, constant-time compare).
   - Client identity is verified per message via **channel-bound RSA-SHA256 signatures** (`_auth_ts` ±120s window + `_auth_sig` over `synctask-v1|<serverFp>|<id>|<type>|<senderId>|<ts>|<sha256(payload)>`). *(Dart's `SecureServerSocket` lacks `onBadCertificate` for self-signed client certs — Dart SDK #52609 — so mutual auth uses RSA-SHA256 signatures bound to the server TLS certificate rather than `requestClientCertificate: true`.)*
3. **Pairing:** CSPRNG 6-digit PIN (`Random.secure()`, 5-min TTL, single-use, **5-attempt brute-force lockout**, never logged) + QR scan. Client and server exchange X.509 certs, verify SHA-256 fingerprints + proof-of-possession signature, and persist peer certs verified against SQLite `devices.fingerprint`.
4. **Auth:** Checks SQLite `devices` (`trusted == 1`) **and** verifies the peer's channel-bound RSA-SHA256 signature against the pinned fingerprint (or an active CSPRNG 128-bit `quick_share_token`, revocable via `revokeQuickShareToken`, for `file_meta`/`file_chunk` only).
5. **Version vectors & delta exchange:**
   - Client sends `hello` → `version_vector` (`payload['vvector']`: `Map<taskId, 'revision:deviceId'>`; legacy `payload['vector']` zeros kept for compatibility).
   - Server sends missing `changes` (single unbatched JSON line, including tombstones) + its own `version_vector`.
   - Client applies and replies with its delta `changes`.
   - Server replies `ack { status: 'ok', count }`.
6. **Replay cache & discovery safety:** In-memory `_processedMessageIds` set (max 2000; lost on restart) inserted **after** authentication, combined with the signed ±120s `_auth_ts` window. Unauthenticated UDP beacons no longer overwrite paired device IP/port; `DeviceRepository.save()` no longer deletes devices on IP collision. `counter` is hardcoded to `1` and not yet verified.

## Message Types (`sync_message.dart`, `currentProtocolVersion = 1`)
- **Pairing:** `pair_request`, `pair_accept`, `pair_reject`
- **Task sync:** `hello`, `version_vector`, `changes`, `ack`, `error`
- **Clipboard:** `clipboard_text`
- **Media transfer / Quick Share:** `file_meta`, `file_chunk`, `file_ack` (64 KB base64 JSON chunks + SHA-256 verification)
- **AI offload:** `ai_query`, `ai_response`, `ai_status`

## Conflict Policy (`lib/data/database/conflict_resolver.dart`)
- **Delete vs edit:** tombstone wins unless `edit.updatedAt > tombstone.updatedAt` (resurrects).
- **Both active / both deleted:** compares 7 task fields; 3-way merge branch exists if `base != null` (currently dead because `TaskRepository.applyRemoteTask` never passes `base`), otherwise Last-Write-Wins by `updatedAt` with `deviceId` tie-breaker. Conflicts are stored in `conflict_log`.
- **Tombstone retention:** `purgeTombstones` uses a 30-day retention window guarded by `change_log.synced = 0` (currently global, not per-peer ack).

## Target Hardening & Must-Test Scenarios
- Enforce max inbound JSON frame size, persist replay state across restarts, and enforce monotonic `counter`.
- Per-device version vectors, batched `changes`, per-peer tombstone acks, and passing `base` for true 3-way merge.
- Add tests for: mid-transfer disconnect, duplicate/replayed messages, clock skew, delete/edit races over socket, and crash during apply.
