# Sessions, prefix key and status line

Kouen is one terminal. There are no experience modes: every install has the same session core,
agent workspace features, panes, and copy mode. Older settings files that named a mode keep
loading.

| Feature | Default | Where to change it |
|---|---|---|
| Sessions survive a clean quit | On | Settings → Terminal → "Keep sessions running after the window closes" |
| Agent detection, notifications, jump-to-agent | On | Always on |
| Command prefix (`Ctrl-A` by default) | Off | Settings → Terminal → Command prefix |
| Status line | On | Settings → Terminal → Show status line |

Older settings files: an explicit prefix choice is kept. A prefix that was on "Auto" in the old
picker now loads as Off, so turn it on once in Settings → Terminal. Users who were on the old
Plain mode get "keep sessions running" turned on once; they can turn it off in the same place.

## Agent features

Agent detection, waiting/done/error notifications, and notch jump-to-agent (`⌘⇧I`) are always
on. The notifications inbox is at `⌘⌃I`.

## Command prefix

The command prefix is a tmux-style leader key. Turn it on in **Settings → Terminal → Command
prefix**; the key itself is set in **Settings → Keys** (default `Ctrl-A`).

- With the prefix on, the [multiplexer guide](MULTIPLEXER_GUIDE.md) lists the commands (layouts,
  mark/join pane, resize, synchronize panes, copy mode, the `:` command prompt).
- With the prefix off, the keys are not intercepted at all. This also turns off custom `bind -n`
  root bindings and `switch-client` key tables. Panes, tabs and splits remain available from the
  menu and `⌘` shortcuts.
- Blanking the prefix key in Settings → Keys disables it outright.

[MIGRATION.md](MIGRATION.md) covers bringing an existing tmux setup over.

## Persistence (ephemeral vs. persistent)

Persistence is evaluated on a **clean quit only**. A crash never tears sessions down; any
orphaned ephemeral sessions are cleaned up on the next clean quit.

A session survives a clean quit iff:

```
keepSessionsOnQuit (global)  ||  session.persistent (per-session pin)
```

- **Global** `keepSessionsOnQuit` is the *Settings → Terminal → "Keep sessions running after the
  window closes"* toggle. It is on by default.
- **Per-session** `persistent` pins one session so it survives even when the global switch is
  off. Promote/demote:
  - GUI: right-click a session in the sidebar → **Keep running after quit** (shown only when the
    global switch is off, so the checkmark can't lie).
  - CLI: `kouen-cli promote-session --session <uuid>` / `demote-session --session <uuid>`.
