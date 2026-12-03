# Chat view audit: compared with the mockups CH1–CH4

The audit was cut short at the Lead's request, so it covers the 10 findings that matter most. Comparisons were made
headlessly at commit c6920e3 with `./build.sh --no-install` and 4 snapshot runs from synthetic transcripts. The theme was
Solanum Default, whose accent #A584E8 matches the mockups. In each image the mockup is on the left and Solanum on the right.

Images: `audit/chat/ch1-plan-card.png`, `ch3-report-card.png`, `ch4-worker-question.png`, `edge-narrow-700pt.png`.

Not checked because of the budget: light theme, very wide panes, the model, mode and + menus, the report buttons with
live workers, removing a thumbnail, and the 128 MB real transcript (speed).

## 1. No pane header, so the conversation runs under the floating switch
The mockup (all four) has a header bar at the top of the pane. It shows the session's icon (✳, or ☆ for the Lead), its
name ("Solanum", "Lead", "bump-deps"), the branch in mono (a branch badge for a worker, plus "· a worker"), and a
segmented Chat | Terminal on the right, with a 1px rule under it. Solanum has no header. A small 132pt pill switch floats
at the top right, with the "1 agent done" pill under it. Once scrolled, messages are drawn underneath both of them, so
text overlaps the switch (see `edge-narrow-700pt.png`, top right).
**Fix:** in `Sources/ChatView.swift`, give ChatView a header strip (about 36pt, with a bottom rule). Draw the name,
branch and worker badge in it, host `ChatModeSwitch` there, and start the scroll view below it. `TerminalView.layout`
(the `contentTop` logic) would then stop offsetting the canvas.

## 2. A short conversation sits at the top, not over the input
In the mockup the messages are bottom-aligned (`justify-content: flex-end`): the newest message sits just above the
input and empty space is at the top. Solanum starts drawing at `contentTop`, so a short chat leaves a large empty gap
between the last card and the input (ch1, ch4).
**Fix:** in `ChatCanvas.render()` / `resize`, when the measured height is less than the visible height, start
`y` at `visibleHeight - contentHeight`.

## 3. The plan card is a different design (CH1)
| | Mockup | Solanum |
|---|---|---|
| Header | "Plan  3 workers, 1 kept here" | "1 piece kept here" |
| Summary | Not in the card (the assistant message above already says it) | Repeated in full, so the reasoning shows twice |
| Rows | One line each: mono name in a 92pt column, a badge, then a short dim reason | Name, right-aligned dim "own worktree", then up to 3 lines of the full task, with dividers between rows |
| Badges | Yellow `⑂ own worktree`, blue `▥ same worktree · Sources/Export/**`, grey `kept here` | Plain text; a shared folder reads "shared folder · files" |
| Kept piece | A row like the workers ("docs", `kept here`, reason) | A separate "Kept here" block |
| Buttons | Three bordered buttons, Start filled | "Edit plan" is a borderless accent link (`.plain`) |
| Hint | In the input's placeholder: `Or reply: "go", "keep deps here"…` | An extra line inside the card |
| Card colour | Neutral (`rgba(0,0,0,.24)`, white 11% border), indented 26pt to line up with Claude's text, max 86% wide | Accent-tinted, full width |

**Fix:** rework `drawPlan` in `ChatView.swift`. Drop the summary, draw one row per worker with a badge, add the kept row
and use `.secondary` for Edit plan. Move the hint into the input placeholder in `ChatView.draw` while an unanswered plan
is the last item. The task's first clause could serve as the reason, or `propose_plan` could take a short `why` per worker.

## 4. The report card shows the raw report text, not a per-worker summary (CH3)
The mockup's card is green-tinted and headed by a filled "Solanum" badge, "2 workers finished" and a dim "bump-deps
still running". Each worker then gets a section with:
- a status dot, its name, a branch badge and `+42 −7` in green and red;
- a dim facts line ("3 files · swift test passed · merges cleanly into main · 38k tokens");
- the worker's last message as a sentence;
- buttons: "Merge into main" (primary), Diff, Open thread.

Solanum draws a card titled "Solanum · worker report" whose body is the whole pasted report as Markdown: "fix-login
finished its turn (6 min).", "Branch …: 2 commits; 3 files changed, 42 insertions(+)…", file lists, `>` quotes and the
"(Look with worker_diff…)" instruction meant for the Lead. Under that come right-aligned Diff / Merge / Discard rows.
"Open thread" is missing. Discard is offered, which the mockup leaves out. Merge is offered even for a shared-folder
worker (the mockup has none, since that work is already in the checkout).
**Fix:** parse the report in Core (`ProjectReports`: the name, branch, shortstat, merge state, tokens and last message
are all in `text(_:)`'s lines) into a struct. Draw it in `ChatCanvas` as the mockup does, and hide the Lead-only
trailing instruction. Add "Open thread" (select the worker's tab). Label the button "Merge into <branch>" and hide
Merge when the worker has no worktree.

## 5. The question card is a menu dump, not an action card (CH4)
The mockup has a purple dot and a sentence title ("bump-deps wants to run a command"), the command in a dark mono box,
a dim context line ("in ~/…/bump-deps · writes package-lock.json"), and horizontal buttons ("Allow once" primary,
"Allow for this project", "Deny"). Under them a footnote says the Lead has been told too. Solanum titles the card
"Claude Code is asking", prints the screen lines in mono, lists the options as full-width numbered rows and ends with
"Answer in the terminal instead".

In my run the options weren't picked up from the screen, so only the fallback card showed: "Claude Code is waiting for
you in the terminal / Show Terminal". It has no explanation and is easy to miss (ch4). I'm not sure whether the cause is
my printf'd prompt or the parser.
**Fix:** in `drawQuestion`, recognise the common permission prompts in Core (`ChatLog.question`: the "Bash command" or
"Edit file" header and the command line). Give the card a title, a code box and short button labels (Yes → "Allow
once", "Yes, and don't ask again…" → "Allow for this project", No → "Deny"), laid out in a row like the plan's buttons.

## 6. Tool groups are plain dim text, not pills, and lose their detail (CH1, CH2, CH4)
The mockup draws a bordered pill (5% fill, 8% border, 7pt radius), indented 26pt, with a green status dot, a 12pt mono
label and a trailing `›`. Single calls are specific: "npm outdated · 9 packages", "Edit package.json · +7 −7", "Read
README.md". Solanum draws a leading chevron and dim 11.5pt system text with no fill. A single call gets the generic group
wording ("Ran a command", "Edited a file, ran a command") rather than its own summary. A failed call shows only as
" · one failed" in red text, whatever the number of failures (it should count them).
**Fix:** in `ChatCanvas.draw(.tools)`, draw the pill with a status dot (green done, grey pending, red failed). For one
call, use `c.summary` plus `+a −r`. In `ChatLog.groupSummary`, report "N failed".

## 7. The input bar differs in many small ways
- **Placeholder:** Solanum shows "Message Claude…  (⏎ sends, ⇧⏎ new line, esc stops it)". The mockup uses a
  context-aware 14pt placeholder: `Or reply: "go"…` under a plan, "Queue a message for when Claude stops…" while it
  works, and "Message bump-deps directly…" for a worker. The worker variant exists; the other two don't.
- **Chips:** the mockup's chips are text only ("Opus 5.5", "Ask before edits"), with a 1px border, at 11.5pt. Solanum
  adds SF symbols (cpu, hand.raised) and draws no border.
- **Send:** the mockup's send is a 30pt accent circle with a dark arrow, and becomes a stop button (■) while Claude
  works. Solanum's is 24pt with a white arrow, greys out when empty and never offers stop (Esc only).
- **Composer:** the mockup uses radius 14 and a darker fill (`rgba(0,0,0,.28)`). Solanum uses radius 12 and a
  lightened fill.

**Fix:** in `ChatView.draw` and `ChatInputBar.render`, pick the placeholder from the canvas state (busy, unanswered
plan). Drop the chip symbols and add a border. Size send at 28–30pt with a stop state wired to `controller.interrupt()`.

## 8. Messages: type, bubbles and Claude's mark
- **Type:** the mockup uses 14/22 (Inter) for body text. Solanum uses 13pt system with 3pt extra line spacing, so text
  looks small and dense next to the mockup at the same width.
- **User bubble:** the mockup's has a 1px accent border (35%) and a "tail" corner (14 14 4 14), max 72% wide. Solanum's
  has no border, uniform radius 12, max 82%.
- **Claude's mark:** the mockup uses an orange ✳ (#E8875A, Claude's colour). Solanum uses an SF "sparkle" in the theme
  accent (purple), the same colour as the user's bubble, which blurs who said what.
- **Width:** the mockup caps assistant text at 88% and indents cards and tools 26pt to line up under the text. Solanum
  runs everything the full width of the pane.

**Fix:** in `ChatCanvas` and `MarkdownLite`, set the body to 14pt with about 22pt line height. Use the Claude orange for
the mark (as the rail and tabs do). Add the bubble border and corner. Indent tool lines and cards 26pt and cap them at
about 86%.

## 9. Brief, busy line and "promoted" state (CH2, CH4)
- **Brief:** the mockup's "Brief from the Lead" card has a ☆ icon, a neutral background and the task alone. Solanum's
  only appears when the pane's tab is a worker (`isWorker`). Otherwise the whole raw brief ("You're "bump-deps", a worker
  in the Solanum project … Your task: …") shows as a user bubble (ch4). Even as a card, Solanum shows the whole brief
  boilerplate rather than just the task.
- **Busy line:** the mockup shows it as an orange ✳ line at body size ("Drafting the Export section… 20s"). Solanum's
  is small and dim.
- **After Start (CH2):** the mockup shows the user's press as a bubble ("Start 3 workers"), then a "Solanum · Started 3
  workers · this tab is now a project" card with an Undo button and a chip per worker with a status dot. Solanum only
  swaps the plan card's buttons for "Starting 3 workers…" / "Started". The "[Solanum] The user started your plan…"
  message then shows as a plain-text card.

**Fix:** in Core `ChatLog.prompt`, show only the text after "Your task:" in the brief. Draw the busy line like an
assistant line. Recognise the "[Solanum] The user started your plan" message and draw it as the started card with
chips. Undo (stop those workers) would be new.

## 10. Content is cut off rather than wrapped (edge cases)
- **Tool results:** opened results show only the first 14 lines. Long lines are cut at the box edge with no ellipsis,
  wrap or horizontal scroll, and there's no "show all" (`edge-narrow-700pt.png`).
- **Code blocks** behave the same: each line is drawn with `text(…, width:)`, which clips.
- **Tables** are drawn as their raw `| a | b |` source in mono, and long rows are clipped.
- **Thumbnails:** an attached picture that can't be read (here a missing path) shows as an empty bordered square with
  no warning.

**Fix:** in `MarkdownLite.draw` and the tool-result box, wrap or truncate with "…" and offer a "Show all N lines" hit.
Lay tables out in columns. In `ChatInputBar`, skip or flag images that fail to load.
