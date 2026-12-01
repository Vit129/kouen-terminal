---
name: ai-sdlc
description: >
  Change behaviour with tests: "build a feature" / "เพิ่มฟีเจอร์" in new or existing code; "refactor across files" needing QA coverage. Vague feature requests and idea questioning use Phase 1 interview; continue into an artifact refined until ready for coding. Whole jobs across disciplines: chief-of-staff.
version: 1.0.1
---

# ai-sdlc

Read `rules/ai-sdlc-workflow.md` (installed under your Claude home, `~/.claude/rules/`) now and follow it phase by phase for this feature: load each phase file from the Phase map below only when you reach that phase. Pull the
`references/*.md` files next to this SKILL.md only when the phase you are in points to them.

- Argument = feature slug. Read and reuse `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md`; create it only when missing
  (`AODD_PLANS` defaults to `~/.aodd/plans`; `python3 hooks/_aodd_paths.py plans` prints the resolved dir). Use the template in `references/ai-sdlc-progress-spec.md` and
  share the same file with the [standalone skills](references/phase-skills.md).
- The 3 approval gates are real stops even in auto mode — the user opted in by invoking this.
- `aodd-hooks done-gate` tells the user once when that progress file still has `- [ ]` boxes at stop,
  so keep checkboxes current as you go, not at the end.
- Runs as `chief-of-staff` full: Phase 1 starts `plan-<slug>.md`. The applicable design and QA
  phases refine it through their approvals, with `brief.md` handed off per the phase guidance.
  Each phase dispatches to its team, and the run ends with the report in `rules/ai-sdlc-workflow.md` § Boss mode. Risky work: propose the audit (`docs/audit.md`).
- Which skill for which task: `references/skill-routing.md`.
- Resume = read Phase status and continue at the first `- [ ]` in the shared progress file.
  Update Phase status per `references/ai-sdlc-progress-spec.md` as each phase runs.

## Phase map: load only the phase you are on

| Phase | File | Standalone skill |
|---|---|---|
| 1 Interview | `skills/ai-sdlc/phases/phase1-interview.md` | `/sdlc-interview` |
| 2 Architect (Requirement path; any path that adds files) | `skills/ai-sdlc/phases/phase2-architect-design.md` | `/design` |
| 2 Existing Asset Scan | `skills/ai-sdlc/phases/phase2-existing-asset-scan.md` | Phase sub-step |
| 2 Reuse table and Nth-occurrence rule | `skills/ai-sdlc/phases/phase2-reuse-table.md` | Phase sub-step |
| 2 Reuse modification retest | `skills/ai-sdlc/phases/phase2-reuse-retest.md` | Phase sub-step |
| 3 QA-Design | `skills/ai-sdlc/phases/phase3-test-plan.md` | `/test-plan` |
| 4 Dev | `skills/ai-sdlc/phases/phase4-dev-implement.md` | `/implement` |
| 5 QA-Verify | `skills/ai-sdlc/phases/phase5-qa-verify.md` | `/quality` |

## Read before each phase (memory dir from the `memory` skill; open only matching sections)

| Before | Read first |
|---|---|
| Any phase / "continue" | this feature's progress file → resume at its first `- [ ]` (session start lists unfinished ones) |
| 1 Interview | `INDEX.md` → `knowledge/` notes for this domain; earlier plans of the same feature |
| 2 Architect | `PRODUCT.md` / `ARCHITECTURE.md`, `knowledge/` decision records, the governing skills' pitfalls |
| 3 QA design | `knowledge/` notes on known bugs in this area (each one gets a regression test) |
| 4 Dev / 5 Verify | the governing skills' pitfalls, `knowledge/` notes on known bugs |
