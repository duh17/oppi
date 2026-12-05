# Review server

`scripts/review-server/review-server.ts` runs a second Oppi server for review and demos that shares no state with the owner's own server. It runs on macOS and Linux; `oppi-review.service` and `oppi-review.env.example` beside it are the systemd unit and environment templates for a Linux host.

## Commands

Run from a checkout with a built server (`npm run build` in `server/`), or pass `--server <dist/src/cli.js>`. Every command takes `--root <dir>` (or `OPPI_REVIEW_ROOT`, default `~/.local/share/oppi-review`).

```sh
bun scripts/review-server/review-server.ts start [--port 7750] [--host 0.0.0.0] [--seed <path>]… [--auth-from-env anthropic=ANTHROPIC_API_KEY]
bun scripts/review-server/review-server.ts status              # exit 1 unless the pid is this root's server and /health answers
bun scripts/review-server/review-server.ts pair -- "Reviewer" --ttl 1h --json
bun scripts/review-server/review-server.ts oppi -- extensions list
eval "$(bun scripts/review-server/review-server.ts env)"       # in a subshell: it moves HOME
bun scripts/review-server/review-server.ts reset [--no-start]   # stop, delete the root, re-create, start, re-seed
bun scripts/review-server/review-server.ts stop
```

- `start` detaches the server from the shell; no LaunchAgent or systemd user service is involved. `run` is the foreground form the systemd unit uses. A fresh root gets port 7750, host `127.0.0.1`, self-signed TLS, push off, `fileEditing.hostFiles` off, Live Streams RTMP on a free port (the owner's server holds 1935), and Durable Sessions on, since plugins reach only durable sessions.
- Never run `oppi server install|stop|restart|uninstall|status` for this instance: those act on the owner's fixed LaunchAgent or systemd unit. `oppi status` and every socket command do follow `OPPI_DATA_DIR`.
- `reset` and `start` refuse a non-empty root without `review.json`, so a mistyped `--root` is never deleted.

## Seeds

A seed is an executable (shebang) listed in the root's `review.json` (`--seed` or `OPPI_REVIEW_SEEDS` add to it; `reset` keeps the list). After the server first answers `/health` on a fresh root, each seed runs once in order, in its own directory, with `HOME`, `OPPI_DATA_DIR`, `PI_CODING_AGENT_DIR`, `OPPI_LOCAL_SESSIONS_ROOT`, `OPPI_REVIEW_ROOT`, `OPPI_REVIEW_PORT` and `OPPI_REVIEW_WORKSPACES` set and the instance's `oppi` first on `PATH`. A seed links plugins into `$PI_CODING_AGENT_DIR/plugins` and creates workspaces under `$OPPI_REVIEW_WORKSPACES`. A failing seed leaves `seededAt` unset, so the next `start` runs every seed again: seeds must be idempotent.

## Model access

- `--auth-from-env <provider>=<VAR>` (or `OPPI_REVIEW_AUTH_FROM_ENV`) writes one API key from the environment into the instance's `auth.json` (mode 0600), as `server/e2e/model-lane.ts` does; it prints only the provider name. The spec, never the key, is kept in `review.json`.
- Or sign in to a provider from the app paired with the instance: that login lands in the instance's own `auth.json`.
- Never copy the owner's `~/.pi/agent/auth.json`: its OAuth refresh tokens rotate on use, and two holders log each other out.

## Isolation

Every path lives under the root, with `HOME=<root>/home`, so code that hard-codes the home directory (Pi's `~/.agents/skills`, `server/src/skills.ts`, `server/src/local-sessions.ts`, `server/src/mobile-renderer.ts`, default runtime PATH entries) also lands inside it.

| Leak | Closed by |
|------|-----------|
| Server state, config, tokens, TLS, socket | `OPPI_DATA_DIR=<root>/home/.config/oppi`; socket at `<dataDir>/run/oppi.sock` |
| Pi auth, models, settings, plugins, skills, sessions | `PI_CODING_AGENT_DIR=<root>/home/.pi/agent` |
| Local session import (`~/.pi/agent/sessions`) | `OPPI_LOCAL_SESSIONS_ROOT` |
| A session's `oppi` driving the owner's server | `runtimeEnv` carries the instance variables; `<root>/bin/oppi` is first on the runtime PATH and sets them itself |
| `~/.agents/skills`, `~/.ssh`, git config, other home dotfiles | `HOME=<root>/home` |
| Provider keys, `OPPI_*`, `PI_*`, `SSH_AUTH_SOCK`, `XDG_*` from the launching shell | the server gets only `PATH`, locale, `TERM`, `TMPDIR`, `TZ`, `USER`, `LOGNAME`, `SHELL` |
| Host Rex (`/Applications/Rex.app`) | a failing `rex` stub in `<root>/bin` |
| Bonjour advertisement next to the owner's server | `OPPI_BONJOUR=0` |

Not isolated:

- **The OS user.** The server and its sessions run as the launching user: a session's `bash` can read the owner's files by absolute path. On a shared host, run it as a dedicated account (the systemd unit's `User=`).
- **Ancestor context.** Pi reads `AGENTS.md`/`CLAUDE.md` in every ancestor of a session's cwd, and a trusted workspace reads `.agents/skills` in each ancestor up to the git root. `start` warns when an ancestor of `<root>/home` has one; on a Mac whose home has `~/.agents/skills` or a repo, use a root outside the home, such as `/Users/Shared/oppi-review`.
- **Machine-wide resources:** ports, `TMPDIR`, the toolchain on `PATH` (node, git, bun), the Tailscale daemon (same-user Tailscale pairing stays on), and the macOS keychain.
