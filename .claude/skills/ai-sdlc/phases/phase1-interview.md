# Phase 1 — Interview

> Load when clarification or idea questioning is needed. Parent: `rules/ai-sdlc-workflow.md`.

## Interview

Use the request and visible context to pick the path (§ Paths in the parent workflow).
If the goal, scope and acceptance criteria are complete, skip questions and take that path.
Otherwise identify the weakest assumptions and unresolved choices. Follow each answer to
what it leaves open, challenge contradictions, and finish when every branch has a decision,
or the user says to stop. Having enough to start is not enough to end the interview.

1. Order depends on the repo. **Extending existing code** (including a new idea in a repo that
   already has code): skim the structure and read the relevant code and docs first, then
   interview from what they show. **New work** (a new repo or module with no existing code):
   interview first. Never ask a question the code or docs can answer; use the codebase's terms
   and note any ADR-worthy decision. For version-sensitive framework/API facts, verify primary
   docs (delegation mechanics: `rules/ai-sdlc/delegation.md`).
2. Ask **one at a time** (`AskUserQuestion` where available), recommend an answer with its
   reason, and resolve any contradiction with earlier answers or the code. If the kind of
   change is unclear, settle that first.
3. Draft no design and touch no product code during questioning. Keep decisions in the plan.

## Build the artifact until ready for coding

When the selected workflow path requires a plan, create the agreed requirement and
implementation plan at `$AODD_PLANS/<slug>/plan-<slug>.md`. The Markdown is the source of truth.
If the requirement is complete, skip questions and represent the known scope in the plan.
Routine answers and light changes with no plan requirement need no artifact.
Continue refining the Markdown through the design and QA planning phases required by the
chosen path until it is ready for coding. Do not ask for an extra "continue" between
interview and artifact preparation.

Who does what (tiers from `rules/ai-sdlc/delegation.md`): the big model asks the questions and judges
readiness. The middle model writes the agreed plan text (or the big model when the plan is small).
The small model (Haiku, `luna` on Codex) may render it without adding, dropping, or reinterpreting content. If the CEO explicitly assigns Luna to implementation, follow
that assignment under the delegation rule; the main session checks the resulting diff and evidence.

Keep one `plan-<slug>.md` and update it as the phases progress. If resuming a feature with only
an earlier HTML plan, recover its existing decisions into the Markdown and preserve the old artifact
and approval records. Show current state and pending approvals: **Draft** after interview,
**Design approved** after Gate 1 (mock approval), **Scenarios approved** after Gate 2, and
**Ready for coding** after Gate 3 and the readiness checks below. Before Gate 1, verification ideas
and test seams are provisional. Phase 3 settles them after design approval.
On paths without gates, move from Draft to Ready for coding once the applicable readiness checks hold.

The artifact is ready when the scope and acceptance criteria are settled, implementation
steps and affected files are clear, verification cases and test seams are defined, and
no decision blocking coding remains open. Apply the parent workflow's approval gates at
their named points; proceed to coding only after the applicable approvals. If the user
explicitly asks for questions only or asks to stop, respect that narrower scope.

For Requirement work, Phase 2 writes `brief.md` after mock approval. Where a path without gates
needs a handoff brief, write it once the applicable plan is agreed.

On the Requirement path, enter plan mode before Phase 2 design (`EnterPlanMode` in Claude
Code; elsewhere the feature's Markdown plan for approval), even when questions were skipped.
Handoff mechanics: `skills/ai-sdlc/references/dev-qa-handoff.md`. Record decisions and artifact
links in the existing task progress file when required
(`skills/ai-sdlc/references/ai-sdlc-progress-spec.md`); single-sitting work skips it.

## HTML validity

Publish a rendered view from the Markdown when an artifact tool is available. Otherwise, only on
request, render `$AODD_PLANS/<slug>/plan-<slug>.html` from the Markdown. The Phase 2 mock is a
separate required HTML file on the Requirement path and uses the same check.

For a local HTML file, use a complete self-contained document with `<!doctype html>`,
`<meta charset="utf-8">`, inline CSS, no external scripts or fonts, and no raw Markdown.
Run this check before handing over the file, replacing the argument with its absolute path.

```sh
python3 -c '
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

source = Path(sys.argv[1]).read_text(encoding="utf-8")

class Document(HTMLParser):
    def __init__(self):
        super().__init__()
        self.starts = set()
        self.ends = set()
        self.utf8 = False
        self.raw = 0  # depth inside pre/code/script/style, where # and ** are content

    def handle_starttag(self, tag, attrs):
        self.starts.add(tag)
        self.raw += tag in ("pre", "code", "script", "style")
        if tag == "meta" and (dict(attrs).get("charset") or "").lower() == "utf-8":
            self.utf8 = True

    def handle_endtag(self, tag):
        self.ends.add(tag)
        self.raw -= tag in ("pre", "code", "script", "style") and self.raw > 0

    def handle_data(self, data):
        if not self.raw and re.search(r"(?m)^\s*#{1,6}\s|\*\*", data):
            sys.exit("Remove leftover Markdown headings or emphasis")

doc = Document()
doc.feed(source)
doc.close()
parts = {"html", "head", "body"}
if not source.lstrip("\ufeff \t\r\n").lower().startswith("<!doctype html>") or not (
    parts <= doc.starts and parts <= doc.ends and doc.utf8
):
    sys.exit("Expected a complete HTML document with a doctype and UTF-8 metadata")
' "/absolute/path/to/artifact.html"
```

Open the local HTML in a browser as-is and confirm it renders. After writing the Markdown or a
local HTML file, print its absolute path and an open command with the path quoted (`open` on
macOS, `xdg-open` on Linux). Re-render from the Markdown when sharing an updated plan view.
