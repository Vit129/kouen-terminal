---
name: design
description: >
  Run AI-SDLC Phase 2 architecture and design for a settled feature, including a mock for Gate 1. Use for "ออกแบบระบบ", "ทำ mock", interfaces, seams, or file separation. UI visual polish belongs to uxui-designer.
---

# Design

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` first.
Use `skills/ai-sdlc/references/phase-skills.md`. On the Requirement path, require settled
scope and acceptance criteria in the Draft plan from `sdlc-interview`.

Follow `skills/ai-sdlc/phases/phase2-architect-design.md`, including the
`skills/ai-sdlc/phases/phase2-existing-asset-scan.md`,
`skills/ai-sdlc/phases/phase2-reuse-table.md`, and
`skills/ai-sdlc/phases/phase2-reuse-retest.md` as applicable.
On the Requirement path, build and show `$AODD_PLANS/<slug>/mock-<slug>.html` first.
Validate that it opens as-is, print its absolute path and open command, and record
it in the progress file. Iterate and stop at Gate 1 until the user approves the mock.
Only then write the implementation design files named in the phase file and update
`plan-<slug>.md` to Design approved.

When the Requirement design is approved and recorded, print `Next: /test-plan <slug>`.
On other paths, follow the applicable design and verification steps in the workflow.
