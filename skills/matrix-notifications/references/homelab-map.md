# Homelab Matrix notification map

## Core services

| Thing | Location |
| --- | --- |
| Synapse container | `synapse` (internal URL `http://synapse:8008`, public `https://matrix.notato.xyz`) |
| Synapse Postgres | container `matrix-db`, user/db `synapse` |
| Owner account | `@kyle:matrix.notato.xyz` |
| Bot/room registry | `/home/user/data/notifications/matrix_channels.json` |
| Notification compose stack | `/home/user/data/docker-compose/notifications/docker-compose.yml` |
| Backup directory | `/home/user/data/backups/` |

Registry keys in use: `uptime-kuma`, `tasktick`, `home-assistant`, `sonarr-radarr`, `typesafe-proxy`. Each has its own bot user and private room. Credentials in that file are live secrets: never print or commit them.

## Existing implementations to reuse or study

- **Sonarr / Radarr threaded webhook bridge**
  - Code: `/home/user/data/matrix-notify-bridge/bridge.py`
  - State: `/home/user/data/matrix-notify-bridge/state.json`
  - Compose service: `matrix-notify-bridge` in `/home/user/data/docker-compose/notifications/docker-compose.yml`
  - Pattern: webhook endpoint per service; group by series+season or movie; first event is thread root, subsequent events reply in thread.
- **TaskTick interactive bridge**
  - Code: `/home/user/data/tasktick-matrix-bridge/bridge.py`
  - Config/state: `/home/user/data/tasktick-matrix-bridge/config.json`, `state.json`
  - Compose service: `tasktick-matrix-bridge` (health endpoint `/health`)
  - Pattern: Apprise → bridge HTTP; HTML rendering; habit reminder pre-reaction ✅; reaction handling and in-place message updates; persistent state.
- **Uptime Kuma**
  - Uses the registry room for `uptime-kuma`; check Uptime Kuma settings → Notifications → Matrix notification target. Kuma's Matrix provider uses Matrix CS API v3 send.
- **Typesafe Proxy**
  - Built-in Matrix notifications; compose env points at `MATRIX_CHANNELS_FILE=/notifications/matrix_channels.json` and `MATRIX_CHANNEL_KEY=typesafe-proxy` in `/home/user/data/docker-compose/ha_voice/docker-compose.yml`.
- **Apprise API**
  - Container `apprise-api` (`http://apprise-api:8000`), config tree `/home/user/data/apprise-api/config`.
  - Store files are keyed by Apprise key and may be in `/home/user/data/apprise-api/config/...`; existing app configs (Sonarr/Radarr, TaskTick, etc.) have their own keys. Use `/details/<key>` or the Apprise UI to inspect attachment targets without printing secrets.
  - Matrix URL: `matrix://<bot-token>@synapse:8008/<urlencoded-room-id>?discovery=off`. Ensure only one path to Matrix per event if you don't want duplicates.

## Compose/deployment conventions

- Containers that talk to Synapse must join external network `networking_default`.
- Bridge images in use: `ask-user-mcp:local` (Python 3.12 stdlib, no extra packages); entrypoint `["python", "/app/bridge.py"]`; run `user: "0:0"` when the registry mount is root-owned `0600`.
- Mount `/home/user/data/notifications:/notifications:ro` and set `CHANNELS_FILE=/notifications/matrix_channels.json`. Do not bake tokens into compose env or images.
- Keep service app data in `/home/user/data/<service>/`; keep bridge state in `/home/user/data/<service>-matrix-bridge/state.json`.
- Use `restart: unless-stopped` and a healthcheck (`GET /health`) for HTTP bridges.
- Back up anything you edit before recreating a container: `/home/user/data/backups/<name>-<timestamp>/`.

## Agent-container gotchas

- Host files live under `/home/user/data` on the host, not necessarily inside the agent container. Use:
  ```bash
  docker run --rm --user root -v /home/user/data:/host --entrypoint sh docker:cli -c '...'
  ```
- Do **not** bind-mount paths from the agent container's `/tmp`: Docker interprets them against the host's `/tmp`, which caused empty directories/mistakes in the past.
- When using a heredoc with `docker run`, pass `-i`; otherwise stdin is closed.
- `docker exec` into containers on `networking_default` is usually easier than exposing ports on the host, and it keeps Synapse internal traffic off public interfaces.
