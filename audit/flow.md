# Projects flow audit (c6920e3) against the Flow mockups

I used a scratch repo (`/tmp/audit-flow-repo`) and two headless snapshot runs of `./build/Solanum.app`. The runs called
`make-project`, drove the MCP server (`--mcp solanum`) through JSON-RPC from the Lead's pane, used fake bash workers
(`SOLANUM_DEV_WORKER_COMMAND`), and ran the `project-report`, `chat-transcript` (a propose_plan transcript) and Stop
Project (chip dropdown) actions.

Evidence is in `audit/flow/`:
- Comparison images, mockup on the left and Solanum on the right: `01-start`, `02-new-project`, `03-spawn`, `04-plan`, `05-stop`.
- MCP transcripts: `mcp-run1.txt` and `mcp-run2.txt`.
- The claim hook's output: `claim-hook.txt`.

The time budget was cut, so I covered only the 10 findings below. I didn't compare FlowReport, FlowReport2,
FlowAddWorker, Main or MissionControl image by image, and I checked none of the cards' colours (see "Not checked").

Findings are ranked by how much they'd bother a user, biggest first.

## 1. The report says "merges cleanly", then Merge fails
- **What happens:** The Lead's checkout had an uncommitted `README.md`, and the worker `conflict` changed `README.md`.
  The report said "Its commits merge cleanly into your main", and the rail would have shown "Ready to review · merges
  cleanly". Then `merge_worker conflict` failed with git's raw output, including a stray
  "Updating 724901c..bff4727" line and "Please commit your changes or stash them" (`mcp-run2.txt`).
- **Why:** `mergeCheckScript` runs `git merge-tree` against HEAD only, so it ignores the working tree.
- **Mockup:** FlowReport2 shows "merges cleanly into main" as a promise that holds.
- **Fix:** In `ProjectReports.mergeCheckScript`, also check the branch's changed files against
  `git status --porcelain` in the Lead's folder. Report a new case, "touches files you have uncommitted: README.md",
  in the report, in the rail (`AgentRail.workerStatus`) and in `Projects.mergeWorker`'s error. That error should say
  what to do: commit or set aside those files first.

## 2. Stop Project throws worker branches away silently
- **What happens:** I ran Stop Project with an unmerged worker (`conflict`, one commit). It closed the worker tabs and
  ended the project. The worktree and branch `solanum/conflict` stayed on disk, nothing on screen said so, the Lead
  wasn't told, and the Lead's tools can no longer reach the branch ("no worker named"). See `05-stop.png` and the
  `git worktree list` at the end of run 2.
- **Mockup:** FlowClose shows a "Close the Solanum project?" dialog listing each worker with unmerged work: its line
  counts, and Merge / PR / Keep / Discard for it. It also has a "Remove the worktrees and branches" checkbox and
  "Turn back into a group".
- **Fix:** In `Projects.endProject` (Sources/Projects.swift), show a themed sheet before closing when any worker has
  commits or uncommitted changes. Reuse `mergeWorker` and `cleanUp` for each row, and tell the Lead what was done with
  `Projects.tell`. The rail's "Stop Worker" (`AgentRail.close`) has the same problem.

## 3. The plan card can't show "same worktree" workers, or why each piece is split
- **What happens:** In `04-plan.png`, each worker row is its name, a plain-text "own worktree" on the right and its
  full task (up to 3 lines). The card's summary also repeats the assistant's message just above it word for word.
- **Mockup:** FlowPropose and ChatPropose have one compact line per worker: name, a coloured chip ("own worktree ·
  solanum/fix-login" or "same worktree · Sources/Export/**"), and a short reason ("risky auth change, wants its own
  branch"). They also have a "kept here" row for each kept piece.
- **Why:** `worktrees` is one flag for the whole plan (`ChatPlan.worktrees`), so a plan can't mix the two kinds the
  mockup shows, and there's no `why` field.
- **Fix:** Let each worker carry `worktree: bool` and `why: string` in `ProjectTools.definitions` and `ChatPlan`, and
  honour the per-worker flag in `startWorkers`. Draw the chips in `ChatView.drawPlan`. Hide the summary when it
  matches the assistant text just before it.

## 4. Before anything starts, the rail looks empty and "New Project Here" is easy to miss
- **What happens:** In `01-start.png`, a plain tab's Agents side is a grey paragraph and a small secondary
  "New Project Here" button. Other agents are only counted ("N more running… the agents pill lists them").
- **Mockup:** FlowStart has a "Start a project here" card with a primary "New project" button and a line on running
  Claude yourself instead. Below it is a RUNNING ELSEWHERE list with each agent's state and its group chip.
- **Fix:** In `AgentRailView.render` (Sources/AgentRail.swift), draw the offer as a tinted card with a primary button,
  and list `AgentsRunning.shared.entries` as rows that open their tab when clicked.

## 5. New Project Here gives almost no feedback, and has no setup step
- **What happens:** After `make-project` (`02-new-project.png`), the tab just gets a purple chip and the rail shows
  "Lead · Claude Code isn't running · 0 workers". There's no toast or undo. The user can't choose a folder or name,
  what workers may do without asking, whether to include uncommitted changes, or how many workers at most.
- **Mockup:** FlowNewProject has a "New project" sheet: Folder, Name, an optional first message to the Lead, the
  workers' permissions, "Start them from: Last commit / Include my 2 changes" and "At most N workers". FlowPromoted
  has a "This tab is now a project · Undo" toast.
- **Fix:** Add a toast with Undo (it would call `Projects.dissolve`) in `Projects.makeProject`. Consider the sheet in
  `newProjectHere`; at least the first message, which could be sent after `ProjectTools.leadIntro`.
- **Code-reading notes on the restart path** (`newProjectHere`; I couldn't test it without real Claude Code):
  - **Wrong session:** `claude --continue` resumes the folder's most recent session, which may be another tab's in
    the same folder. Resuming by id (`claude --resume <id>`, which `Projects.session(of:)` already finds) is safer.
  - **Text already typed:** `/exit` is typed without clearing what's already in Claude Code's input box first.
  - **Busy session:** it also isn't checked whether Claude Code is mid-turn.

## 6. The rail shows less than the mockup for each worker, and has no way to add one
- **What happens:** In `03-spawn.png`, each worker shows a name, "+2 −1" and a status line.
- **Mockup:** FlowSpawn, FlowPromoted and FlowReport2 also show:
  - each worker's branch or "same worktree · glob" chip, tokens and elapsed time;
  - setup progress ("Setting up its worktree · cloning node_modules");
  - "Project: 9k tokens";
  - a "+ New worker" button, with the FlowAddWorker sheet behind it (Name, Task, Own worktree, Reports to the Lead,
    Start from).
- **Problem:** Adding a worker exists only through the Lead's `start_workers`, which works: `conflict` joined a
  running project in run 1. The user has no button for it.
- **Fix:** Add the chip, tokens and elapsed time to `AgentRailView.row`, and a "+ Worker" button that opens a small
  sheet calling `Projects.call("start_workers", …)` for the Lead's pane.

## 7. The tab bar spreads the project out instead of showing it as one chip with status dots
- **What happens:** In `03-spawn.png` every worker is a full tab in the window's tab bar (Lead plus 4 workers). The
  Lead's tab keeps its folder title.
- **Mockup:** FlowSpawn, Main and MissionControl show one chip, "Solanum ●●●●", with a dot per worker coloured by its
  state. The workers appear in a second row only inside the project (Main), and the Lead is labelled "Lead".
- **Fix:** In the chip drawing in `Sources/Tabs.swift`, draw the worker status dots on a project's group chip, and
  collapse its worker tabs by default (`setCollapsed`). Name the Lead's tab "Lead" while it's in a project.

## 8. Reports reach the Lead as raw text, not the structured card
- **What happens:** The report message (see `print-reports` in run 1) is plain lines:
  "fix-login finished its turn (6 min).", then "Branch solanum/fix-login: 1 commit; 1 file changed, 2 insertions(+)…",
  then a git `--stat` line. The chat card draws it as Markdown with Diff / Merge / Discard rows under it.
- **Mockup:** FlowReport2 and ChatReport have one block per worker: name, branch chip, +42 −7, "3 files · swift test
  passed · merges cleanly into main · 38k tokens", the one-line summary, then "Merge into main", "Diff" and
  "Open thread" beside that worker. They also say "bump-deps still running".
- **Gaps:**
  - "Open thread" is missing.
  - Shared-folder workers would still get Merge, which can only fail ("no branch to merge"); see #9.
  - Nothing says which workers are still running.
- **Fix:** In `ChatView` `.solanum`, parse each report section (`ProjectReports.workerNames` already finds them) and
  draw it as a structured row from the facts. Hide Merge for workers without a worktree, add "Open tab", and add the
  "N still running" subtitle.

## 9. Shared-folder workers: the claims work, but the replies have holes
- **Works:** The claim hook refuses edits outside a worker's files (`claim-hook.txt`):
  - `README.md` and `Sources/Auth/AuthStore.swift` exit 2 with a clear reason;
  - `docs/guide.md` exits 0.
  Overlapping claims are refused with a precise message ("b's Sources/Auth/AuthStore.swift overlaps a's
  Sources/Auth/**. Nothing was started.").
- **Holes:**
  - `merge_worker` for a shared worker is an error, so the report card's Merge button for it fails.
  - `discard_worker` "closes the tab, its changes stay", which is the opposite of what "Discard" means on the card.
  - `worker_diff` gives "everything uncommitted there, yours too" rather than only the worker's claimed files, even
    though `refreshLive` already filters by claims.
- **Fix:** In `Projects.workerDiff` and the chat's Diff, limit the diff to the worker's claimed paths. Label the card's
  buttons for shared workers "Accept" / "Revert its files" and give them matching behaviour, or hide them.

## 10. Small wording problems in the MCP replies
These are all in `Projects.startWorkers` and `ProjectTools`:
- "Started 1 worker in worktrees of their own"; "Started 1 worker: hook-test, each in a tab beside yours".
- 7 workers gets "Only 6 more workers can start (at most 6 at once)." It would be clearer as "You asked for 7; at most
  6 run at once. Nothing was started."
- After New Project Here, the first `start_workers` reply says "They joined the project" rather than telling the Lead
  the workers started.
- `project_status` showed a fake shared worker as "starting" after its script had already run. This may be an
  artefact of the fake worker (it isn't Claude Code); I didn't verify it.
- `merge_worker`'s failure text passes git's stdout and stderr through unfiltered (see #1).

**Fix:** pluralise from the count, and trim git output to the lines that say what's wrong.

## Not checked
- **Card colours and button visibility.** In the snapshot the plan card looked saturated orange with one button hard
  to see, but the window PNG has transparency, so I can't tell real contrast from compositing. Check it in a visible
  run.
- **Comparisons not made image by image:** FlowAddWorker, FlowReport and Main/MissionControl (diff over chat, per-worker
  cards). The differences listed above come from reading the code.
- **Busy worker:** the "worker still working" refusal in `merge_worker` (fake workers aren't Claude Code, so there's no
  `.working` state).
- **Real Claude Code:** the New Project Here restart path.
