# Parallel Agent Teams (1 Worktree per Agent) & Orca MCP/CLI Bridge

This guide keeps **Kouen** and **Orca** cleanly decoupled while letting you run:
1. **1 Worktree per 1 Agent** parallel teams inside Kouen (e.g., Worktree 1 = new feature, Worktree 2 = test / bug-find & fix).
2. **Kouen ↔ Orca** interoperability via **MCP + CLI**, plus **session resume** (`claude --resume`, `agy --conversation`) when moving between terminals or returning later.

---

## 1. Parallel Agent Team (1 Worktree per 1 Agent)

### When NOT to fan out
Skip parallel worktrees for **1–2 file tasks** or tightly coupled sequential edits: worktree creation, cold context reads, and merge reconciliation cost more tokens and time than one agent in a single checkout. Use parallel worktrees when you have **`>= 3` disjoint files** across non-overlapping ownership sets, or decoupled streams (e.g., Feature Dev + slow regression/E2E suite).

### Setup via `Scripts/kouen-parallel-team.sh`
```bash
Scripts/kouen-parallel-team.sh my-task
# Creates:
#   .kouen-worktrees/feat-my-task     (branch feat/my-task)
#   .kouen-worktrees/bugfix-my-task   (branch bugfix/my-task)
#   .kouen-worktrees/.env-feat-my-task
#   .kouen-worktrees/.env-bugfix-my-task
```

Or via `kouen-mcp` (`kouenWorktreeCreate` requires `repoPath` and `sessionId`, creating `<repo>/.kouen-worktrees/<sessionId>` and running any `kouen.json` `setupScript`; pass `cwd` on `kouenSpawnWorker` so the shell starts inside the worktree rather than `$HOME`):
1. `kouenWorktreeCreate(repoPath: "<repo>", sessionId: "feat-my-task", branch: "feat/my-task")`
2. `kouenWorktreeCreate(repoPath: "<repo>", sessionId: "bugfix-my-task", branch: "bugfix/my-task")`
3. `kouenSpawnWorker(agent: "claude", cwd: "<repo>/.kouen-worktrees/feat-my-task", worktreePath: "<repo>/.kouen-worktrees/feat-my-task", parentRepoPath: "<repo>", prompt: "...")`
4. `kouenSpawnWorker(agent: "agy", cwd: "<repo>/.kouen-worktrees/bugfix-my-task", worktreePath: "<repo>/.kouen-worktrees/bugfix-my-task", parentRepoPath: "<repo>", prompt: "...")`

For background/headless teams, pass `headless: true` with `cwd` (headless workers use `cwd` directly and ignore `worktreePath`) and manage them with `kouenSwarmList`, `kouenSwarmInput`, and `kouenSwarmTerminate`:
```text
kouenSpawnWorker(agent: "claude", headless: true, cwd: "<repo>/.kouen-worktrees/bugfix-my-task", prompt: "...")
```

---

## 2. Worktree Sync, Environment Isolation & Merge Preflight

### A. Cross-worktree visibility (3-step sync)
Linked git worktrees share `.git` objects and `refs/heads/*`, **not** uncommitted edits or the staging index:
1. **Worktree 1 checkpoint commit:** commit the runnable slice on `feat/<slug>` (clean `git status` for tracked changes) and record `feat/<slug>@<short-sha>` in your handoff note.
2. **Worktree 2 sync before testing:**
   - If creating Worktree 2 after the checkpoint: `Scripts/kouen-parallel-team.sh <slug> --roles bugfix --base feat/<slug>`.
   - If Worktree 2 already exists: verify `git -C <wt2> status --porcelain` is clean, run `git -C <wt2> fetch origin` if remote-backed, then `git -C <wt2> rebase feat/<slug>` (or `merge --ff-only` / `checkout --detach` for read-only test runners).
3. Record `git -C <wt2> rev-parse --short HEAD` in the test/bug report.

### B. Environment, Dependency & State Isolation
`kouenSpawnWorker` has no `env` parameter, so source the generated per-worktree env file (stored under `.kouen-worktrees/.env-<role>-<slug>` outside the checkout so `git status` stays clean) at the start of worker commands:
```bash
set -a && source "<repo>/.kouen-worktrees/.env-<role>-<slug>" && set +a
```
- **Ports & Kouen daemon:** use `$PORT`, `$TEST_PORT`, `$KOUEN_HOME` (`/tmp/kouen-wt-<hash>`, safely under Darwin's 104-byte `sun_path` socket limit), and `$TMPDIR`; never hardcode `:3000`/`:8080` or share production `KOUEN_HOME`.
- **SwiftPM / Xcode:** each worktree isolates `<wt>/.build` and `<wt>/.swiftpm`; never share `--scratch-path` or `DerivedData` (`xcodebuild -derivedDataPath "$WT_PATH/.derivedData"`). `Scripts/preview.sh` already isolates `PREVIEW_KOUEN_HOME` per checkout.
- **Node / Python / Rust:** never symlink `node_modules` across worktrees (`CASE-041`); install per worktree (`npm ci`, `pnpm` store, or `kouen.json` `setupScript`). Isolate `.venv`, `PYTEST_BASETEMP="$TMPDIR/pytest"`, and `CARGO_TARGET_DIR="$WT_PATH/target"` if globally overridden.
- **DBs & test outputs:** keep SQLite files under `$TMPDIR/`, scope Postgres/Redis/Docker by `${KOUEN_WORKTREE_SLUG}-${KOUEN_WORKTREE_ROLE}`, and set `PLAYWRIGHT_OUTPUT_DIR="$TMPDIR/pw-results"`.

### C. Pre-Merge Preflight & Sequential Integration
1. Freeze shared interfaces/seams on the base branch and keep shared barrels/registries (`Package.swift`, `ToolRegistry.swift`, `CHANGELOG.md`) single-writer post-merge.
2. Before merging, run the non-destructive preflight check (dirty status, disjoint file diffs, and `git merge-tree --write-tree` dry-run):
   ```bash
   Scripts/kouen-parallel-team.sh <slug> --check
   ```
3. Merge branches sequentially into your integration/PR branch and run the full build + test suite after each merge (human-gated merge to `main` per `docs/orchestrator-contract.md`).

---

## 3. Kouen ↔ Orca Bridge (MCP + CLI)

Because both Kouen and Orca own their own PTY daemon and worktree lifecycle, **do not share or splice their daemons directly**. Connect them at the **MCP / CLI** layer instead:

### A. Expose `kouen-mcp` to agents running inside Orca
Add `kouen` to your agent's MCP configuration (for example `~/.claude.json` under `mcpServers`). Mutating tools (`kouenSpawnWorker`, `kouenWorktreeCreate`, `kouenSwarm*`, `kouenBrowser*`) are gated by `ToolPolicy` unless `KOUEN_MCP_ALLOW_CONTROL=1` is set (or allowed in `~/Library/Application Support/Kouen/mcp-policy.json`):
```json
{
  "mcpServers": {
    "kouen": {
      "command": "/Applications/Kouen.app/Contents/MacOS/kouen-mcp",
      "env": {
        "KOUEN_MCP_ALLOW_CONTROL": "1"
      }
    }
  }
}
```
Agents launched inside Orca can then call `kouenList`, `kouenSpawnWorker`, `kouenWorktree*`, `kouenBrowser*`, and `kouenErrors` over MCP.

### B. Call Orca CLI from Kouen
If `/usr/local/bin/orca` is a root-owned symlink (`Permission denied` for non-root shells), invoke the bundled binary inside `Orca.app` directly (or alias it in `~/.zshrc`):
```bash
alias orca="/Applications/Orca.app/Contents/Resources/bin/orca"
orca status
orca agent-context
```

---

## 4. Resuming Sessions Anywhere (`claude --resume` / `agy --conversation`)

When returning to a task or switching between Kouen, Orca, or another terminal:

- **Claude Code** (scoped by working directory — `cd` into the worktree first):
  ```bash
  cd <worktree_path> && claude --resume <session_id>
  ```
- **Antigravity (`agy`)**:
  ```bash
  agy --conversation <conversation_id>
  ```
- **Finished Lane A headless swarm worker in Kouen**:
  Call `kouenSwarmInput(taskId: "<taskId>", text: "<follow-up prompt>")` to resume its CLI session in place.
