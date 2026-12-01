# Standalone phase skills

`rules/ai-sdlc-workflow.md` is the single source of truth. Each standalone skill
routes to the existing workflow and phase files. If instructions disagree, the
workflow takes precedence.

- Use one feature slug and one active progress file,
  `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md`, across standalone calls and
  `/ai-sdlc`. Run `python3 hooks/_aodd_paths.py plans` from the project directory
  with the installed resolver to find the plans root, including any project override.
- Read that file first. A writing phase can create it if missing, using the same
  `skills/ai-sdlc/references/ai-sdlc-progress-spec.md` template as `/ai-sdlc`.
  Update only the phase's own entries in place. Read-only `/progress` and
  `/sdlc-review` never create or update it. A review can run on a diff without a feature slug.
- Apply Triage and Paths before running an entry. Standalone calls never skip
  applicable gates or required Dev and QA steps. Logic begins with `/debug`
  for a bug or `/implement` for other Logic changes. Requirement implementation
  needs Gates 1–3 recorded and a plan marked Ready for coding.
- If a prerequisite is missing, say what is missing and which skill supplies it.
  The user can explicitly waive an entry prerequisite when the workflow allows it.
  Record explicit gate approvals at their named stops.
- Update `## Phase status` per the progress spec as each writing phase runs.
- On completion, tick the phase's completed tasks and print `Next: /<next-skill> <slug>`
  when a next skill applies. The caller can record or link a read-only review's findings,
  Coverage line, and revision in the same progress file for use at delivery.

Paths beginning with `phases/` or `references/` below are relative to `skills/ai-sdlc/`.

| Skill | File | Input | Prerequisite | Output | Next |
|---|---|---|---|---|---|
| `sdlc-interview` | `phases/phase1-interview.md` | Feature slug | None | Settled scope and acceptance criteria, Draft plan when required | `design` |
| `design` | `phases/phase2-architect-design.md` | Feature slug | Requirement settled, Draft plan with scope and acceptance criteria | Openable mock, Gate 1 approval, implementation design files | `test-plan` |
| `test-plan` | `phases/phase3-test-plan.md` | Feature slug | Gate 1 Design approved on Requirement path | Approved scenarios, boundaries, and RED skeleton if applicable | `implement` |
| `implement` | `phases/phase4-dev-implement.md` | Feature slug | Requirement Gates 1–3 and Ready for coding, or RED on Logic path | Implemented slices and GREEN results | `quality` |
| `quality` | `phases/phase5-qa-verify.md` | Feature slug | Implementation tasks checked off | Verification results and evidence | `sdlc-review` |
| `sdlc-review` | `references/review-coverage.md` | Git range, PR number, workspace, or feature slug resolving to a diff | A diff exists | Findings and Coverage line | none |
| `deploy` | `skills/delivery-workflow/SKILL.md` | Feature slug | Quality PASS evidence, latest review with no open severe finding, applicable gates recorded | Authorized delivery results | `delivery-workflow` |
| `incident` | `references/incident-record.md` | Feature slug and failure evidence | A fixed and verified failure | Incident record and its location | none |
| `debug` | `references/bug-hunt.md` | Feature slug and symptom | None | Confirmed cause and RED regression test. After the verified fix, runs `incident` if required | `implement` |
| `progress` | `references/ai-sdlc-progress-spec.md` | Feature slug | None | Current phase, first open task, and applicable entry | from progress |
