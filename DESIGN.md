# Design System

> Linked docs: [README.md](README.md) | [PRODUCT.md](PRODUCT.md) | [PROJECT_STRUCTURE.md](PROJECT_STRUCTURE.md) | [ARCHITECTURE.md](ARCHITECTURE.md)

**App Entry Point:** Native macOS app at [`Apps/Kouen/Sources/KouenApp/main.swift`](Apps/Kouen/Sources/KouenApp/main.swift) (`AppDelegate.swift`), launched via `make run` or `make preview`.

## Design Direction
Native macOS-first, monochrome/near-black chrome, "Liquid Glass" vibrancy. Deliberately avoids default system accent blue ("no macOS blue").

## Colors
Source: `KouenChrome` / `KouenChromePalette` (`Apps/Kouen/Sources/KouenApp/UI/Chrome/KouenChrome.swift`)
- Tokens: `textPrimary`, `textSecondary`, `surfaceElevated`, `border`, `borderStrong`, `paneDivider`, `sidebarBackground`, `terminalBackground`, `accent`, `accentSoft`, `danger`, `waiting`, `idleStatus`, `isDark`
- The palette is derived from the active theme's background/foreground (`KouenChromePalette.from`). `accent` is the theme cursor color, or the foreground blended 30% toward a soft blue when no cursor color is set — never `NSColor.controlAccentColor`. `waiting`, `danger` and the success color are fixed soft sRGB values.
- Status/agent color-coding: `StatusDotView.Style` = idle / waiting / running / done / error / accent / `agent(hex:)` / `agentWorking(hex:)`; board columns are colored via `extension BoardColumnKind` in `KouenDesign.swift` (enum lives in `KouenCommands`)

## Typography
- AppKit `NSFont`-based tokens (not SwiftUI `Font` extensions), via `KouenDesign.Typography`: sidebarLabel, rowTitle, rowMeta (monospaced), tabTitle, sectionLabel, badge, kbd, paletteTitle/Header, settingsHeading
- Sizes: chromeSmall 11, chromeBody 12, sidebarLabel 13, sectionLabel 10.5
- Bundled: SymbolsNerdFontMono-Regular (icon/symbol glyphs in terminal UI)

## Spacing / Radius / Motion
Source: `KouenDesign.swift`
- Spacing scale: xxs(2) → xxl(22)
- Radius: card 7, control 6, pill 5, badge 4, overlay 10, capsule 999
- Motion: microFast .10s → slow .32s, shared `CAMediaTimingFunction` curves

## Components
- Shadows: `KouenDesign.applyShadow(_:to:)` presets — `none`, `elevation1` (opacity .10, radius 4), `elevation2` (.18, 9), `overlay` (.38, 30) — for AppKit layers
- Materials: `NSVisualEffectView` (`.sidebar`/`.underWindowBackground`) as fallback; `NSGlassEffectView` ("Liquid Glass") preferred on macOS 26+ via runtime reflection
- Agent status: "breathing halo" pulse animation for actively-working agents
- Chrome metrics: `KouenDesign.tabBarHeight` 38, `tabPillHeight` 26; the sidebar header uses `tabBarHeight`
- The terminal tab bar shows blue for running sessions, green for confirmed completion, and gray for idle sessions.
- Draggable chrome (title strip, sidebar header, tab bar) all zoom the window on double-click via one helper, `NSView.zoomWindowIfDoubleClick(_:)`
- Surfaces added since the original audit, all built from the same tokens: Attention Beacon dot, Agent Inbox panel, Automations/Jobs fleet view, session History view, Issue Tracker panel
- **UI & Surface Terms:**
  - **Fleet:** Sidebar tab flattening every live session across every workspace, needs-attention-first (distinct from the Notification inbox ⌘⌃I and the retired **Task Dashboard** view removed in P44 in favor of inline Task status on session tabs and `GitPanelView`).
  - **Project / Project reconciliation:** Registered repository checkout in the sidebar (real `.git` directory; missing checkouts offer Relocate/Remove, and reconciliation previews proposed/ambiguous path moves before saving).
  - **Shader Preset:** Pre-built, Kouen-authored GPU visual effect (e.g. CRT/scanline/bloom) toggled on/off in Settings.
  - **Design Mode:** Human-facing visual inspection toggle on the browser pane for live CSS preview without persisting file changes.
  - **Saved Layout:** Named, human-saved `PaneLayoutShape` (split directions/ratios/leaf positions only) applied via template.
  - **Slash Command Picker:** Composer popup (⌘⇧E) listing interactive commands (`/clear`, `/compact`, `/model`, etc.) for discoverability.
  - **Risky Command Advisory:** Warning Toast triggered on OSC 133 `D` when a finished shell command matches a risky local heuristic.

### Projects

- Keep the current group header at the top of the scrolling project list. The next group header pushes it out as it reaches the top.
- Use the theme accent to outline the selected session row. Keep session rows in the same order when selection changes. Bring its header into view when switching sessions or reopening the Projects sidebar. Expand its group if needed and respect the active search or filter.
- Repository rows start expanded and can be collapsed by clicking their header. Group headers and discovered worktree lists collapse independently.

- Show the primary checkout first, with its relative last-activity time. When the project has other sessions but none on the primary checkout, keep a dimmed row for it. A row shows the icons of its agents in their own colours, dimmed while they have nothing to do, or a gray house without an agent. The only status dots, in a row and in the title bar, are yellow when a session waits for the user and red when it failed. Show compact session row pills for PR status (with checks dot), auto-recovery status, and detected listening ports of servers; a port an agent opened for itself is not shown. Show other running sessions above a compact, collapsed-by-default disclosure for discovered worktrees. Show the count on the disclosure and include only worktrees whose directories still exist.
- The Projects and group header plus controls open the same three-item menu: Browse folder…, Clone from URL…, and Create new project…. A group import stays in that group and adds projects without opening a session. The repository-row plus opens a new session.
- Clone and Create show the destination path and a Local Mac label. Add the checkout to Projects after Git succeeds. If registration fails, retry with the existing checkout.
- The session-first sidebar has no Projects header and no search field: Add project is at the end of the footer, and each group header has Add, Refresh and its options menu. Refresh Projects is also a command in the search window. The old layout keeps both in the header.
- Keep a refresh action next to Add in the Projects header; refresh rescans source folders and reloads linked worktrees so deleted checkout directories leave the sidebar. Show refresh progress and a brief checkmark when the scan finishes. Hide confirmed missing saved projects from Projects automatically. Keep their registrations available for restoration or move review.

- Folder import and rescan show primary Git checkout candidates. Reconciliation presents the saved and proposed paths together, with an explicit action for uncertain matches.

### Session History

- Open session history in the sidebar’s History tab. View → Show Session History expands the sidebar and selects that tab. In the session-first layout past sessions live in the search window (⌘P) and there is no History tab; the menu item opens that window on all past work. The rest of this section describes the History tab of the old layout.
- Past sessions in the search window: with nothing typed it shows open sessions first (waiting, then working, five at most until asked for more), then what was used recently, then at most two past sessions: the newest from mobile or Desktop and the one closed last. "All past work" lists the rest by day, with filters for project and agent. Runs of the same job share one row. When two or more open session rows share the same title and subtitle, each adds `Last: <command>` from its terminal's last command; rows that are still the same are counted in sidebar order (`1 of 2`).
- A selected past session is shown beside the list: what was asked, the latest answer, earlier turns and usage. Its buttons are Resume, Open or Open copy (↩), Copy resume command (⌘C), Copy session ID (⇧⌘C) and Hand off (⌘↩); the row's menu has the same. The selected row of the search window has a filled background and an accent outline, so it is found at a glance while moving with the arrows. A click selects, a second click opens, because opening starts an agent. A missing folder disables opening and is named.

- Visible History refreshes from provider file changes, with a periodic refresh for external status. The selected session stays open as records move.
- Workspace groups sessions by repository and shows the active tab's project first. All groups every project by most recent activity. Linked worktrees share their Git project, and each project's sessions appear newest first. Project groups sessions by date. Search results retain relevance order.

- "From mobile & Desktop" comes first: Claude sessions started outside Kouen in the last 24 hours and not opened here yet, newest first, at most five. The History tab badge shows the same count. With nothing to show, both are hidden. No tab opens by itself.
- The row button says Open when the session has ended and Open copy when it may still be open elsewhere. A missing folder disables it and says why.
- Tag a session Mobile/Web, Desktop or Kouen only when its origin is proven; otherwise show no tag.

- Keep history rows compact: one session title, a single metadata line, and search evidence only while searching. Show token usage and transcript content in selected-session details.
- Keep repository scope and agent filters visible at narrow sidebar widths; agent shortcuts scroll horizontally while the trailing More menu remains fixed. The More menu holds other providers and shortcut management.
- Shortcut management numbers the selected agents and lets users drag the handle to reorder them; selection changes append and removal closes the gaps.
- Search counts distinguish matching sessions from searchable sessions under the active scope and agent filters. Empty results offer clear/reset actions.
- Selected details label the first prompt and latest turns in conversation order, identify speakers and provider-reported project switches, and show worktree availability before resume actions.

### File preview

- CSV and TSV open as a table; Markdown opens rendered. ⌘E switches to text, and ⌘F switches to text with the find bar open.
- A file over 1 MB in the sidebar, or 5 MB in a tab, opens in part, read-only, with a banner that says how much is shown and a Load more button. Logs and JSONL start from the end, other files from the beginning.

### Pane artifacts menu

- The pane toolbar's artifacts button shows how many artifacts the pane's Claude session published or documents its agy session wrote. Its menu lists them, then All Artifacts and Changes. The title bar's menu has no Changes item: the side panel has that tab. Web pages open in the browser, Markdown in the file preview. Do not repeat panels that already have a button, such as Browser, Split or Files.
- In the session-first layout, Split Right, Split Down and one button for the browser and artifacts sit at the right end of the title bar. They act on the active pane and never move or hide: the artifact count is drawn over the icon, and "N need you" comes before them. The menu starts with Browser. The pane toolbar keeps only the drag grip and Close.

### Review Changes

- Use the File Preview split beside the terminal. Review Changes has a close button in the tab bar and Refresh above the diff. ⌘L opens or closes the active review tab.
- When an agent's turn changes files in the terminal tab on screen, the review opens by itself without taking keyboard focus. Closing it keeps it closed until that tab's next turn. While a file is being edited in the split, the review only adds its tab.
- List every changed file with its folder and its added and removed line counts to the left of the diff, or above it when the panel is narrower than 440 points. "N of M viewed" and Mark viewed sit above the diff; Mark viewed goes to the next file still to view, and a file that changes again counts as not viewed. Added and removed lines are tinted across the full width. The diff follows file changes live and jumps to the file that just changed until the user picks one; it holds still while a comment is being written.
- Click a line or Shift-click within a hunk to select a range. Keep comments visible through refresh and expose Resolve and Reattach actions.

## Session-first layout (approved direction, built in steps)

Problem: with many tabs open, tabs and sidebar say where a session is, not what it is doing, so finding the agent that waits means cycling through tabs. Kouen stays a terminal; this changes how sessions are named, listed and answered. Mock: https://claude.ai/artifact/5b5HWLmvtjsj5T2NaBiQ9t (private).

Rules:
- **Left chooses, centre is the terminal, right shows the work.** The session list lives in one place only: the sidebar.
- **A session is named by its task.** Order: the name the user set, then the worktree's task name, then the first prompt given to the agent in that pane, then the project name. The project and branch move to the second line when the first line is a task. The prompt is read from the local transcript and never leaves the Mac.
- In the sidebar a session row shows its task name, then its branch; a waiting or failed session shows its question or error there instead. A session without a task is named by its branch and takes one line. A project with no open session takes one dimmed header row that opens a session when clicked; its worktree list stays available.
- "N need you" lists agents that wait or failed, oldest first. In the session-first layout it always stays in the title bar, dimmed at 0, and replaces the sidebar's All, Agents and Waiting filters; in the old layout it appears only when there is something to answer. Each entry labels why it waits beside the session name ("Failed", "Needs approval" when Kouen recognises a permission prompt, or "Waiting for you") and shows the end of that pane's screen, so nothing is approved unseen. Allow and Deny appear only when that screen shows a permission prompt Kouen recognises, and the screen is read again right before the key is sent. Everything else offers Open terminal only, plus Changes in the session-first layout when the tab's folder has uncommitted changes.
- **Two search keys.** ⌘P finds everything, ⌘F finds in the file or terminal that has the focus. A search button stands beside the previous and next buttons, always at the same place. The search window opens in the middle of the window, just under the title bar. Results are grouped: sessions, files, projects and folders, commands, recipes and commands that ran appear at once, best match first; text in files and session history come after typing stops and always stand last, so they move nothing above them. Each group shows a few results. Under the field stand the filters All, Sessions, Files and Commands; Tab goes to the next one and keeps what was typed. New Tab opens a session, as ⌘T does. A file shows its full path, cut in the middle when it is long. Files of the current project come first under the project's name; files of the other projects with an open session follow in a group of their own. A folder opens in a new session instead of typing `cd` when an agent runs in the pane. The filters inside Files, Changes and Automations stay.
- Colour marks status only.

Steps, each usable alone and shipped alone:

| Step | Change | Status |
|---|---|---|
| 1 | Task names on tabs | Built, not yet seen on screen |
| 2 | Sidebar grouped by project with task names; idle projects take one row | Built, not yet seen on screen |
| 3 | "N need you" panel: answer from any tab, oldest first | Built, not yet seen on screen |
| 4 | File preview and Changes move to the right as one side panel with a full-size button; the tab strip becomes a title of the current session | Built, not yet seen on screen |
| 5 | Files and Changes show the old and the new lines, of the whole file or only around the changes | Built, not yet seen on screen |
| 6 | Browser and Automations join the side panel, History joins the search window; the sidebar lists only sessions | Built, not yet seen on screen |

Steps 4-6 sit behind one setting, `sessionFirstLayout` (Settings › Appearance, off by default, read once at launch), so the old layout stays one click away while the new one is tried.

### Side panel (steps 4-6)

- Five tabs, always all there and in this order, also at full size: Files, Changes, Checks, Browser, Automations. The first four belong to the session, the last is the same in all of them. One that is not open yet is dimmed and opens on a click. A narrow panel drops the counts first, then shows icons instead of titles; no tab ever goes away.
- Terminals left, side panel right. The panel opens at 40% width and the terminals keep at least 320 pt. At full size it covers the terminals, and its tabs switch sections without leaving full size.
- When there is no room for both, the side panel shrinks first and then becomes a strip whose sections stay one click away. Terminals never shrink below their minimum.
- The panel header ends with one button, full size or restore. The panel is hidden and brought back as it was by one button at the right end of the title bar, which never moves; opening a section also brings it back. Close is in the context menu of a section's tab. Escape does not leave full size, because terminals and vi editing use it.
- Changes, Files and Browser list what they hold on the left and show the chosen item on the right. Below 440 pt the list goes above the content (Browser uses its tab bar). In Browser the edge between the list and the page can be dragged to see the page as wide as a phone, a tablet or a desktop; a double click puts it back. At full size, or with a single tab, the browser tabs are a row above the page instead, which then has the whole width; they never join the title bar, which is for sessions. The screen button in its toolbar shows the page at the panel's own width (Auto) or at the width of a device: iPhone 16 Plus (430), iPad mini (744) or MacBook Pro 14″ (1512). A narrower page is centred, a wider one is laid out at full width and drawn smaller, text included. The page always fills the panel's height, without empty bars. Landscape uses the long side of the iPhone (932) or iPad (1133) as the width.
- The sidebar lists only sessions. Its width is fixed, and the side panel is what the user resizes; ⌘\ still hides the sidebar.
- Files holds the file tree next to the open file, so choosing a session on the left shows its files on the right. The branch is named on top of the tree; the folder is named only when it is not the session's own. Closing the last file keeps the tree. The field above the tree finds files by name at once and, when typing stops, text inside the files of that folder below them; a match opens the file at its line. Text search reads the hidden files and folders the two eye buttons show, never what Git ignores. Text is not searched when the folder is the home folder or one above it, and the list says so; it also says when it is still searching or found nothing.
- A file with changes opens in Files as the whole file with its old and new lines; one button switches to the plain file, and editing does too. Changes shows only the lines around each change and can switch to the whole file. New files have no old lines, so they open plain.
- Automations is the same in every session and also opens when there is none.
- More than five open files, or a panel narrower than 420 pt, turns the file tabs into one drop-down that names the current file; files with the same name show their folder.
- The panel stays open on the same section, at the same width, while the user goes from session to session, until they put it away. Its content is always that of the chosen session: its files, changes, page and checks. A session without a page shows Files instead of Browser, and a session just created starts with its terminal alone. Full size stays with the session it was set in.
- Only the section on screen loads. Changes and Checks ask Git and GitHub after the user has stayed 150 ms on a session; one that was loaded before shows its last state at once.
- Switching sections or sessions never reloads a page, loses unsaved text or drops a review comment.
- Terminals keep running behind a full-size section; they are hidden, not closed.
- Splitting (⌘D, ⌘⇧D) while a section is at full size restores that section and splits in the same press. The user presses full size again if they still want it.
- A new session (⌘T) is never covered by the full-size section of the session it was opened from; that session keeps its own layout. Choosing a project without a session also creates one, but it is going to a place, so an open panel stays open and shows that project. New terminals always go before Files, Changes and Browser, which stay last.
- The title bar names the session, not the app.
- With the tab strip gone, everything it offered has another home: rename, pin, split, close and close others in the sidebar row's context menu, new session on the project row, reorder by dragging the sidebar row. The next/previous and number shortcuts do not change.

## Avoid
- System accent blue in chrome
- Raw shadows on AppKit layers outside `applyShadow` presets. Known exception in SwiftUI views: the tab pill (`TerminalTabBarView`)
- Custom SwiftUI `Font` extensions — funnel through `KouenDesign.Typography` instead

---
Sourced from `KouenDesign.swift` (`UI/Shared/`), `KouenChrome.swift`, and Sidebar view files as of 2026-07-18; all tokens re-verified against source 2026-09-30 (spacing, radius, motion, font sizes, typography, shadow presets, palette tokens, status styles, glass-effect runtime lookup, `tabBarHeight`/`tabPillHeight`). Not verified: literal palette values per theme, and the Sidebar view files listed originally.
Surface list re-checked 2026-10-07 against v4.20.11: Quick Terminal, the sidebar project-header context menu and the Files-tab inline preview no longer exist; the notch yields to Vorssaint. Token values were not re-verified since 2026-09-30.

## Pane hover buttons

The drag grip, split, browser and close buttons appear at the top right of the hovered pane, inset by the window padding plus four terminal columns (`PaneOverlayPlacement`). The inset leaves room for the close button an app may draw in that corner, such as Claude Code's side panel, and follows the current cell size on each hover.

## Menu-bar icon preference & Keep-Awake controls

Appearance contains a native “Menu Bar” section with “Show menu bar icon”, enabled by default. Changes apply immediately and persist; the help text points to ⌘, to reopen Settings after hiding the icon. This preference is independent of the Agent Notch HUD.

When visible, the `K` status item includes a status dot badge (using `KouenChrome` / `KouenDesign.Colors.SUI` tokens) and a top `Keep Awake` menu section for live status, pause/drift warnings with emergency reset, manual duration timers, zero-terminal closed-lid helper installation/approval, and auto-awake toggles; **Settings → Advanced** hosts `SettingsKeepAwakeSection` for thermal/battery cutoffs and external-AI closed-lid opt-in (approved mock: `memory-vault/kouen-terminal/plans/closed-lid-awake-hardening/mock-closed-lid-awake-hardening.html`).

## Mobile

Kouen intentionally has no mobile UI, relay, or PWA; on mobile it is more convenient to use **Claude mobile**, **Antigravity web**, or **Codex in ChatGPT** instead.
