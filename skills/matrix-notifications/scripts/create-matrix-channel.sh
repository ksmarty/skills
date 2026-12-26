#!/usr/bin/env bash
# Provision a dedicated Matrix bot + private room and register the channel.
#
# Usage:
#   ./create-matrix-channel.sh <channel-key> "<Display Name>" "<Room Name>" ["<Topic>"]
#
# Environment overrides:
#   HOST_DATA=/home/user/data
#   MATRIX_DOMAIN=matrix.notato.xyz
#   MATRIX_HS=http://synapse:8008
#   MATRIX_DB_CONTAINER=matrix-db
#   POSTGRES_USER=synapse
#   POSTGRES_DB=synapse
#   NETWORK=networking_default
#   PY_IMAGE=ask-user-mcp:local       # any image with python 3 + stdlib
#   OWNER_USER=@kyle:matrix.notato.xyz
set -euo pipefail

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
}

if [[ $# -lt 3 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 2
fi

KEY="$1"
DISPLAY_NAME="$2"
ROOM_NAME="$3"
TOPIC="${4:-Notifications from ${DISPLAY_NAME}}"

if [[ ! "$KEY" =~ ^[a-z0-9][a-z0-9._-]{0,49}$ ]]; then
  echo "error: channel key must be 1-50 lowercase chars: a-z, 0-9, '.', '_', '-' and start alphanumeric" >&2
  exit 2
fi
[[ -n "$DISPLAY_NAME" && -n "$ROOM_NAME" ]] || { echo "error: display/room name must not be empty" >&2; exit 2; }

HOST_DATA="${HOST_DATA:-/home/user/data}"
MATRIX_DOMAIN="${MATRIX_DOMAIN:-matrix.notato.xyz}"
MATRIX_HS="${MATRIX_HS:-http://synapse:8008}"
MATRIX_DB_CONTAINER="${MATRIX_DB_CONTAINER:-matrix-db}"
POSTGRES_USER="${POSTGRES_USER:-synapse}"
POSTGRES_DB="${POSTGRES_DB:-synapse}"
NETWORK="${NETWORK:-networking_default}"
PY_IMAGE="${PY_IMAGE:-ask-user-mcp:local}"
OWNER_USER="${OWNER_USER:-@kyle:matrix.notato.xyz}"

command -v docker >/dev/null || { echo "error: docker CLI required" >&2; exit 1; }

# Fetch a Synapse admin token for the owner account from the database.
ADMIN_TOKEN="$(docker exec "$MATRIX_DB_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
  "select token from access_tokens where user_id='${OWNER_USER}' order by id desc limit 1;" 2>/dev/null | tr -d '[:space:]')"
if [[ -z "$ADMIN_TOKEN" ]]; then
  echo "error: could not read a Synapse admin token for ${OWNER_USER} from ${MATRIX_DB_CONTAINER}" >&2
  exit 1
fi

export CHANNEL_KEY="$KEY" DISPLAY_NAME ROOM_NAME TOPIC ADMIN_TOKEN MATRIX_DOMAIN MATRIX_HS OWNER_USER

docker run --rm -i \
  --network "$NETWORK" \
  --user root \
  -v "${HOST_DATA}:/host" \
  -e CHANNEL_KEY -e DISPLAY_NAME -e ROOM_NAME -e TOPIC -e ADMIN_TOKEN \
  -e MATRIX_DOMAIN -e MATRIX_HS -e OWNER_USER \
  --entrypoint python "$PY_IMAGE" - <<'PY'
import json
import os
import secrets
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

CHANNEL_KEY = os.environ["CHANNEL_KEY"]
DISPLAY_NAME = os.environ["DISPLAY_NAME"]
ROOM_NAME = os.environ["ROOM_NAME"]
TOPIC = os.environ["TOPIC"]
ADMIN_TOKEN = os.environ["ADMIN_TOKEN"]
MATRIX_DOMAIN = os.environ["MATRIX_DOMAIN"]
MATRIX_HS = os.environ["MATRIX_HS"].rstrip("/")
OWNER_USER = os.environ["OWNER_USER"]

REGISTRY_PATH = "/host/notifications/matrix_channels.json"
USER_ID = f"@{CHANNEL_KEY}:{MATRIX_DOMAIN}"


def fail(message):
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


def request(method, path, body=None, token=None, ok=(200, 201)):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body or {}).encode("utf-8")
    req = urllib.request.Request(MATRIX_HS + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            raw = resp.read()
            status = resp.status
            payload = json.loads(raw.decode("utf-8")) if raw else {}
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:500]
        raise RuntimeError(f"{method} {path} -> HTTP {exc.code}: {detail}") from None
    if status not in ok:
        raise RuntimeError(f"{method} {path} -> HTTP {status}: {payload}")
    return payload


# Refuse to overwrite an existing channel before touching Synapse.
try:
    with open(REGISTRY_PATH, "r", encoding="utf-8") as fh:
        registry = json.load(fh)
except FileNotFoundError:
    fail(f"registry not found: {REGISTRY_PATH} (expected under {REGISTRY_PATH})")
except json.JSONDecodeError as exc:
    fail(f"registry is not valid JSON: {exc}")

if CHANNEL_KEY in registry:
    fail(f"channel '{CHANNEL_KEY}' already exists in the registry; choose a new key")

password = secrets.token_urlsafe(24)

try:
    # Synapse admin API creates the user or updates it if it already exists.
    user_encoded = urllib.parse.quote(USER_ID, safe="")
    request("PUT", f"/_synapse/admin/v2/users/{user_encoded}", {
        "password": password,
        "displayname": DISPLAY_NAME,
        "admin": False,
        "deactivated": False,
    }, token=ADMIN_TOKEN)

    login = request("POST", "/_matrix/client/v3/login", {
        "type": "m.login.password",
        "identifier": {"type": "m.id.user", "user": USER_ID},
        "password": password,
        "device_id": f"onboard-{uuid.uuid4().hex[:10]}",
    })
    bot_token = login.get("access_token")
    if not bot_token:
        raise RuntimeError(f"login for {USER_ID} returned no access_token")

    created = request("POST", "/_matrix/client/v3/createRoom", {
        "name": ROOM_NAME,
        "topic": TOPIC,
        "preset": "private_chat",
        "visibility": "private",
        "invite": [OWNER_USER],
        "creation_content": {"m.federate": False},
        "initial_state": [
            {"type": "m.room.guest_access", "state_key": "", "content": {"guest_access": "forbidden"}},
            {"type": "m.room.history_visibility", "state_key": "", "content": {"history_visibility": "shared"}},
        ],
    }, token=bot_token)
    room_id = created.get("room_id")
    if not room_id:
        raise RuntimeError(f"createRoom returned no room_id: {created}")

    # Accept the room invite as the owner. ADMIN_TOKEN is an access token for OWNER_USER.
    room_encoded = urllib.parse.quote(room_id, safe="")
    request("POST", f"/_matrix/client/v3/join/{room_encoded}", {}, token=ADMIN_TOKEN)
except RuntimeError as exc:
    print(f"error: {exc}", file=sys.stderr)
    sys.exit(1)

entry = {
    "user_id": USER_ID,
    "displayname": DISPLAY_NAME,
    "room_id": room_id,
    "room_name": ROOM_NAME,
    "access_token": bot_token,
    "password": password,
}

# Back up then atomically update the registry, preserving restrictive permissions.
backup_dir = "/host/backups"
os.makedirs(backup_dir, exist_ok=True)
stamp = time.strftime("%Y%m%d-%H%M%S")
backup_path = os.path.join(backup_dir, f"matrix_channels-pre-{CHANNEL_KEY}-{stamp}.json")
shutil.copy2(REGISTRY_PATH, backup_path)
os.chmod(backup_path, 0o600)

registry[CHANNEL_KEY] = entry
tmp_path = f"{REGISTRY_PATH}.{os.getpid()}.tmp"
with open(tmp_path, "w", encoding="utf-8") as fh:
    json.dump(registry, fh, indent=2)
    fh.write("\n")
os.chmod(tmp_path, 0o600)
os.replace(tmp_path, REGISTRY_PATH)

print(json.dumps({
    "channel": CHANNEL_KEY,
    "user_id": USER_ID,
    "room_id": room_id,
    "room_name": ROOM_NAME,
    "topic": TOPIC,
    "registry": REGISTRY_PATH,
    "backup": backup_path,
}, indent=2))
PY
