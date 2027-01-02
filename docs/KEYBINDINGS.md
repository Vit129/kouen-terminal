# Kouen keybindings

Kouen keybindings are data. User overrides live in `~/Library/Application Support/Kouen/keybindings.json`; removing an override restores the default binding.

## Key spec syntax

A `KeySpec` is `[modifier-]…<key>`:

- Modifier prefixes (case-insensitive): `C-` (control), `M-` (option / alt / meta), `S-` (shift, only meaningful on non-printable keys), `Cmd-` (command).
- Base keys are the literal character (`a`, `[`, `?`) or one of the named keys: `Up`, `Down`, `Left`, `Right`, `Tab`, `Enter`, `Backspace`, `Escape`, `Home`, `End`, `PageUp`, `PageDown`, `F1` … `F12`.
- Examples: `c`, `C-a`, `M-1`, `S-Tab`, `C-M-x`, `Cmd-,`.

## Default `prefix` table

Trigger: the prefix key (default `ctrl-a`, configurable via `settings.prefixKey`). After the prefix fires, the next keystroke resolves against this table.

| Key | Command |
|---|---|
| `c` | `new-window` |
| `%` | `split-window -h` (side-by-side) |
| `"` | `split-window -v` (top/bottom) |
| `x` | `kill-pane` |
| `z` | `zoom-pane` |
| `&` | `kill-window` |
| `o` / `;` | `select-pane next` / `previous` |
| `l` | `select-pane -l` (last / most-recently-active pane) |
| `Left` / `Right` / `Up` / `Down` | `select-pane -L` / `-R` / `-U` / `-D` |
| `S-Left` / `S-Right` / `S-Up` / `S-Down` | `resize-pane -L 5` / `-R 5` / `-U 3` / `-D 3` (repeatable — hold under the prefix) |

> **Repeatable bindings (`bind -r`):** a binding created with `bind-key -r` keeps the prefix
> armed after it fires, so the key repeats without re-pressing the prefix (the resize bindings
> above ship this way). The window is the `repeat-time` option (ms, default `500`):
> `:set-option -g repeat-time 750`. Bind your own from the `:` prompt or `keybindings.json`,
> e.g. `:bind-key -r -T prefix C-j resize-pane -D 5`.
| `q` | `display-panes` (overlay numbers; press a digit to jump) |
| `m` / `M` | mark / unmark the active pane (`join-pane` source) |
| `j` | `join-pane` (join the marked pane into the active one) |
| `S` | toggle `synchronize-panes` for the tab |
| `n` / `p` | `next-window` / `previous-window` |
| `,` | `rename-window` (interactive) |
| `0`–`9` | `select-workspace <n>` |
| `[` | `copy-mode` |
| `d` | `detach-client` |
| `?` | `show-cheatsheet` |
| `r` | `source-config` (re-import terminal config) |
| `:` | open the command prompt |

## Copy-mode key table

Copy mode is fully rebindable via `bind-key -T copy-mode <spec> <command>`. Defaults follow `mode-keys vi`.

| Key | Action |
|---|---|
| `h` / `l` | Cursor left / right |
| `j` / `k` | Cursor down / up |
| `0` / `$` | Line start / end |
| `g` / `G` | Top / bottom |
| `[` / `]` | Jump to previous / next OSC 133 prompt mark (requires shell integration) |
| `w` / `b` | Next / previous word |
| `PageUp` / `PageDown` | Page up / down |
| `C-u` / `C-d` | Half page up / down |
| `v` / `V` / `C-v` | Char / line / rectangle (block) selection |
| `/` / `?` | Search forward / backward |
| `n` / `N` | Next / previous match |
| `y` / `Enter` | Yank selection → clipboard + daemon paste buffer; exit |
| `p` | Paste most recent buffer into the surface; exit |
| `q` / `Escape` | Exit copy mode |

Copy-mode is rebindable: `bind-key -T copy-mode <key> <command>` (or `-T copy-mode-vi`, an alias) where `<command>` is `copy-mode -X <action>` (e.g. `copy-pipe "pbcopy"`).

## Global menu shortcuts

These are fixed `NSMenuItem` bindings defined in `MainMenuBuilder` — not prefix-table entries and not rebindable via `keybindings.json`.

| Action | Shortcut |
|--------|----------|
| New session (workspace) | `⌘T` |
| Close session (workspace) | `⌘⇧W` |
| Switch to session 1–9 | `⌘1` … `⌘9` |
| Close pane (or tab if single pane) | `⌘W` |
| Previous / Next pane | `⌘[` / `⌘]` |
| Previous / Next session | `⌘⇧[` / `⌘⇧]` (also the ◀ ▶ buttons beside the sidebar toggle) |
| Move session left / right | `⌘←` / `⌘→` |
| Close tab | `⌘⇧W` |
| Reopen the last closed tab or session; again for the one before (up to ten); a running agent is resumed | `⌘⌃T` |
| Split Right | `⌘D` |
| Split Down | `⌘⇧D` |
| Focus Pane direction | `⌘⌥←/→/↑/↓` |
| **Search everything** | **`⌘P`** — sessions, files, text in files, session history, projects, folders, recipes, commands · on a folder `↩` cd here, `⌘↩` new session |
| Find in this file or terminal | `⌘F` |
| Command prompt | `⌘;` |
| Quick Context Injector (`@diff`/`@file`/`@last`/`@error`/`@builderror`) | `⌘K` |
| Review Changes | `⌘L` |
| Review Last Checkpoint (`y` accept · `r` revert to checkpoint · `esc` dismiss) | Menu only |
| Toggle sidebar | `⌘\` |
| Show or hide the side panel | `⌘⇧\` |
| Bring a full-size side panel section back and split | `⌘D` / `⌘⇧D` |
| Open Lazygit on right / bottom | `⌘G` / `⌘⇧G` |
| Composer | `⌘⇧E` |
| Fork tab | `⌘⇧K` |
| Floating terminal | `⌘⌥F` |
| Notifications inbox (Show Notifications) | `⌘⌃I` |
| Hint mode (open link) | `⌘⇧U` — the View menu also binds Toggle Solid/Glass Opacity to `⌘⇧U` (duplicate binding in code) |
| Open Browser Pane | `⌘B` |
| Settings | `⌘,` |
| Increase / Decrease / Reset font size | `⌘+` / `⌘-` / `⌘0` |
| Toggle Fast Full Screen | `⌃⌘⇧F` |

## Vi ex commands (IDE-like workflow)

Press `:` in the file editor to open the ex command line. These commands replace common IDE panel actions without leaving the terminal.

| Command | IDE equivalent |
|---------|---------------|
| `:find <partial>` | Cmd+P file search |
| `:recent` | Recently opened files |
| `:copy-path` | Copy relative file path |
| `:copy-path absolute` | Copy absolute file path |
| `:grep <query>` | Find in Files (regular expression) |
| `:errors` | Problems / diagnostics panel |
| `]d` / `[d` | Click next/prev error in Problems panel |
| `gd` | Go to definition |
| `K` | Hover / type info |
| `gf` | Open path under cursor |
| `:make` | Run default build command (auto-detected) |
| `:make build` | Run build |
| `:make test` | Run tests |
| `:make last` | Repeat last build/test |
| `:board` | Open the "need you" list |
| `:attention` | Jump to session needing attention |
| `:split <path>` | Open file in side-by-side pane |
| `:vsplit <path>` | Open file in top/bottom pane |

## Command prompt

- Open: `prefix :` or `Cmd+;`.
- Accepts any command (e.g. `bind-key -T prefix S split-window -v ; reload-keybindings`).
- History: `↑` / `↓`.
- Escape closes without executing.

## Customizing

```bash
# Bind C-x q to detach
kouen-cli bind-key C-x q detach-client

# Move "kill pane" off `x` to `C-x x`
kouen-cli unbind-key x
kouen-cli bind-key C-x x kill-pane

# Multi-step: split + immediately enter copy mode
kouen-cli bind-key C-x s "split-window -h ; copy-mode"

# Apply immediately in the running app
kouen-cli display-message "reload"  # (the app polls keybindings.json on `reload-keybindings`)
```

In the app, the `:` prompt accepts the same syntax:

```
:bind-key -T prefix S new-session
:reload-keybindings
```

## Persistence

- File: `~/Library/Application Support/Kouen/keybindings.json`
- Format: JSON; `tables` is an array of `{id, bindings: [{spec, command, note}]}` entries
- Merge: on load, defaults fill in any missing slots; deleting a stored binding restores the default
- Kouen writes the file atomically whenever a binding changes.
