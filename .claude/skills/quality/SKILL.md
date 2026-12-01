---
name: quality
description: >
  Run AI-SDLC Phase 5 verification of an implemented feature, using approved scenarios and evidence for the current revision. Use for "ตรวจคุณภาพ", "QA verify", or feature QA sign-off.
---

# Quality

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` first.
Use `skills/ai-sdlc/references/phase-skills.md`. Require the applicable implementation tasks
to be checked off by `implement`.

Follow `skills/ai-sdlc/phases/phase5-qa-verify.md` and
`skills/ai-sdlc/references/qa-automation-loop.md`. Record the tested source and
inputs, actual results, and evidence in the progress file. Tick only verification
tasks that passed. Keep any unfinished pre-merge review task open.

After verification passes, print `Next: /sdlc-review <slug>` and identify the diff to review.
