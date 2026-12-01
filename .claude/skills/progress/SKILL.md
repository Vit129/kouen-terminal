---
name: progress
description: >
  Read a feature's existing AI-SDLC progress and report its current phase, first unfinished task, and next entry. Use for "ถึงไหนแล้ว", "สถานะงาน", or where to resume a feature. Use ai-sdlc when asked to execute the full workflow.
---

# Progress

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` for the feature slug using
`skills/ai-sdlc/references/phase-skills.md` and
`skills/ai-sdlc/references/ai-sdlc-progress-spec.md`. This skill is read-only.

Report the `## Phase status` block with its artifact paths. On older progress files
without the block, use recorded gates, artifacts, and completed tasks. Show the first `- [ ]` task and the next skill, or report completion when there
are no outstanding tasks or approvals. Flag a fixed production or real failure
whose incident record is missing, and name `incident` even if no box is open for it.

If the file is absent, apply Triage and Paths in the workflow. Name `sdlc-interview` for
unsettled or Requirement work, `debug` for a bug, or `implement` for a settled
non-bug Logic change. For other paths, report the applicable workflow entry.
Print the selected next skill as `Next: /<next-skill> <slug>`.
