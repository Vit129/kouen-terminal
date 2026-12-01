# Phase 2 — Architect (Dev + QA combined)

> Load when you start Phase 2 (Requirement path, or a file separation plan on any path). Parent: `rules/ai-sdlc-workflow.md`.


Entry check (Requirement path): Phase 1 closed with stated scope and acceptance criteria, and — Claude Code — plan
mode is active (end of `skills/ai-sdlc/phases/phase1-interview.md`). If either is missing, go back and do it first.

Read `PRODUCT.md` and `ARCHITECTURE.md` when available. Size the design to the work.
On paths without a gate, record the file separation plan when adding or splitting files.
On the Requirement path, gather design inputs for the mock before writing implementation design files.

**Two design subagents (Requirement path):** dispatch in parallel, each with the Phase 1 scope and acceptance criteria:
- **Dev:** file separation, structure, stack, API/data interfaces; runs the Existing Asset Scan (`phase2-existing-asset-scan.md`) and the Reuse Table (`phase2-reuse-table.md`).
- **QA:** failure modes, edge and boundary values, security/auth, testability, which externals need mocks (`dev-qa-handoff.md`); and the **NFRs** the release gate will check: a performance budget for each hot path (k6 thresholds, e.g. p95 latency and error rate at a stated load) and which surfaces need a pen test. None → say "no NFR" so the gate knows.

The main thread merges both sets of inputs into the plan and mock. Logic and UX/UI paths: design it yourself. Combined with the old
pipeline's separate Dev/QA architecture split: decide here, in the same pass, **what
needs QA coverage and why** — not the scenarios themselves (that's Phase 3), just
which behaviors are worth a test at all. A design done in isolation from QA concerns
is how the old pipeline ended up with dev and QA designs that quietly diverged. The
concrete handoff conventions that make this work (data-testid map, test-environment
requirements, schema consistency) → `skills/ai-sdlc/references/dev-qa-handoff.md`.

## 1. Mock and Gate 1 (Requirement path)

Build an openable mock at `$AODD_PLANS/<slug>/mock-<slug>.html`. For UI work, show the
proposed screens in a self-contained HTML page. For non-UI work, show the flow, structure,
and data shapes in HTML. Validate and open it as described in
`skills/ai-sdlc/phases/phase1-interview.md` § HTML validity. Show the result, using an artifact tool
when available, and print its absolute path and the quoted `open` or `xdg-open` command.
Show the Existing Asset Scan verdicts with it (`phase2-reuse-table.md`). Record the mock path in the progress file. Iterate until the user explicitly approves the mock.
Gate 1 is this approval. Before approval, keep design inputs in the plan and mock.

## 2. Implementation design files (after Gate 1)

Record Gate 1 with the mock path, approver, scope, and timestamp. Write the agreed architecture
at `$AODD_PLANS/<slug>/<slug>-architecture.md` next to the progress file. Include the affected
files, separation plan, and applicable reuse table. Write `brief.md` with goals, scope,
acceptance criteria, and decisions for `test-plan` and `implement`. For new work, check the project
structure standard and `rules/coding.md` and record which parts apply. Look at other user projects
for reuse only when asked.

Record durable decisions in `PRODUCT.md`, `ARCHITECTURE.md`, `DESIGN.md` (UI only), and
`CONTEXT.md` per `rules/ai-sdlc-workflow.md` § Documents. Then propose a `docs:` commit before Phase 3.

## Closing Phase 2

Deep DDD work (bounded contexts, aggregates/events, sync-vs-async integration tradeoffs)
is model judgment applied directly here — there's no separate skill for it. Domain-term
discipline specifically (writing/updating `CONTEXT.md`) →
`skills/ai-sdlc/references/dev-qa-handoff.md`'s Domain Language note.

Task breakdown: for multi-step tasks, slice the design and spec into vertical slices and
write them straight into `$AODD_PLANS/[FEATURE]/ai-sdlc-task-progress.md` (checkbox per
slice; see `skills/ai-sdlc/references/ai-sdlc-progress-spec.md`). For a multi-session epic
too big for that, write a decision map first (open decisions, what blocks what).

If the feature touches auth, permissions, or sensitive data → flag it for a security review
here (the `security` skill), in this same pass (its own coverage decision, same reasoning as "what needs QA
coverage"), not discovered later during implementation. If it's a core/load-sensitive
API → flag it for performance testing too, to run after Phase 5 confirms GREEN.

On the Requirement path, update `plan-<slug>.md` with the approved design, set **Design approved**, and show
Gate 2 (scenarios) and Gate 3 (test seams) as pending. This is not yet Ready for coding.

**Update `ai-sdlc-task-progress.md` now** — mark the implementation design ready, link its files,
and log the vertical-slice task breakdown if multi-step
(§ Incremental Update Rule, `skills/ai-sdlc/references/ai-sdlc-progress-spec.md`).
