---
name: debug
description: >
  Investigate a concrete bug or failed test before editing. Use when asked to "หาบั๊ก", debug a reproducible symptom, or find a root cause on the AI-SDLC Logic path.
---

# Debug

`rules/ai-sdlc-workflow.md` takes precedence.

Read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` first.
Use `skills/ai-sdlc/references/phase-skills.md`. There is no phase prerequisite.

Follow `skills/ai-sdlc/references/bug-hunt.md` through reproduction, confirmed root
cause, and the failing regression test (RED). Record that evidence and update
the debugging tasks in the progress file. Print `Next: /implement <slug>` for the fix.

**Closeout after the fix passes:** if the bug hit production or caused a real
failure, update the same progress file with the fixed failure, validation evidence,
and an open incident task. Run `incident` with that evidence. Leave that task open
until its record exists so a later `progress` check can flag it.
