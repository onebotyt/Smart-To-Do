# SyncTask Local Control API (v1)

SyncTask no longer bundles a built-in LLM/model gateway or Studio stubs. Instead, it runs as a lightweight **micro-application** controlled by your external local AI app (e.g., from `e:\tools`) over an authenticated localhost HTTP/JSON API.

## Security & Discovery
- **Host / Port:** Strictly bound to `127.0.0.1:43885` (loopback only — never exposed to LAN).
- **Auth:** 256-bit CSPRNG Bearer token required on every endpoint except `GET /v1/health`:
  - `Authorization: Bearer <token>` (or `X-SyncTask-Token: <token>`)
- **Auto-discovery file:** `<AppSupport>/SyncTask/control_api.json`
  ```json
  {
    "host": "127.0.0.1",
    "port": 43885,
    "token": "<64-hex-token>",
    "pid": 12345,
    "version": 1,
    "updatedAt": "2026-12-21T00:00:00.000Z"
  }
  ```
- **Max request size:** `15 MB` (supports base64-encoded clipboard images up to `10 MB`).
- **Manage in app:** Open **Settings → Local AI Control API** to toggle the server, copy the token, or rotate the token.

---

## Endpoints

| Method | Path | Auth | Description |
| :--- | :--- | :---: | :--- |
| `GET` | `/v1/health` | No | Liveness check (`{ ok, service, version }`) |
| `GET` | `/v1/status` | Yes | Task counts, sync/peer counts, clipboard state |
| `GET` | `/v1/tasks` | Yes | List/search tasks (`?q=&completed=true\|false&category=&priority=0\|1\|2&limit=`) |
| `GET` | `/v1/tasks/:id` | Yes | Fetch a single task |
| `POST` | `/v1/tasks` | Yes | Create task (`{ title, notes?, dueAt?, priority?, category?, recurrence? }`) |
| `PATCH` | `/v1/tasks/:id` | Yes | Update task fields (`dueAt: null` clears due date) |
| `POST` | `/v1/tasks/:id/complete` | Yes | Toggle or set `{ completed: true\|false }` (respects daily/weekly recurrence) |
| `DELETE` | `/v1/tasks/:id` | Yes | Soft-delete task tombstone |
| `GET` | `/v1/conflicts` | Yes | List conflict log entries (`?taskId=`) |
| `GET` | `/v1/devices` | Yes | List paired devices & online status |
| `POST` | `/v1/sync` | Yes | Trigger sync for all peers or `{ deviceId }` |
| `GET` | `/v1/clipboard` | Yes | Read current clipboard (`text`, `image` with base64, or `empty`) + settings |
| `POST` | `/v1/clipboard/text` | Yes | Write text to clipboard (`{ text, broadcast?: true }`) |
| `POST` | `/v1/clipboard/image` | Yes | Write image to clipboard (`{ dataBase64, mimeType?, broadcast?: true }`) |
| `POST` | `/v1/clipboard/send` | Yes | Broadcast current clipboard text or image to paired peers |
| `PATCH` | `/v1/clipboard/settings` | Yes | Toggle `{ enabled?, paused?, imagesEnabled? }` |

---

## Python Client Example (for `e:\tools` Local AI App)

```python
import json, os, urllib.request
from pathlib import Path

meta_path = Path(os.environ["APPDATA"]) / "SyncTask" / "SyncTask" / "control_api.json"
# (Exact path shown in Settings; on Windows path_provider uses AppData\Roaming\<company>\<app>)
meta = json.loads(meta_path.read_text())
BASE = f"http://{meta['host']}:{meta['port']}"
HEADERS = {
    "Authorization": f"Bearer {meta['token']}",
    "Content-Type": "application/json",
}

def call(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, headers=HEADERS, method=method)
    with urllib.request.urlopen(req) as resp:
        return json.loads(resp.read().decode())

# Create a high-priority task
print(call("POST", "/v1/tasks", {"title": "Buy milk", "priority": 2, "category": "Errands"}))

# List pending tasks
print(call("GET", "/v1/tasks?completed=false"))

# Push clipboard text to paired phone/PC
print(call("POST", "/v1/clipboard/text", {"text": "Hello from local AI!", "broadcast": True}))
```
