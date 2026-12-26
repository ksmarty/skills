#!/usr/bin/env python3
"""Minimal stdlib-only Matrix webhook bridge template.

Copy this into a service-owned directory under /home/user/data/<service>-matrix-bridge/,
adjust the message rendering as needed, and run it with a read-only mount of the
channel registry.

POST /notify?channel=<key>  (or header X-Matrix-Channel: <key>)
Content-Type: application/json

{
  "title": "Optional bold heading",
  "text": "Plain-text message body",
  "thread_key": "optional stable grouping key",
  "level": "info" | "warning" | "error"
}

If thread_key is supplied, the first message becomes a thread root and later
messages with the same key are sent as thread replies. State is persisted
atomically to STATE_FILE.
"""

from __future__ import annotations

import html
import json
import logging
import os
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHANNELS_FILE = os.environ.get("CHANNELS_FILE", "/notifications/matrix_channels.json")
STATE_FILE = os.environ.get("STATE_FILE", "/data/threads.json")
HOST = os.environ.get("HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT", "8080"))
MAX_BODY_BYTES = int(os.environ.get("MAX_BODY_BYTES", str(64 * 1024)))
MAX_MESSAGE_CHARS = int(os.environ.get("MAX_MESSAGE_CHARS", "3900"))
TIMEOUT = float(os.environ.get("MATRIX_TIMEOUT", "10"))
RETRIES = int(os.environ.get("MATRIX_RETRIES", "2"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("matrix-webhook-bridge")

_state_lock = threading.Lock()
_state_cache: dict[str, str] | None = None


def load_state() -> dict[str, str]:
    global _state_cache
    if _state_cache is not None:
        return _state_cache
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        _state_cache = data if isinstance(data, dict) else {}
    except FileNotFoundError:
        _state_cache = {}
    except Exception as exc:  # don't crash on a malformed state file
        log.warning("could not load state file %s: %s", STATE_FILE, exc)
        _state_cache = {}
    return _state_cache


def save_state(state: dict[str, str]) -> None:
    directory = os.path.dirname(os.path.abspath(STATE_FILE)) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".threads-", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, indent=2)
            fh.write("\n")
        os.replace(tmp_path, STATE_FILE)
    finally:
        try:
            if os.path.exists(tmp_path):
                os.unlink(tmp_path)
        except OSError:
            pass


def read_channel(channel_key: str) -> dict:
    with open(CHANNELS_FILE, "r", encoding="utf-8") as fh:
        registry = json.load(fh)
    entry = registry.get(channel_key)
    if not isinstance(entry, dict) or not entry.get("room_id") or not entry.get("access_token"):
        raise KeyError(channel_key)
    return entry


def matrix_send(entry: dict, body: dict) -> str:
    homeserver = os.environ.get("MATRIX_HOMESERVER", "http://synapse:8008").rstrip("/")
    room = urllib.parse.quote(entry["room_id"], safe="")
    url = f"{homeserver}/_matrix/client/v3/rooms/{room}/send/m.room.message/{uuid.uuid4().hex}"
    data = json.dumps(body).encode("utf-8")
    last_error: Exception | None = None
    for attempt in range(RETRIES + 1):
        req = urllib.request.Request(
            url,
            data=data,
            method="PUT",
            headers={
                "Authorization": f"Bearer {entry['access_token']}",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
                payload = json.loads(resp.read().decode("utf-8") or "{}")
                event_id = payload.get("event_id")
                if not event_id:
                    raise RuntimeError("Matrix response had no event_id")
                return event_id
        except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, RuntimeError) as exc:
            last_error = exc
            if isinstance(exc, urllib.error.HTTPError):
                detail = exc.read().decode("utf-8", "replace")[:300]
                last_error = RuntimeError(f"HTTP {exc.code}: {detail}")
            if attempt < RETRIES:
                time.sleep(0.5 * (2**attempt))
    raise RuntimeError(f"Matrix send failed: {last_error}")


def render_message(title: str, text: str, level: str) -> tuple[str, str]:
    title = (title or "").strip()
    text = (text or "").strip()
    if len(text) > MAX_MESSAGE_CHARS:
        text = text[: MAX_MESSAGE_CHARS - 1] + "…"
    plain_parts = [part for part in (title, text) if part]
    plain = "\n\n".join(plain_parts) or "(empty notification)"

    color = {"info": "#3b82f6", "warning": "#f59e0b", "error": "#ef4444"}.get(
        (level or "info").lower(), "#3b82f6"
    )
    html_parts = []
    if title:
        html_parts.append(f"<b>{html.escape(title)}</b>")
    if text:
        html_parts.append(f'<span style="color:{color}">{html.escape(text).replace(chr(10), "<br>")}</span>')
    return plain, "<br><br>".join(html_parts)


class Handler(BaseHTTPRequestHandler):
    server_version = "matrix-webhook-bridge/1.0"

    def log_message(self, fmt: str, *args) -> None:  # avoid logging query secrets
        log.info("%s - %s", self.address_string(), fmt % args)

    def send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path.split("?", 1)[0] == "/health":
            self.send_json(200, {"ok": True})
            return
        self.send_json(404, {"error": "not found"})

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path != "/notify":
            self.send_json(404, {"error": "not found"})
            return

        params = urllib.parse.parse_qs(parsed.query)
        channel_key = self.headers.get("X-Matrix-Channel") or (params.get("channel") or [""])[0]
        if not channel_key:
            self.send_json(400, {"error": "missing channel (use ?channel=<key> or X-Matrix-Channel header)"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length <= 0 or length > MAX_BODY_BYTES:
            self.send_json(400, {"error": "invalid or too large request body"})
            return
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            if not isinstance(payload, dict):
                raise ValueError("body must be a JSON object")
        except Exception as exc:
            self.send_json(400, {"error": f"invalid JSON body: {exc}"})
            return

        title = str(payload.get("title") or "")
        text = str(payload.get("text") or payload.get("body") or payload.get("message") or "")
        thread_key = str(payload.get("thread_key") or "").strip()
        level = str(payload.get("level") or "info")

        try:
            entry = read_channel(channel_key)
        except KeyError:
            self.send_json(404, {"error": f"unknown channel: {channel_key}"})
            return
        except Exception as exc:
            log.error("failed to read channel registry: %s", exc)
            self.send_json(500, {"error": "channel registry unavailable"})
            return

        plain, formatted = render_message(title, text, level)
        message = {
            "msgtype": "m.text",
            "body": plain,
            "format": "org.matrix.custom.html",
            "formatted_body": formatted,
        }

        try:
            with _state_lock:
                state = load_state()
                state_key = f"{channel_key}|{thread_key}" if thread_key else ""
                root_id = state.get(state_key) if state_key else None
                if root_id:
                    message["m.relates_to"] = {
                        "rel_type": "m.thread",
                        "event_id": root_id,
                        "is_falling_back": True,
                        "m.in_reply_to": {"event_id": root_id},
                    }
                event_id = matrix_send(entry, message)
                if state_key and not root_id:
                    state[state_key] = event_id
                    save_state(state)
        except Exception as exc:
            log.error("notification delivery failed for channel %s: %s", channel_key, exc)
            self.send_json(502, {"error": "delivery failed", "detail": str(exc)[:300]})
            return

        log.info("sent notification channel=%s event_id=%s threaded=%s", channel_key, event_id, bool(thread_key))
        self.send_json(200, {
            "ok": True,
            "channel": channel_key,
            "room_id": entry["room_id"],
            "event_id": event_id,
            "thread_key": thread_key or None,
            "thread_root_event_id": root_id or (event_id if thread_key else None),
        })


def main() -> None:
    load_state()
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    log.info("listening on %s:%s (channels=%s, state=%s)", HOST, PORT, CHANNELS_FILE, STATE_FILE)
    server.serve_forever()


if __name__ == "__main__":
    main()
