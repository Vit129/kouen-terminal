# Kouen Usage

Getting started guide. For deep dives, follow the links at the bottom.

## 1. Install Kouen

This fork does not publish a downloadable `.dmg`; build from source (Apple silicon, macOS 15+, Xcode 16+).

### Option A: Install into `/Applications` (normal use)

```bash
git clone https://github.com/Vit129/kouen-terminal.git && cd kouen-terminal
make install-graceful
```

Builds first, then installs to `/Applications/Kouen.app` and opens it. Session state is kept, and the daemon is restarted only when the IPC protocol changed, so running agents survive an update. If the running daemon is on an older build, run `kouen-cli install` when nothing important is running to reload it.

### Option B: Preview build (dev/test)

```bash
make preview        # isolated build, separate state
make preview-stop
make preview-clean
```

### Option C: Interactive menu

```bash
make start
```

Opens a menu to preview, bump version, or run a full release cycle (`Scripts/full-cycle.sh`; see [RELEASE.md](RELEASE.md)).

On launch Kouen compares the newest `v*` release tag on `origin` against the running version (`KouenVersion.short`) and, on a clean `main` checkout, asks whether to `git pull` and rebuild when a newer release exists — never automatically. The root `version.json` is kept only as a one-time bridge so pre-tag-compare installs pick up this update.

## 2. Install The CLI On PATH

```bash
/Applications/Kouen.app/Contents/MacOS/kouen-cli install
# or from a local build:
.build/release/kouen-cli install
```

Add to shell profile if prompted:

```bash
export PATH="$HOME/Library/Application Support/Kouen/bin:$PATH"
```

Verify:

```bash
kouen-cli doctor
kouen-cli ping
```

## 3. Sessions, Prefix And Status Line

Kouen has one behavior. Sessions survive a clean quit, and agent detection and notifications are
always on. Open **Settings → Terminal** to turn on the **Command prefix** (off by default) and to
set **Show status line**.

→ [MODES.md](MODES.md)

## 4. Agent Notifications

```bash
kouen-cli install-hooks claude-code
kouen-cli install-hooks codex
kouen-cli install-hooks cursor
```

`⌘⌃I` opens the notifications inbox.

→ [agent-hooks/README.md](agent-hooks/README.md)

### Steering agents from a phone

- **Vendor remote-control (default):** `agentSessionModes` in `settings.json` defaults to `remote-control` for Claude Code (`claude --remote-control`), Antigravity (`agy --remote-control` + `agy remote-control start`), and Codex (`codex remote-control start`). Sign in to each CLI once on the Mac and sessions appear in **Claude mobile**, **Antigravity web**, or **Codex in ChatGPT**.
- **Back at the Mac:** a job started from the phone has a row in the sidebar, in the project it works in, marked **Claude rc** or **agy rc** (agy: last 7 days). One outside every project and group is at the end under "From your phone". Click it to read, **Continue here** to open it in a terminal; that session then takes the place of the row, which comes back only when the job goes on without it. A Claude job stays in the list on the phone, where you can archive it.
## 5. Recommended Shell Tools

```bash
brew install zoxide fzf ripgrep bat
```

Add to `~/.zshrc`:

```bash
eval "$(zoxide init zsh)"
source <(fzf --zsh)
```

| Tool | Kouen integration |
|------|---------------------|
| `zoxide` | `⌘P` lists its folders (↩ cd · ⌘↩ new session) |
| `fzf` | `ctrl+r` history · `ctrl+t` file pick |
| `ripgrep` | `:grep` uses rg when available |
| `bat` | Better `cat` output in terminal |

`⌘P` also finds saved command Recipes (run immediately or send to Composer).

## 6. Troubleshooting

| Problem | Try |
|---|---|
| CLI cannot find daemon | `kouen-cli doctor`, relaunch Kouen |
| CLI version differs from daemon | `kouen-cli install` (reloads the daemon; running tasks stay alive until then) |
| Preview app is stale | `make preview-stop && make preview-clean && make preview` |
| Agent hook silent | Check `kouen-cli doctor` + `KOUEN_SURFACE` + agent guide |

## More Docs

- [COMMANDS.md](COMMANDS.md) — full CLI command reference
- [KEYBINDINGS.md](KEYBINDINGS.md) — shortcuts, IDE workflow, vi ex commands
- [MODES.md](MODES.md) — sessions, persistence, prefix key and status line in detail
- [MULTIPLEXER_GUIDE.md](MULTIPLEXER_GUIDE.md) — panes, copy mode, remote/headless
- [MIGRATION.md](MIGRATION.md) — migrating from tmux
- [shell-integration/README.md](shell-integration/README.md) — prompt marks, shell snippets
- [agent-hooks/README.md](agent-hooks/README.md) — per-agent notification setup
