# Audit: agent rail, project chip and agents pill vs the mockups

Built from c6920e3 (`./build.sh --no-install`). I ran three headless snapshots with a scratch session, a scratch config
(`SOLANUM_CONFIG_DIR`) and a scratch git repo, and started workers through the real `start_workers` MCP call with a
fake worker command. Worker states were set with `worker-pretend`. The comparison images are in `audit/rail/`.
Mockups: AgentRail.png (option C), FlowSpawn, FlowPromoted, ChatWorker (rail), Main and TerminalTabs (pill).

Ranked by how much they'd bother a user.

## 1. The project's name is shown twice, and the "folder · branch" line is missing
- **Now:** the sidebar's title row still shows the tab's title ("repo"). The rail then draws its own header: a
  colored dot, "repo" again, and then "…/scratchpad/repo · 3 workers". As a result, the top of the rail reads repo / repo.
- **Mockup:** a single 15 pt bold project name next to the switch, then one monospaced line, `~/Projects/Solanum · main`
  (folder · branch). There's no second name and no worker count.
- **Image:** `audit/rail/01-rail-project.png`, `03-nonproject-and-new-project.png`
- **Fix:** In `FileSidebar.swift` `applyMode`/`layout`, show the project's name in `titleLabel` when the mode is agents
  and the tab is a project's. In `AgentRail.swift` `project(_:)`, drop the dot + name row and draw one monospaced
  subtitle: the abbreviated folder · the Lead's branch.

## 2. The pill folds the whole project into one dot and one count
- **Now:** "1 agent needs you ●": a project with a Lead and 3 workers counts as one agent with one dot. It takes the
  most pressing state, so you can't tell 1 ready / 1 working / 1 asking apart. `print-rail` showed
  `agents=["repo · Lead + 3 workers:Waiting for you"]`.
- **Mockup (Main, TerminalTabs):** "✳ 1 ready · 2 working ●●●" and "1 ready · 1 working · 1 asks ●●●". It counts
  and dots each worker.
- **Image:** `audit/rail/02-chip-pill-menu.png`
- **Fix:** In `AgentsRunning.swift`, have the pill's label and dots use the unfolded list (keep `foldProjects` for the
  panel's rows only, if one entry per project is wanted there). Also count "done with commits" as "ready" in
  `AgentsRunning.label`.

## 3. The pill's mark, wording and frame don't match
- **Now:** a sparkles symbol in the accent color, the words "done" and "needs you", and the frosted pill with no
  border.
- **Mockup:** an orange ✳ (the Claude mark, as on the tabs), the words "ready" and "asks", and a 1 px border tinted
  orange (`rgba(232,135,90,.35)`) on a warm dark glass.
- **Image:** `audit/rail/02-chip-pill-menu.png`
- **Fix:** In `AgentsRunning.swift` `AgentsPill.render`, draw the Claude mark (as `AgentInfo.draw`/the tab bar does)
  instead of `sparkles`, add the tinted stroke, and in `AgentsRunning.label` use "ready" and "ask(s)".

## 4. Rows lack the marks, branch and highlight that make the rail scannable
- **Now:** each row is only a 7 pt dot and the name. There's no ✳ before workers, no ☆ before the Lead, and nothing
  on the Lead's right. The row for the tab you're on isn't highlighted (only hover is), so you can't see where you
  are.
- **Mockup:** "☆ ● Lead … main", "✳ ● fix-login … +42 −7". The current tab's row sits on a `rgba(255,255,255,.10)`
  rounded fill. FlowPromoted and ChatWorker also show a yellow branch chip (`solanum/fix-login`), or a blue
  "same worktree · Sources/Export/**" chip, under each worker, with a token count.
- **Image:** `audit/rail/01-rail-project.png`
- **Fix:** In `AgentRail.swift` `row(...)`, add a leading mark (a star symbol for the Lead, the Claude ✳ for workers)
  before the dot. Pass the Lead's branch as `right`. Fill the row whose pane is `activeTab`'s with the "on" tint. Add a
  third line with the worktree's branch chip or the claimed files (`WorkerInfo.worktree` / `claims`); tokens only if
  they're available.

## 5. No actions at the bottom; a new project with no workers is a dead end
- **Now:** nothing at the foot of the rail. After New Project Here (`make-project`), the rail shows only
  "…/repo · 0 workers" and the Lead, with no hint of what to do next and nothing to press.
- **Mockup:** footer buttons "+ New worker" and "Review 1 ready" (primary, purple) in AgentRail, "+ New worker" in
  FlowSpawn, and "Project: 9k tokens  + Worker" in FlowPromoted and ChatWorker.
- **Image:** `audit/rail/03-nonproject-and-new-project.png` (right half)
- **Fix:** In `AgentRail.swift` `project(_:)`, pin a footer to the bottom of the visible area: "+ New worker" (types a
  prompt into the Lead, or opens the propose flow) and, when any worker is ready, "Review N ready" (goes to the first
  ready worker / its diff). With 0 workers, add a short line: "Ask the Lead to split the work; workers show here".
  Also drop "· 0 workers".

## 6. The same state is worded three different ways
- **Now:**
  - fix-login, done with commits, reads "Ready to review · merges cleanly" in the rail, "Done" in the chip menu, and
    "done" in the pill.
  - bump-deps, waiting, reads "Needs you · in its tab" in the rail, "Waiting for you" in the chip menu, and
    "needs you" in the pill.
  - A working agent reads "Working…" in the rail's THIS TAB row (`a.status.label.capitalizedFirst`), "Working" for the
    Lead, and "Working…" in the chip menu.
- **Mockup:** "Ready to review · tests pass", "Asking · run npm install?", "Working · reading AuthStore.swift", with
  one vocabulary throughout.
- **Image:** `02-chip-pill-menu.png`, `03-nonproject-and-new-project.png`
- **Fix:** Put one `statusText(for:)` in `AgentRail.swift` (or `Projects.swift`) and use it from the rail,
  `TabBar.showGroupMenu` in `Tabs.swift` (the detail) and the pill's list. For waiting, show the question when it's
  known ("Asking · …").

## 7. The Lead's line hides that a worker needs you
- **Now:** with bump-deps waiting on a permission, the Lead reads "Waiting on csv-export". `leadStatus` lists only
  working workers, so the one that needs you is absent from the Lead's line. Meanwhile the pill says "1 agent needs
  you" without saying which.
- **Mockup:** the asking worker is called out ("bump-deps asks", in purple) both in the rail and in the pill.
- **Fix:** In `AgentRail.swift` `leadStatus`, when the Lead is done and any worker is `.waiting`, say
  "bump-deps needs you" first. Also give the Lead an activity line when working, as workers get, rather than a bare
  "Working".

## 8. Type is a size smaller and denser than the mockup
- **Now:** name 12.5 pt, status 11.5 pt, section headings 10 pt with no letter-spacing, status indented 16 pt, elapsed
  as "<1m".
- **Mockup:** name 13 pt semibold, status 12 pt (`#b8b1c9`), headings 11 pt semibold with 0.07 em tracking and 14 pt
  above, status indented 30 pt (under the name, past the mark and dot), right column 11 pt mono, elapsed in seconds
  early on ("12s", "20s").
- **Image:** `audit/rail/01-rail-project.png`
- **Fix:** In `AgentRail.swift`, bump the fonts at the top of `AgentRailView` and apply kerning to `section`. Move the
  name and status x positions once the leading mark from #4 is in, and make `elapsed` show seconds under a minute.

## 9. The project chip's dots sit inside the label chip
- **Now:** the dots are drawn inside the colored "repo" chip, 6 pt with a dark ring, so on the purple fill they read
  as muddy, and the chip grows with every worker.
- **Mockup:** the label chip stays just the name, and 7 pt dots with 4 pt gaps follow it on the tab background (then ×).
- **Image:** `audit/rail/02-chip-pill-menu.png`
- **Fix:** In `Tabs.swift` `drawChip`/`chipWidth`/`projectDotsWidth`, draw the dots after the chip's rounded rect
  rather than inside it, and widen the hit area (`onProjectDots`) to match.

## 10. Smaller issues
- **Files/Agents switch:** the switch is a full capsule at 11 pt. The mockup has a 7 pt-radius segmented box at 11.5 pt
  (AgentRail lists Agents first; the Flow mockups add Git). Fix in `FileSidebar.swift` `SidebarModeSwitch.draw`
  (radius 7, inner 5).
- **Chip menu:** In `Tabs.swift` `showGroupMenu`, the expression
  `t.worker != nil ? "No agent running" : "No agent running"` has two identical branches; a worker that's starting
  should read "Starting…". The menu also lists a long colors list under the project's rows, so the project items get
  lost. Consider putting colors in a submenu for project chips.
- **Non-project tab:** the rail's paragraph is two long sentences (image 03, left). The mockups have no such state; a
  one-line hint plus the button would read better.
- **New project with no workers:** the pill lists the entry as "repo › repo" because it isn't folded (`print-rail`:
  `agents=["repo › repo:Working…"]`). `foldProjects` only folds when workers exist. It should read "repo · Lead".
- **Narrow sidebar (200 pt), long worker names and light theme:** long names truncate with "…" and statuses clip
  cleanly. Light Modern reads fine (image 04). No overlaps were found.

## Not covered or uncertain
- **Budget:** limited to 3 snapshot runs, so some cases weren't covered: an empty window, worker right-click menus
  (Show Its Changes / Stop Worker), clicking the pill's panel, and New Project Here on a real Claude Code were not
  exercised.
- **Long worker name in image 04:** `worker-pretend` didn't match the 41-character worker, so it shows the fake
  worker's real state ("Claude Code ended"). That's the harness, not a bug, but I didn't check whether
  `ProjectTools.cleanName` shortens long names.
- **Snapshot window size:** the window came out at 1291×893, not the mockups' 800×625 (the session frame wasn't
  honored), so the crops are scaled to compare.
