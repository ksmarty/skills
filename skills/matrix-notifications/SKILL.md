---
name: matrix-notifications
description: Onboard a service, script, or agent workflow to Matrix notifications in this homelab. Use when asked to add Matrix notifications, create a Matrix room or bot for a service, register a notification channel, build or configure a webhook bridge, integrate an app with Matrix, send threaded alerts, or standardize notification formatting and testing.
license: MIT
---

# Matrix service notifications

Use this skill to add a new service (or agent automation) to the homelab's Matrix notification system in a consistent, secure, and testable way. The target setup is one private room and one dedicated bot per notification stream, with every channel recorded in a central registry so apps and bridges discover credentials instead of hard-coding them.

## Homelab facts

- **Homeserver (container network):** `http://synapse:8008`
- **Homeserver (public):** `https://matrix.notato.xyz`
- **Containers:** `synapse`, `matrix-db`; all bridges on Docker network `networking_default`
- **Admin/owner account:** `@kyle:matrix.notato.xyz`
- **Channel registry (source of truth):** `/home/user/data/notifications/matrix_channels.json` (mode `0600`, root-only, contains bot tokens and passwords)
- **Notification compose stack:** `/home/user/data/docker-compose/notifications/docker-compose.yml`
- **Agent access to host data:** use a helper container rather than expecting `/home/user/data` to be mounted in the current container:
  ```bash
  docker run --rm --user root -v /home/user/data:/host --entrypoint sh docker:cli -c '...'
  ```
  Do not bind-mount paths under the agent container's `/tmp`; Docker resolves that against the host's `/tmp`, not the agent's filesystem.

Registry entry shape:

```json
{
  "<channel-key>": {
    "user_id": "@<channel-key>:matrix.notato.xyz",
    "displayname": "Human Friendly Name",
    "room_id": "!roomid:matrix.notato.xyz",
    "room_name": "Room Name",
    "access_token": "<bot access token>",
    "password": "<bot password>"
  }
}
```

Existing channel keys: `uptime-kuma`, `tasktick`, `home-assistant`, `sonarr-radarr`, `typesafe-proxy`. Do not reuse a key or room for a different service.

## Choose the integration pattern

Prefer the least custom code that still gives clean, non-duplicated delivery.

1. **Native Matrix support in the app** — use it if the app has a well-maintained Matrix notification target (for example Uptime Kuma's Matrix notification, Home Assistant's Matrix notify service, or Typesafe Proxy's built-in Matrix support). Point it at the channel's dedicated bot/room from the registry.
2. **Existing bridge** — reuse an existing service bridge if the payload matches:
   - Sonarr/Radarr webhook → threaded episode/movie notifications: `/home/user/data/matrix-notify-bridge/bridge.py`
   - TaskTick interactive reminders and ✅ reactions: `/home/user/data/tasktick-matrix-bridge/bridge.py`
3. **Apprise API** — good for existing Apprise integrations or quick one-way delivery. Apprise runs at `http://apprise-api:8000`; config lives under `/home/user/data/apprise-api/config`. Matrix URL format:
   ```text
   matrix://<bot-access-token>@synapse:8008/<url-encoded-room-id>?discovery=off
   ```
   Read the token and room ID from the registry; never hard-code them. If the service supports tags/users in Apprise, keep the file's existing structure and add the Matrix URL only where intended to avoid duplicate notifications.
4. **New custom webhook bridge** — use when the payload needs formatting, grouping/threading, dedupe, or state. Start from [`assets/matrix_webhook_bridge.py`](assets/matrix_webhook_bridge.py), put it in a service-owned directory under `/home/user/data/<service>-matrix-bridge/`, and deploy it in the notifications compose stack (or the service's compose) on `networking_default` with a read-only registry mount:
   ```yaml
   volumes:
     - /home/user/data/<service>-matrix-bridge:/app
     - /home/user/data/notifications:/notifications:ro
   environment:
     CHANNELS_FILE: /notifications/matrix_channels.json
     STATE_FILE: /app/state.json
     PORT: "8080"
   ```

Before adding a second delivery path for a service that already notifies somewhere (Home Assistant, Apprise, email, etc.), confirm the user wants both paths; otherwise you will create duplicate alerts.

## Standard onboarding workflow

1. **Check existing channels** and confirm the key is unused:
   ```bash
   docker run --rm --user root -v /home/user/data:/host --entrypoint python ask-user-mcp:local -c 'import json; print("\n".join(json.load(open("/host/notifications/matrix_channels.json")).keys()))'
   ```
   (Use any local Python image if `ask-user-mcp:local` is not available; `docker:cli` has no Python.)

2. **Provision the bot and room** with the helper script (run from this skill directory on a machine with Docker access):
   ```bash
   ./scripts/create-matrix-channel.sh <channel-key> "<Display Name>" "<Room Name>" "<Room topic>"
   ```
   The script:
   - refuses to overwrite an existing registry key;
   - creates or updates `@<channel-key>:matrix.notato.xyz` via the Synapse admin API;
   - creates a private, non-federated room and sets name/topic;
   - invites and joins `@kyle:matrix.notato.xyz`;
   - backs up the registry and atomically writes the new entry with mode `0600`.

   Choose a short lowercase kebab-case key (letters, digits, `.`, `_`, `-`). The bot localpart uses the same value.

3. **Wire up the service** using the channel key:
   - Mount the registry read-only into the container and read credentials at runtime.
   - If the app needs literal config values, read them from the registry once and enter them in the app's own encrypted/secret configuration; do not commit them or paste them into logs.
   - Ensure the app/bridge is attached to `networking_default` so it can reach `http://synapse:8008`.
   - If the service is stateful or sends multiple updates for one item, implement the thread contract below.

4. **Use the standard message format**:
   - Prefer HTML + plain-text fallback:
     - `msgtype`: `m.text`
     - `body`: plain-text fallback
     - `format`: `org.matrix.custom.html`
     - `formatted_body`: escaped HTML (`<b>`, `<code>`, `<ul>`, etc.)
   - Put a human-readable title/heading in the root message.
   - Escape all service-provided text with HTML escaping. Truncate long payloads (for example 4,000 chars) and redact obvious secrets (tokens, passwords, `Authorization` headers, API keys) before sending.
   - Keep messages concise; include the event type/status and the important identifiers (show + episode, movie, service name, etc.).

5. **Threading contract** (for follow-up/related events):
   - First event for a group: send a normal room message as the thread root, save the returned `event_id`.
   - Later events for the same group: send with:
     ```json
     {
       "m.relates_to": {
         "rel_type": "m.thread",
         "event_id": "<root_event_id>",
         "is_falling_back": true,
         "m.in_reply_to": { "event_id": "<root_event_id>" }
       }
     }
     ```
   - Persist the `group_key -> root_event_id` map in a state JSON file (`temp file + atomic rename`), and load it on startup. Prune old entries eventually.
   - Group keys should be stable and scoped by service, e.g. `sonarr:<series-id>:season:<season-number>`, `radarr:<movie-id>`, `service:<entity-id>`.
   - Use a unique transaction ID for every send (`uuid4().hex`).

6. **Sending basics**:
   - Matrix CS API v3 uses **PUT** for send:
     ```text
     PUT {homeserver}/_matrix/client/v3/rooms/{urlencoded-room-id}/send/m.room.message/{txnId}
     Authorization: Bearer <bot-access-token>
     Content-Type: application/json
     ```
     Do not use `POST`; Matrix will reject it.
   - URL-encode the room ID (`!` and `:` especially).
   - For edits, use `m.relates_to` with `rel_type: "m.replace"` and include `m.new_content` (and keep the original event's `m.relates_to` if it was a thread reply).
   - For interactive reactions (like TaskTick habits), verify the reaction event sender/content, update the message in place without removing existing reactions, and persist processed event IDs to avoid double-handling.
   - For bot clients using sync, pass room filters as a list (never an object) to avoid historical-message replay.

7. **Make delivery non-blocking and resilient**:
   - In request paths, enqueue sends with a bounded queue/background worker, timeouts (e.g. 8–10s), and bounded retries with backoff.
   - Never let a Matrix outage fail the originating webhook/request or trigger a retry storm.
   - Log failures without logging tokens, room secrets, or message bodies containing sensitive data.

8. **Verify**:
   ```bash
   ./scripts/test-matrix-channel.sh <channel-key> "Onboarding test from <service>"
   ```
   This sends a root message plus a threaded reply and prints the event IDs. Confirm:
   - both messages appear in the intended room for `@kyle`;
   - the second message threads under the first;
   - the service's own test path (webhook test button, test notification, or app CLI) also lands in the room;
   - container logs show no errors and no secrets;
   - the registry file still parses and has mode `0600`.

   Also test the failure path when practical (e.g. stop the bridge, confirm the source service remains healthy; restart and confirm queued/new events deliver).

## Files in this skill

- `scripts/create-matrix-channel.sh` — provision a bot + private room + registry entry.
- `scripts/test-matrix-channel.sh` — send a root + threaded test message via a channel entry.
- `assets/matrix_webhook_bridge.py` — stdlib-only starter webhook bridge (single endpoint, optional thread grouping).
- `references/homelab-map.md` — exact paths, containers, and existing implementation references.
- `references/matrix-format.md` — payload examples for root messages, threaded replies, and edits.

## Hard rules

- Never commit, print, or paste registry `access_token` or `password` values into chat logs, repos, or docs.
- Use one dedicated bot per channel; do not use the legacy `@zeroclaw` bot for new integrations unless the user explicitly asks.
- Leave the registry owned by root with mode `0600`; mount it read-only in bridges.
- Back up any existing DB/config file before changing a running service; keep backups under `/home/user/data/backups/`.
- Do not add a Matrix integration to `/health`, `/v1/models`, or internal API endpoints unless the user explicitly wants request-level notifications.
- Prefer small, standard-library Python bridges (or existing images like `ask-user-mcp:local`) when adding a new bridge; avoid adding new runtime dependencies for a simple webhook.
