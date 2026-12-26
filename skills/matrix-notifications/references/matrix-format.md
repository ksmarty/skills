# Matrix message formatting examples

## Standalone message

```json
{
  "msgtype": "m.text",
  "body": "Uptime Kuma: Plex is DOWN\n\nPlex did not respond to its health check.",
  "format": "org.matrix.custom.html",
  "formatted_body": "<b>Uptime Kuma: Plex is DOWN</b><br><br>Plex did not respond to its health check."
}
```

Send to:

```text
PUT {homeserver}/_matrix/client/v3/rooms/{urlencoded-room-id}/send/m.room.message/{unique-txn-id}
Authorization: Bearer {bot-access-token}
Content-Type: application/json
```

Never use `POST` for `send/m.room.message`.

## Threaded reply

First event (root) is a normal message; save its returned `event_id` as `root_id`. For
follow-up events in the same group:

```json
{
  "msgtype": "m.text",
  "body": "Downloaded: Severance S02E01 — 1080p WEB-DL",
  "format": "org.matrix.custom.html",
  "formatted_body": "<b>Downloaded</b><br>Severance S02E01 — 1080p WEB-DL",
  "m.relates_to": {
    "rel_type": "m.thread",
    "event_id": "$root_event_id",
    "is_falling_back": true,
    "m.in_reply_to": {
      "event_id": "$root_event_id"
    }
  }
}
```

## Edit a message

Use `m.replace` with `m.new_content` (include the thread relation if the original
message was a thread reply):

```json
{
  "msgtype": "m.text",
  "body": "* TaskTick: Habit completed ✅",
  "format": "org.matrix.custom.html",
  "formatted_body": "<b>TaskTick: Habit completed</b> ✅",
  "m.relates_to": {
    "rel_type": "m.replace",
    "event_id": "$original_event_id"
  },
  "m.new_content": {
    "msgtype": "m.text",
    "body": "TaskTick: Habit completed ✅",
    "format": "org.matrix.custom.html",
    "formatted_body": "<b>TaskTick: Habit completed</b> ✅"
  }
}
```

Edit URLs use `PUT .../rooms/{room}/send/m.room.message/{txn}` with the `m.replace`
relation on the original event.

## Reaction-based commands

For interactive reminders where the user taps ✅ in a Matrix client:

1. Send the reminder and pre-add a ✅ reaction from the bot.
2. Watch for `m.reaction` events where `m.relates_to.rel_type == "m.annotation"`.
3. Verify the sender is the expected owner and the key matches.
4. Update the original message in place with an edit, preserving existing reactions.
5. Persist processed reaction event IDs so replay/duplicate events do not double-apply.

## Safety limits

- Escape Matrix HTML from untrusted sources with `html.escape`.
- Truncate long bodies (e.g. around 4,000 characters) and link to full logs/details.
- Redact tokens/passwords/API keys before sending or logging.
- Use one unique transaction ID per send; retries with the same transaction ID are
  idempotent on Matrix.
