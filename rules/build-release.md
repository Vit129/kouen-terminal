# Build, Release & Git Workflow

## Build / Test / Run

| Command | What it does |
|---------|-------------|
| `make preview` | Isolated preview build (own bundle id, socket, state) — dev use |
| `make prod` | Release build, signs, opens `Kouen.app` at repo root |
| `make run` | Re-open existing `Kouen.app`, no rebuild |
| `make install-graceful` | Release build, graceful copy to `/Applications/Kouen.app` (preserves session layout; quits/relaunches Kouen) |
| `swift build --product Kouen` | GUI app only |
| `swift test` | Full test suite |
| `swift test --filter <name>` | Filtered test |
| `swift test --filter BrowserPaneGuardTests --filter MemoryLeakGuardTests --filter EmbeddedAISDLCRemovalTests` | Run BEFORE every build — regression guards (replaces `Tests/robot/run.sh`) |
| `EXPORT_THEMES=1 swift test --filter ThemeCatalogEmbedTests` | Regenerate `BundledThemesData.swift` after theme edits |

**Release entry point: always `make start`** — never bump version manually.

| Flow | Command |
|------|---------|
| Dev iteration | `make start` → `Preview build` (or `make start 2`) |
| Release (with bump) | `make start` → `Full cycle` → patch / minor / major |
| Release (no bump) | `make start` → `Full cycle` → skip |
| AI / Non-interactive Commit | `make start 1 msg="<message>"` (or `COMMIT_MESSAGE="..." make start 1`) |
| AI / Non-interactive Release | `make start patch msg="<message>" y=1` (or `COMMIT_MESSAGE="..." make start 3 minor y=1`) |

Full cycle: verify → bump → commit+push → CHANGELOG + release notes → prod build + install → commit → tag → GitHub release.

Fix and merge changes to `Scripts/install-graceful.sh` first; only then run it from inside Kouen to install the new build.

**Version sync rule** — these 4 files must always match. `prepare-release.sh` updates all 4 atomic — never edit one alone:
- `Apps/Kouen/Sources/KouenApp/Resources/Info.plist` (`CFBundleShortVersionString` + `CFBundleVersion`)
- `Packages/KouenCore/Sources/KouenCore/KouenVersion.swift` (`short` + `build`)
- `Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift` (via `make release-notes`)
- `CHANGELOG.md` (via `git-cliff --tag vX.Y.Z`)

**Git hooks**: `.githooks/commit-msg` blocks Info.plist in non-version commits. Activate after clone: `git config core.hooksPath .githooks`

## Release packaging order

`dmg`/`sign`/`finalize` operate on existing `Kouen.app` — wrong order rebuilds away signature.

## Release cadence

- At most one release per day except hotfixes.
- Ship the next release only after the previous one was tried in the real app.
- Daemon-affecting work restarts the daemon and checks the restore summary.

## Daemon restart & restore

The first restart after an upgrade restores from the layout the old daemon wrote; panes it saved without a session ID cannot auto-resume, except `claude rc` and an idle `agy`, whose command is saved and run again (`AgentRelaunchCommand`).

## Worktree constraint

No worktree nested inside `.kouen-worktrees/`: never `git worktree add` a path under an existing `.kouen-worktrees/<name>` checkout. Create new worktrees only from the main repo root (`~/Git/Personal/kouen-terminal/.kouen-worktrees/<new-name>`), never from inside another worktree.
