# Antigravity Integration (agy)

This document describes how `aodd-aisdlc` integrates with Google Antigravity (the `agy` CLI).

## What is supported

| Feature | Support in Antigravity |
|---|---|
| Skills (`skills/`) | Copied into `$AGY_HOME/skills` (default `~/.gemini/antigravity-cli/skills`). |
| Agents (`agents/`) | Copied into `$AGY_HOME/agents` (default `~/.gemini/antigravity-cli/agents`). |
| Rule (`rules/ai-sdlc-workflow.md`) | Inlined into the Antigravity instruction file (`AGENTS.md`, default `~/.gemini/AGENTS.md`) between `<!-- aodd:begin -->` and `<!-- aodd:end -->` markers. The files under `rules/ai-sdlc/` and `rules/effort/` are copied to `$AGY_HOME/rules/` and read by path. |
| Lifecycle hook adapter (`aodd-hooks agy <pre\|post\|stop>`; needs the binary, no Python fallback) | Registered under `"aodd-guardrails"` in Antigravity's `config/hooks.json` (default `~/.gemini/config/hooks.json`). `install-agy.sh` builds and copies `aodd-hooks` to `$AGY_HOME/hooks/` and registers `aodd-hooks agy pre|post|stop`. |

### Lifecycle Hook Adapter details

The adapter is the `agy` subcommand of the Rust `aodd-hooks` binary (`hooks-rs/src/agy.rs`). It translates Antigravity's JSON to the Claude hook payload, runs the matching `aodd-hooks` subcommand on that payload, and answers in Antigravity's shape. There is no Python adapter.
- **`pre`** (PreToolUse): maps tool names (`run_command` -> `Bash`, `view_file` -> `Read`, `write_to_file` -> `Write`, `replace_file_content` -> `Edit`) and runs `aodd-hooks dispatch PreToolUse`. Advice from the hooks is joined into `{"decision": "allow", "additionalContext": "..."}`. Only a hook's `permissionDecision: deny` (the hard-safety set: `auditor-readonly` while `AODD_AUDITOR=1`, and `secret-read-guard` when a secret file would be printed) returns `{"decision": "deny", "reason": "..."}`.
- **`post`** (PostToolUse): maps the same way and runs `aodd-hooks dispatch PostToolUse`; it answers `{}`.
- **`stop`** (Stop): runs the `done-gate` check (open `[ ]` boxes in a touched `ai-sdlc-task-progress.md`, or an audit verdict that is not PASS) and the skill-capture nudge (after >= 20 tool calls with a learning signal, one note per session). Both are advice: the answer is `{"decision": "allow", "systemMessage": "..."}`; the Stop is never blocked. Whether agy renders `systemMessage` and `additionalContext` beside `allow` is not verified against a live agy.
- **Fail-open**: a malformed input, a missing subcommand result, or a run longer than 15 seconds answers `{"decision": "allow"}`. If the binary is not installed, `install-agy.sh` registers no hooks.

## How to install

Run the Antigravity installer from this repository:

```bash
./install-agy.sh --dry-run    # Preview actions without writing anything
./install-agy.sh              # Perform installation
```

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `AGY_HOME` | `~/.gemini/antigravity-cli` | Destination root for skills, agents, and adapters. |
| `GEMINI_HOME` | `$(dirname "$AGY_HOME")` (`~/.gemini`) | Root directory containing `AGENTS.md` and `config/hooks.json`. |
| `CLAUDE_HOME` | `~/.claude` | Fallback location for installed Claude hooks. |
| `AODD_HOOKS_DIR` | retired | Formerly the directory of the Python hooks. The adapter now runs the copied binary `$AGY_HOME/hooks/aodd-hooks`; no code reads this variable. |
| `AODD_HOME` | `~/.aodd` | Root directory for state, task progress, and audit reports. |

### Safety and Idempotency

- `install-agy.sh` is safe to re-run. If destination files already match source files, no files are modified.
- If an existing file differs from the installer's version, a backup copy is created once as `<file>.aodd-bak`.
- Existing custom instruction content outside the `<!-- aodd:begin -->` and `<!-- aodd:end -->` markers is preserved.
- Existing hook suites in `config/hooks.json` are retained; only `"aodd-guardrails"` is added or updated.
- Host files are never deleted or chmodded.

## Limits

- **Tool errors as learning signals**: Ordinary tool errors in Antigravity sessions are counted but not treated as skill-learning signals. Only explicit user corrections or fix commits trigger a skill-capture nudge.
- **Shell file modifications**: Files modified indirectly through shell commands in `run_command` are intercepted by the read-only auditor regex, but are not counted toward the 5-file threshold for the done-gate heuristic.
- **Evidence verification**: Skill proposals created from Antigravity sessions must contain all required evidence sections (commit hash, failing command, passing verification command); incomplete proposals are rejected by `scripts/check_agy_proposal.py`.
