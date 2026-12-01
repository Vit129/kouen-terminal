---
name: test-plan
description: >
  Run AI-SDLC Phase 3 for a feature with approved design. Use to plan QA scenarios and agree test boundaries before implementation, including "วาง test plan" and "เขียน scenario" for a feature. Use test-scenario for standalone case authoring or export.
---

# Test plan

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` first.
Use `skills/ai-sdlc/references/phase-skills.md`. On the Requirement path, require Gate 1
and Design approved from `design`.

Follow `skills/ai-sdlc/phases/phase3-test-plan.md` and stop at Gates 2 and 3
for explicit approval. Record the approved scenarios, verification boundaries, and
skeleton or manual verification plan as applicable. Update the test-plan entries
and mark the plan Ready for coding only when the phase requirements are met.

Print `Next: /implement <slug>` after completing the applicable checks.
