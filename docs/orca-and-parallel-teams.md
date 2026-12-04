# Parallel Agent Teams (1 Worktree per Agent) & Orca MCP/CLI Bridge

This guide keeps **Kouen** and **Orca** cleanly decoupled while letting you run:
1. **1 Worktree per 1 Agent** parallel teams inside Kouen (e.g., Worktree 1 = new feature, Worktree 2 = test / bug-find & fix).
2. **Kouen ↔ Orca** interoperability via **MCP + CLI**, plus **session resume** (`claude --resume`, `agy --conversation`) when moving between terminals or returning later.

---

## 1. Parallel Agent Team (1 Worktree per 1 Agent)

### Pattern
- **Worktree 1 (`feat/<slug>`)**: Feature implementation agent.
- **Worktree 2 (`bugfix/<slug>`)**: QA / test-runner / bug-find & fix agent (can run a cheaper model like Claude Haiku or Gemini Hydrogen to run tests and write a concise bug report, or fix bugs directly).

### Setup via `Scripts/kouen-parallel-team.sh`
```bash
Scripts/kouen-parallel-team.sh my-task
# Creates:
#   .kouen-worktrees/feat-my-task    (branch feat/my-task)
#   .kouen-worktrees/bugfix-my-task  (branch bugfix/my-task)
```

Or via `kouen-mcp`:
1. `kouenWorktreeCreate(repoPath: "<repo>", branch: "feat/my-task")`
2. `kouenWorktreeCreate(repoPath: "<repo>", branch: "bugfix/my-task")`
3. `kouenSpawnWorker(agent: "claude", worktreePath: "<repo>/.kouen-worktrees/feat-my-task", parentRepoPath: "<repo>", prompt: "...")`
4. `kouenSpawnWorker(agent: "agy", worktreePath: "<repo>/.kouen-worktrees/bugfix-my-task", parentRepoPath: "<repo>", prompt: "...")`

For background/headless teams, pass `headless: true` and manage them with `kouenSwarmList`, `kouenSwarmInput`, and `kouenSwarmTerminate`.

---

## 2. Kouen ↔ Orca Bridge (MCP + CLI)

Because both Kouen and Orca own their own PTY daemon and worktree lifecycle, **do not share or splice their daemons directly**. Connect them at the **MCP / CLI** layer instead:

### A. Expose `kouen-mcp` to agents running inside Orca
Add `kouen` to your agent's MCP configuration (for example `~/.claude.json` under `mcpServers`):
```json
{
  "mcpServers": {
    "kouen": {
      "command": "/Applications/Kouen.app/Contents/MacOS/kouen-mcp"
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

## 3. Resuming Sessions Anywhere (`claude --resume` / `agy --conversation`)

When returning to a task or switching between Kouen, Orca, or another terminal:

- **Claude Code**:
  ```bash
  claude --resume <session_id>
  ```
- **Antigravity (`agy`)**:
  ```bash
  agy --conversation <conversation_id>
  ```
- **Finished Lane A headless swarm worker in Kouen**:
  Call `kouenSwarmInput(taskId: "<taskId>", text: "<follow-up prompt>")` to resume its CLI session in place.
