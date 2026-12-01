---
name: sdlc-review
description: >
  Run a read-only review of an existing diff, workspace, or pull request. Use for "review PR", "review against a standard", "รีวิว", or "ตรวจโค้ด". Use a project domain checklist through this entry, and the auditor for an independent cross-family verdict.
---

# Review

`rules/ai-sdlc-workflow.md` takes precedence.

Accept a Git range (`base..head`), a PR number, or `workspace`. With a feature slug,
first read `$AODD_PLANS/<slug>/ai-sdlc-task-progress.md` using
`skills/ai-sdlc/references/phase-skills.md` to identify the intended diff and spec.
If the diff is missing or ambiguous, stop and ask for its scope. Review is read-only.
Never create or edit files or change Git state. Return the report to the caller.

Read in this order:

1. `skills/ai-sdlc/references/review-coverage.md` for the file checklist and line verification.
   Use the exact endpoints for `base..head`, the PR merge-base comparison for an open PR,
   or the reference's workspace or merged-PR method as applicable.
2. `rules/coding/review-report.md` for the review method and report. Leave fixes and
   delivery to the caller.
3. Choose every applicable checklist from the changed paths and their roles:

   | Changed paths | Checklist |
   |---|---|
   | Backend services, APIs, storage or server logic | `skills/backend-dev/references/backend-code-review.md` |
   | Web or mobile UI, components or client logic | `skills/frontend-dev/references/shared/frontend-code-review.md` |
   | Playwright specs, fixtures, config or page objects | `skills/playwright-testing/references/playwright-code-review.md` |
   | Robot Framework suites, resources or support code | `skills/robotframework-testing/references/rf-code-review.md` |
   | macOS Swift, SwiftUI, AppKit or XCTest | `skills/macos-swiftui/references/macos-code-review.md` |
   | Shell installers, CLI scripts and delivery steps | `skills/delivery-workflow/references/shell-code-review.md` |
   | Python scripts and agent hooks | `skills/hook-authoring/references/python-code-review.md` |

4. Read any standard the user requested, such as
   `skills/ai-sdlc/references/dev-qa-pattern.md`. Use the originating spec when available.
   Review all paths even when no domain checklist applies.

Report findings most severe first, each tagged `severe` for findings that block approval
or `minor` for non-blocking findings,
with verified file:line and a concrete failing case. End with the Coverage line
and skipped paths if any. No next skill.

For an independent cross-family second opinion, see the existing agy auditor in
[the audit procedure](../../docs/audit.md).
