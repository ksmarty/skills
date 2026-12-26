#!/usr/bin/env bash
# Send a root message + a threaded reply to a registered Matrix channel.
#
# Usage:
#   ./test-matrix-channel.sh <channel-key> ["message text"]
#
# Environment overrides:
#   HOST_DATA=/home/user/data
#   MATRIX_HS=http://synapse:8008
#   NETWORK=networking_default
#   PY_IMAGE=ask-user-mcp:local
set -euo pipefail

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
}

if [[ $# -lt 1 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 2
fi

KEY="$1"
MESSAGE="${2:-Matrix notification test}"
HOST_DATA="${HOST_DATA:-/home/user/data}"
MATRIX_HS="${MATRIX_HS:-http://synapse:8008}"
NETWORK="${NETWORK:-networking_default}"
PY_IMAGE="${PY_IMAGE:-ask-user-mcp:local}"

command -v docker >/dev/null || { echo "error: docker CLI required" >&2; exit 1; }

export CHANNEL_KEY="$KEY" TEST_MESSAGE="$MESSAGE" MATRIX_HS
docker run --rm -i \
  --network "$NETWORK" \
  --user root \
  -v "${HOST_DATA}:/host" \
  -e CHANNEL_KEY -e TEST_MESSAGE -e MATRIX_HS \
  --entrypoint python "$PY_IMAGE" - <<'PY'
import html
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid

CHANNEL_KEY = os.environ["CHANNEL_KEY"]
MESSAGE = os.environ["TEST_MESSAGE"]
MATRIX_HS = os.environ["MATRIX_HS"].rstrip("/")
REGISTRY_PATH = "/host/notifications/matrix_channels.json"

with open(REGISTRY_PATH, "r", encoding="utf-8") as fh:
    registry = json.load(fh)
entry = registry.get(CHANNEL_KEY)
if not entry:
    print(f"error: channel '{CHANNEL_KEY}' not found in registry", file=sys.stderr)
    sys.exit(1)

room_id = entry["room_id"]
token = entry["access_token"]
room_encoded = urllib.parse.quote(room_id, safe="")


def send(body):
    txn = uuid.uuid4().hex
    req = urllib.request.Request(
        f"{MATRIX_HS}/_matrix/client/v3/rooms/{room_encoded}/send/m.room.message/{txn}",
        data=json.dumps(body).encode("utf-8"),
        method="PUT",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8")).get("event_id")
    except urllib.error.HTTPError as exc:
        print(f"error: HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:500]}", file=sys.stderr)
        sys.exit(1)


escaped = html.escape(MESSAGE).replace("\n", "<br>")
root = send({
    "msgtype": "m.text",
    "body": f"Matrix notification test\n\n{MESSAGE}",
    "format": "org.matrix.custom.html",
    "formatted_body": f"<b>Matrix notification test</b><br><br>{escaped}",
})

reply = send({
    "msgtype": "m.text",
    "body": "Threaded test reply",
    "format": "org.matrix.custom.html",
    "formatted_body": "<i>Threaded test reply</i>",
    "m.relates_to": {
        "rel_type": "m.thread",
        "event_id": root,
        "is_falling_back": True,
        "m.in_reply_to": {"event_id": root},
    },
})

print(json.dumps({
    "channel": CHANNEL_KEY,
    "room_id": room_id,
    "root_event_id": root,
    "thread_reply_event_id": reply,
}, indent=2))
PY
