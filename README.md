# pi-sandbox

Run the [pi coding agent](https://www.npmjs.com/package/@earendil-works/pi-coding-agent)
inside a podman container. The host stays clean — pi and its dependencies live in
the image, your project is bind-mounted in, and agent state (login, sessions,
settings) persists in named volumes that survive rebuilds.

## Setup (once)

Requires podman.

```sh
./pi_setup.sh   # symlink pi onto PATH, bash completion, build image if missing
exec bash       # pick up completion in the current shell
```

Put your API key in `.env` (git-ignored):

```
OPENROUTER_API_KEY=sk-or-...
```

## Usage

```sh
pi              # interactive pi session for the current directory
pi build        # rebuild the pi-sandbox image, then prune dangling images
pi help         # wrapper help (subcommands, state layout, examples)
pi -r           # resume: session selector for this project (Tab = all projects)
pi -c           # continue this project's most recent session
pi -p "prompt"  # one-shot non-interactive prompt
```

Anything other than `build`/`help` is passed through to the real pi inside the
container — `pi --help` shows pi's own CLI help.

## How it works

- **Ephemeral containers.** Every `pi` invocation is `podman run --rm`; nothing
  accumulates. The image is code, volumes are state.
- **Real-path mount.** The current directory is mounted at the same path inside
  the container (`-v "$PWD:$PWD" -w "$PWD"`), so sessions are stored per host
  directory — `pi -r` only offers this project's sessions.
- **Named containers.** Each run is `pi-<project>-<pid>` (name and hostname).
- **Self-cleaning builds.** `pi build` prunes dangling images left by the
  previous build; tagged images are never touched.

### State

| Location | Holds | Survives |
|---|---|---|
| `pi-agent-home` volume | auth, sessions, settings | rebuilds & container exits |
| `pi-npm-global` volume | runtime-installed npm globals | rebuilds & container exits |
| host bind mount | your project files | everything |

Sessions live under `sessions/--<encoded-host-path>--/` inside the
`pi-agent-home` volume, one bucket per project directory.

## Run inside tmux

tmux can report `Shift+Enter`, `Ctrl+Enter`, and plain `Enter` as the same key.
Enable extended keys so pi can distinguish them (see pi's `docs/tmux.md` and
[issue #5188](https://github.com/earendil-works/pi/issues/5188)):

```tmux
set -g extended-keys on
set -g extended-keys-format csi-u   # tmux 3.5+; omit on 3.2-3.4
```

Applies server-wide — restart the tmux server (`tmux kill-server`) after changing it.
Verify: Shift+Enter inserts a newline, Enter submits. Without this, paste of multiline
text can leak raw key sequences like `[27;5;106~` into the input.

## Backup

History lives only in this directory until you add a remote:

```sh
git remote add origin <url> && git push -u origin master
```

## Files

| File | Purpose |
|---|---|
| `pi.sh` | the wrapper — build/run/help/completion |
| `pi_setup.sh` | idempotent one-time bootstrap |
| `Dockerfile.pi` | node:24-bookworm-slim + pi (version pinned) |
| `.env` | API keys, passed via `podman --env-file` |
