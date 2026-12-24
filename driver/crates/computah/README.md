# `computah`

The macOS driver behind Clanker. It reads other apps' windows through the accessibility API, takes screenshots of them, and clicks and types in them, in the background where it can. Apple silicon only.

## Parts

- **`SurfaceDriver`** (`src/driver.rs`): what the engine needs from the desktop. `MacOsDriver` (`src/platform/macos/`) is the real one; tests bring their own.
- **`ComputerEngine`** (`src/engine/`): leases on apps, snapshots and their element tokens, the foreground reservation, and the rules no action may break (passwords, codes and payment fields, blocked apps, dangerous shortcuts, the person's clipboard).
- **`NdjsonServer`** (`src/server.rs`): one JSON request per line on stdin, one reply per line on stdout, up to 1 MiB a line. `stop`, `end_foreground`, `health` and `displays` are answered at once and never wait behind a slow action.
- **Foreground lock** (`src/platform/foreground_lease.rs`): a `flock` in `~/Library/Application Support/Computah/`, so two helpers never fight over the front. The kernel lets go of it if a helper dies.

## Protocol

```json
{"request_id":"1","method":"displays","params":{}}
{"type":"result","request_id":"1","ok":true,"result":[...]}
```

Methods: `health`, `displays`, `apps`, `windows`, `start`, `observe`, `act`, `foreground`, `end_foreground`, `stop`, `shutdown`.

Actions: `click`, `hover`, `choose_option`, `type_text`, `press_key`, `scroll`, `drag`.

Events nobody asked for (`foreground_ended`, `lease_stopped`, `shutdown_ack`) arrive as `{"type":"event",...}`.

The app starts the helper with `--attended`: a person is watching, so `cmd+space` is allowed in the foreground, and focus stays where an action leaves it. The helper exits when stdin closes, on SIGTERM or SIGINT, or after five idle minutes without a lease.

## Tests

`scripts/check.py driver` runs them all; none types, moves the pointer or shows a window. `tests/macos_live.rs` does, so it is ignored unless asked for, and wants a Mac nobody is using.
