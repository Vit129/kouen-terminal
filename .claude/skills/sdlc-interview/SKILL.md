---
name: sdlc-interview
description: >
  Run just the AI-SDLC requirements interview for a feature. Use to clarify scope or acceptance criteria, stress-test an idea, or when asked to "สัมภาษณ์ requirement". For the whole feature workflow use ai-sdlc.
---

# Interview

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` first.
Use `skills/ai-sdlc/references/phase-skills.md`. There is no phase prerequisite.

Follow `skills/ai-sdlc/phases/phase1-interview.md` until the requirement is settled.
Create the initial `plan-<slug>.md` when the path requires a plan and record its Draft state
with scope and acceptance criteria. Print its absolute path and open command.
Follow the phase file for any rendered view and reuse the existing plan when resuming.

Update the interview's entries in the progress file. On the Requirement path, print
`Next: /design <slug>`. If triage selects another path, give that path's applicable entry.
