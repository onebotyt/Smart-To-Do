# Security & Privacy

## Required Security Principles
- Pair devices by **QR code or confirmation code** using cryptographically random values (`Random.secure()`) and rate limiting; exchange real public keys at pairing.
- Only trusted paired devices may connect; reject unknown/revoked devices immediately without leaking data.
- Encrypt all LAN traffic with an **established protocol** (TLS with pinned peer certs/keys, or Noise). **Never invent custom cryptography.**
- Store keys and secrets in platform secure storage (Android Keystore, Windows DPAPI/Credential Locker, Keychain).
- Never commit keystores (`.jks`/`.keystore`), passwords, API keys, or tokens to Git.
- Never log task titles, notes, clipboard contents, or pairing PINs.
- Validate every inbound message envelope **and** payload schema, enforce replay protection *after* authentication, enforce max frame/file sizes, and sanitize file paths.
- Verify checksums/signatures and enforce HTTPS + host allowlists on auto-update downloads.
- Clipboard sharing is **opt-in**, pauseable, plain-text only, keeps one latest item, and deduplicates to prevent echo loops.
- Escape/avoid shell interpolation when launching native Windows helpers (PowerShell / batch).
- Security-sensitive code (pairing, crypto, sync apply, updater, native IPC) must be reviewed before release.

## Known Open Security Gaps (Audit Status)
The following gaps exist in the current code and should be resolved before untrusted-network or public release (details in [KNOWN_LIMITATIONS.md](KNOWN_LIMITATIONS.md)):

| Area | Current Gap | Severity |
|---|---|---|
| **Git history & signing** | `android/app/synctask_release.jks` is tracked in Git with hardcoded passwords in `build.gradle.kts`. Old `DEPLOYMENT_AND_PLAYSTORE_GUIDE.md` was deleted from HEAD, but its MongoDB Atlas URI & `JWT_SECRET` still exist in Git history and **must be rotated**. | **Critical** |
| **LAN transport** | **Hardened (TLS + pinned RSA-2048 certs + channel-bound RSA-SHA256 signatures):** `sync_engine.dart` / `tls_identity.dart` now encrypt LAN traffic with TLS, pin peer X.509 SHA-256 fingerprints, verify per-message signatures with ±120s timestamp window, use CSPRNG pairing PINs with 5-attempt lockout, never log PINs, use 128-bit CSPRNG revocable Quick Share tokens, insert replay IDs post-auth, and ignore unauthenticated UDP IP overwrites. *(Remaining: max inbound JSON frame size cap, persistent replay cache, and monotonic `counter`.)* | **Low (remaining items)** |
| **Windows / Dart shell calls** | Unescaped path/text interpolation into PowerShell/batch in `flutter_window.cpp`, `update_dialog.dart`, `Install-SyncTask.ps1`, and `native_media_service.dart` (smart-quote breakout in PS 5.1). | **Critical** |
| **Auto-updater** | No HTTPS enforcement, host allowlist, SHA-256 checksum, or signature verification; `sign.ps1` only creates a self-signed cert. | **High** |
| **File transfer & attachments** | `transferId` regex (`^[a-zA-Z0-9_-]{1,80}$`), file size/chunk caps, `senderId` chunk ownership check, and hardened `sanitizeFileName` are **fixed**. *(Remaining: `[attachment:<path>]` from synced notes passed straight to `OpenFilex.open`; Android `file_paths.xml` exposes internal `files-path` incl. `synctask.db`.)* | **High (remaining items)** |
| **Replay & discovery** | Replay cache moved post-auth; unauthenticated UDP beacon IP overwrites and `DeviceRepository.save()` IP-collision eviction are **fixed**. *(Remaining: persist replay cache across restarts.)* | **Low** |
| **Storage at rest** | Local SQLite DB (`synctask.db`) and local TLS private key (`tls_key.pem`) are stored unencrypted in app support storage. | **Medium** |
