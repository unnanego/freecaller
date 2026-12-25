#!/usr/bin/env python3
"""
pushd — the push sender, kept running, so no request waits on a push.

Until this existed the pb_hooks ran push.py INSIDE the request that triggered
the push: a new python3 process (and its `cryptography` import) per call, then
the send to Apple/Google, all while the phone that made the request waited for
the reply. Server logs had "create call" at 0.6–3.2 s and "accept" at up to
2.3 s for exactly that reason, and the caller cannot even start joining the room
until "create call" comes back.

Now the hook hands the job over here and replies at once:

  POST http://127.0.0.1:8096/push      header X-Push-Secret: <pushd.secret>
       body: the same job JSON push.py takes
  ->   202 {"queued": true}

The sending itself is push.py's own code (imported, not copied), so there is one
implementation of APNs/FCM delivery, and `push.py --job` keeps working on its own
— the hooks fall back to it whenever this service does not answer.

Dead tokens (push.py's `unregistered`) are reported back to PocketBase through a
localhost-only route of ours (pb_hooks/push_prune.pb.js), which deletes the
device row only if it STILL holds the dead token: a phone that re-registered
during the send must not lose its fresh registration.

Jobs for ONE call run strictly in order. The hook used to give that for free —
the caller could not cancel before its "create call" request, and therefore the
ring push, had finished — and a cancel overtaking its ring would leave a phone
ringing for a call that is already over.

Nothing here listens beyond loopback, and every request must carry the shared
secret: the job names device tokens, and anyone able to submit jobs could make
any phone ring.

Run by systemd (pushd.service) as the `pocketbase` user, like push.py was.
"""

import concurrent.futures
import hmac
import http.server
import json
import os
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import push  # noqa: E402 - the sender, from the same directory

LISTEN = ("127.0.0.1", int(os.environ.get("PUSHD_PORT", "8096")))
SECRET_PATH = os.environ.get("PUSHD_SECRET", "/etc/freecaller/pushd.secret")
PRUNE_URL = os.environ.get(
    "PUSHD_PRUNE_URL", "http://127.0.0.1:8090/api/freecaller/internal/prune-devices"
)

# Concurrent jobs. Each one is itself a fan-out over that job's devices (push.py
# threads), so a few are plenty for a family app; the cap is what keeps a burst
# of calls from turning into a burst of curl processes on a 1 GB box.
WORKERS = 4
# Jobs accepted but not yet started. Past this the service answers 503 and the
# hook falls back to sending inline, as it did before this service existed.
MAX_QUEUED = 64
MAX_BODY = 256 * 1024


def log(msg: str) -> None:
    sys.stdout.write(msg + "\n")
    sys.stdout.flush()


def read_secret() -> str:
    with open(SECRET_PATH, "r", encoding="utf-8") as handle:
        return handle.read().strip()


SECRET = read_secret()
if len(SECRET) < 32:
    raise SystemExit("pushd: {} is missing or too short".format(SECRET_PATH))

_pool = concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS)
_queued = 0
_queued_lock = threading.Lock()

# One lock per call id with jobs in flight, so a call's jobs run in the order
# they came in. Entries are dropped once nobody holds or waits on them.
_call_locks = {}
_call_locks_guard = threading.Lock()


def _call_lock(call_id: str):
    with _call_locks_guard:
        entry = _call_locks.get(call_id)
        if entry is None:
            entry = _call_locks[call_id] = [threading.Lock(), 0]
        entry[1] += 1
        return entry


def _call_unlock(call_id: str, entry) -> None:
    with _call_locks_guard:
        entry[1] -= 1
        if entry[1] == 0:
            _call_locks.pop(call_id, None)


def prune(job: dict, result: dict) -> None:
    """Tell PocketBase which devices the provider says are gone."""
    by_id = {d.get("id"): d for d in job.get("devices") or [] if isinstance(d, dict)}
    dead = []
    for r in result.get("results") or []:
        if not r.get("unregistered"):
            continue
        device = by_id.get(r.get("deviceId")) or {}
        token = device.get("voipToken") or device.get("fcmToken") or ""
        if r.get("deviceId") and token:
            dead.append({"id": r["deviceId"], "token": token})
    if not dead:
        return
    request = urllib.request.Request(
        PRUNE_URL,
        data=json.dumps({"devices": dead}).encode(),
        headers={"Content-Type": "application/json", "X-Push-Secret": SECRET},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            log("pruned for {}: {}".format(
                result.get("callId", ""), response.read().decode(errors="replace")[:300]))
    except Exception as err:  # noqa: BLE001
        log("prune FAILED for {}: {}".format(result.get("callId", ""), err))


def run_job(job: dict) -> None:
    global _queued
    kind = job.get("kind", "ring")
    call_id = (job.get("call") or {}).get("callId", "")
    entry = _call_lock(call_id)
    try:
        with entry[0]:
            with _queued_lock:
                _queued -= 1
            started = time.monotonic()
            try:
                # Read per job: a push.json edit applies without a restart,
                # exactly as it did when every push was a fresh process.
                result = push.dispatch(push.load_config(), job)
            except Exception as err:  # noqa: BLE001
                log("{} push FAILED for {}: {}: {}".format(
                    kind, call_id, type(err).__name__, err))
                return
            # Same line shape the hooks used to log, which verify.sh looks for.
            log("{} push {}: {} ({:.0f} ms)".format(
                kind, call_id, json.dumps(result), (time.monotonic() - started) * 1000))
            prune(job, result)
    finally:
        _call_unlock(call_id, entry)


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "pushd"

    def _reply(self, status: int, body: dict) -> None:
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):  # noqa: N802 - http.server's naming
        if self.path == "/health":
            with _queued_lock:
                queued = _queued
            return self._reply(200, {"ok": True, "queued": queued})
        return self._reply(404, {"error": "not found"})

    def do_POST(self):  # noqa: N802
        global _queued
        if self.path != "/push":
            return self._reply(404, {"error": "not found"})
        given = self.headers.get("X-Push-Secret", "")
        if not hmac.compare_digest(given.encode(), SECRET.encode()):
            return self._reply(403, {"error": "forbidden"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length <= 0 or length > MAX_BODY:
            return self._reply(400, {"error": "bad length"})
        try:
            job = json.loads(self.rfile.read(length))
            if not isinstance(job, dict) or not isinstance(job.get("devices"), list):
                raise ValueError("job needs a devices list")
        except Exception as err:  # noqa: BLE001
            return self._reply(400, {"error": "bad job: {}".format(err)})
        with _queued_lock:
            if _queued >= MAX_QUEUED:
                return self._reply(503, {"error": "busy"})
            _queued += 1
        _pool.submit(run_job, job)
        return self._reply(202, {"queued": True})

    def log_message(self, fmt, *args):  # one line per job is logged by run_job
        pass


def main() -> int:
    server = http.server.ThreadingHTTPServer(LISTEN, Handler)
    server.daemon_threads = True
    log("pushd listening on {}:{}".format(*LISTEN))
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
