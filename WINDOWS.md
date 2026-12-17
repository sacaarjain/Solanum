# Solanum on Windows

Work happens on the `windows-compat` branch. The Mac app keeps building and passing its tests at every step.

## How the code is laid out

| Folder | What's in it | Built on |
| --- | --- | --- |
| `Sources/Core` | Logic with no drawing. Foundation only. | Both |
| `Sources` | The Mac app, which moves into the other folders piece by piece. | Mac |
| `Sources/UI` | Interface logic with no drawing calls, such as where the tab bar's parts go. | Windows, and the Mac later |
| `Sources/Windows` | The Windows app. | Windows |

Each system compiles its folders into one module with `swiftc` (`build.sh`, `build.ps1`). Staying in one module means
no `public` on everything in the core, and no cross-module cost in the emulator's per-byte loops.

## Milestones

Each one ends with something that can be checked. GitHub's Windows machines build and test every push to this branch
(`.github/workflows/windows.yml`), so the laptop is only needed from milestone 3.

| # | Goal | Checked by |
| --- | --- | --- |
| 1 | The emulator and its self-tests run on Windows | CI |
| 2 | ConPTY: a real shell's output reaches the emulator, including PowerShell's prompt hook | CI |
| 3 | A window showing a working terminal: typing, colors, resize, copy and paste | Laptop |
| 4 | A shared canvas, with the terminal view, tab bar and status bar drawn from one codebase | Mac snapshots, laptop |
| 5 | Tabs, panes, sessions, shortcuts, the command palette, and choosing a shell for each tab | Laptop |
| 6 | Sidebar, git, Git Changes, Git Graph, project search and links | Laptop |
| 7 | File editor, previews, settings and the theme editor | Laptop |
| 8 | ssh browsing, agents, Quick Terminal, Keep Awake, and an installer with updates | Laptop |

## Choices so far

- **Moving the Mac over:** the tab bar and status bar are drawn on Windows first. The Mac keeps its own until it can move
  across with snapshots to compare, so the app in daily use isn't put at risk along the way.
- **Interface:** Win32, Direct2D and DirectWrite through Swift's `WinSDK` module, with no WinUI dependency. Menus and
  flyouts are drawn by Solanum to match Windows 11, using the sizes and colors from the mock-ups.
- **Local scripts:** Git for Windows' `sh.exe` runs the same git and search scripts the Mac uses.
- **Shortcuts:** Windows' Ctrl is the Mac's Command, Alt is Option, and Shift is Shift. There's no key for the Mac's Control
  beside it, because Fn can't be detected.
  - A key the app claims is the app's, whatever's running, Claude Code included. A program can't get that key, by choice:
    Ctrl+T new tab, Ctrl+Shift+T reopen a closed tab, Ctrl+W close tab (no confirmation yet), Ctrl+Shift+W also closes the
    tab until there are several windows. Later features may claim Ctrl+N, B, O, S, Q and G the same way (Ctrl+F finds in a file or the terminal, Ctrl+H
    replaces in a file that has the keyboard).
  - Programs keep the keys the app doesn't claim, including Ctrl+A, D, E, H, J, K, L, R, U and Z.
  - Ctrl+C copies when something's selected and interrupts otherwise; Ctrl+V pastes, except in full-screen programs and for
    an image going to Claude Code; Ctrl+X cuts a selection in the line being typed; Ctrl+1 to 9 pick a tab.
  - Ctrl+Shift+P is the command palette, which stands in for the Mac's menu bar.
  - Ctrl+B and Ctrl+Alt+B show the left and right sidebars, and Ctrl+Shift+B pins the left one to its folder.
  - Ctrl+` and Ctrl+Shift+` go through the project the tab you're in belongs to, its Lead then each worker (back with
    Shift), as the Mac's ⌃` and ⌃⇧`; outside a project they beep. (The key left of 1 on a US keyboard, VK_OEM_3. Programs
    don't need it: a terminal sends it as Ctrl+Space's NUL, which Ctrl+Space still sends, and Claude Code has no use for it.)
  - Splits: Ctrl+Alt+D splits right, Ctrl+Shift+D moves a tab to the other column, Ctrl+Alt+W closes the split. Ctrl+D
    stays the shell's (end of input), unlike the Mac's ⌘D.
  - Ctrl+Shift+O is Go to Folder, Ctrl+Shift+F Search in Project Folder, Ctrl+Shift+G Git Graph and Ctrl+Shift+S Git Changes (the Mac's
    ⌃⌘G and ⌃⌘S), Ctrl+Shift+R restarts, and Ctrl+click opens
    a link.
  - In a sidebar, the Mac's and Explorer's keys: Enter or F2 renames, Space or Ctrl+Down shows the file, Delete sends to
    the Recycle Bin, Ctrl+C, X and V copy, cut and paste (with Explorer too), Ctrl+Shift+C copies the path and
    Ctrl+Shift+N makes a folder. A click shows a file above the terminal; a double click opens it in its app.
  - Commands, as the Mac's ⌘↑ ⌘↓ ⌘J ⇧⌘C ⌥⌘C ⌥⌘R: Ctrl+Up and Down step through finished commands (and each prompt of a
    Claude Code session), Ctrl+J searches the prompts sent and commands run, Ctrl+Shift+C copies the command (a
    selection, when there is one), Ctrl+Alt+C copies it with its output, and Ctrl+Alt+R runs it again. Shift+Enter makes
    a new line in Claude Code and at a shell's prompt, sending the line feed Ctrl+J used to.
  - More of the Mac's: Ctrl+Shift+E collapses the picked (or last) command's output to "⋯ N lines hidden" (a click shows it
    again; the palette collapses or expands them all), Ctrl+Shift+K clears the buffer (⌘K), Ctrl+Shift+H searches the
    shell's history and what's been run (⌃H: Enter puts one at the prompt, Ctrl+Enter runs it), Ctrl+= Ctrl+- and Ctrl+0
    size the text, and F11 is full screen. Snippets are in the palette (Enter to edit one, Ctrl+Enter to run it), with
    Save Command as Snippet and Edit Snippets, in the Mac's snippets.json; Refresh Tab has the program redraw.
  - Keep Awake (Ctrl+Shift+A, the Mac's ⇧⌘A): Windows has no caffeinate, so Solanum asks Windows itself to keep the PC
    and display awake for Settings' length (8 hours to start with). Its cup sits after the console button in the
    status bar, a teacup on its saucer, in the accent color with its steam waving while on, and grey and still while off; the pointer on it shows the time left, and a click
    starts it, or while on, offers Add 1 Hour, Subtract 1 Hour and End Caffeinate. Quitting Solanum ends it.
  - Send to Chat (Ctrl+Alt+S, the Mac's ⌥⌘S): the picked (or last) command and its output go to a coding agent's chat,
    one running in any tab or a new one with an agent found on the PATH, as a paste that waits in its input box. Its
    menu shows each chat's agent mark and its tab group's chip, and the tab of the chat under the pointer is marked in
    the tab strip (its chip, in a collapsed group), as on the Mac. When
    it can't be pasted safely it goes on the clipboard, with a card saying so. Settings › Preferences › Continue Agents
    has the command that continues each agent on restore (continue-command-<agent>, as on the Mac).
  - The pointer over a finished command shows its badge (✓ 1.2s, ✕ exit 1 · 3s) with Send to chat and Copy output, as
    on the Mac; Ctrl+click picks several (the Mac's ⌘-click), with a bar to Copy All, Send to Chat or Clear them.
  - In a file, as the Mac's ⌘F and VS Code's: Ctrl+F finds and Ctrl+H replaces ("3 of 12", every match shaded), Enter
    or F3 steps on and Shift with them back, Alt+C, Alt+W and Alt+R match case, whole words and regular expressions
    ($1 and the like in the replacement), Tab moves to the Replace field, Ctrl+Enter there replaces all, and Esc closes
    it with the match selected.
  - In the terminal, Ctrl+F is the Mac's ⌘F bar at its top right: All, Commands or Output, "3/12", Enter and
    Shift+Enter to step, matches in yellow and the current one in orange. From a sidebar it finds in the file showing.
- **Search in Project Folder** (Ctrl+Shift+F, or a sidebar's magnifying glass for its folder), as on the Mac: each file a header with its matching lines under it, a
  count of results and files, 20 seconds at most, and a result opens its file (on this PC or the ssh host) with the
  query selected on its line.
- **Logs**, as on the Mac: `.log` files, and any file with a logger's color codes in it, are colored by level, time,
  thread, logger, stack trace and the message's numbers, strings and paths; error and warning entries are tinted, stack
  traces and all, and color codes are hidden and shown as the colors they ask for. The header's palette button picks
  the format (Automatic, the built-in one or an imported logging config) and the colors of each level and field, and
  adds markers: text picked out wherever it appears, such as `[FAIL]` (the selection is offered). They're kept in
  `%APPDATA%\Solanum\log-formats`, in the Mac's rules files. A custom color is a hex in the rules file for now.
- **Motion**: a new theme's colors ease in over a third of a second; a group's tabs slide into its chip and back out;
  a sideways swipe scrolls a tab's file sub-tabs as it does the tabs. All of it stays still when Windows' animation
  effects are off.
- **Prompts sent to Claude Code** show in a box in the theme's accent with a border, in place of the grey Claude Code
  paints behind them (Core's `PromptBands` finds them).
- **Window tests by section**: `Solanum-test --window-test groups,ssh` runs just those sections (each step is named
  "section: what"), stopping at the first failure; with no list it runs them all.
- **Dropdowns** are one component everywhere, drawn as the Mac's: frosted and rounded, with a search box, headings,
  a group's chip, an agent's mark, an icon, detail text or keys as each needs. How they filter, where the highlight
  starts and how the arrows move is Core's (`Dropdown`), shared with the Mac's ThemedDropdown.
- **Git Graph and Git Changes**, as on the Mac: the graph's toolbar searches messages or a hash (with .* and Aa) and
  filters by Branch, User, Date and Paths, each a dropdown under its button with a search box, git doing the filtering
  (Ctrl+F there goes to the search, Esc clears the filters, then closes it). Git Changes splits Staged, Changes and Untracked, each with its own Stage All, Unstage All
  or Discard All (which asks first).
- **Pages above the terminal:** as on the Mac, Git Graph, Git Changes, a commit's changes and files open in sub-tabs above
  the tab's terminal, which stays below (the line between drags, and the strip's terminal button hides it). Clicking
  them gives them the keyboard and clicking the terminal takes it back; Ctrl+W closes the page that has it. In Git
  Graph, resting on a commit shows its card and clicking it opens its changes. Files are previews for now (text and
  images); editing comes with milestone 7.
- **Shared with the Mac, in `Sources/Core`:** syntax for JSON, YAML and XML (`Syntax.swift`: the Mac colors it in
  AppKit, Windows draws it), Beautify (`Prettifier.swift`: XML through Foundation's XMLDocument on the Mac, re-indented
  elsewhere), the kinds of file for icons (`FileKind.swift`), VS Code's languages by file name (`VSCodeLanguages.swift`),
  git's models, Markdown parsing, find in a file (`EditorFind.swift`), project search (`SearchModel.swift`), log
  coloring and its formats and markers (`LogFormat.swift`, `LogFormatStore.swift`), and the emulator. The Mac's own
  files keep only what draws.
- **Art:** `Tools/MakeWindowsArt.swift` renders the Mac's flower, tab prompt and app icon into `Sources/Windows/ArtData.swift`
  and `Support/Windows/Solanum.ico`, until the drawing itself is shared.
- **Closing the last window:** it saves the session (`%APPDATA%\Solanum\session.json`: tabs, their folders, names, groups
  and recent output, the split and the window's frame) and exits, and the next launch restores it. Closing the tabs one
  by one starts over. ssh tabs come back on this PC, with what they showed.
- **Restarting:** Ctrl+Shift+R restarts into the newest build with everything back (Ctrl+Alt+Shift+R starts fresh), as the
  Mac's ⇧⌘R and ⌥⇧⌘R. `build.ps1` builds while Solanum runs, moving the running `Solanum.exe` aside, and
  `.\build.ps1 -Restart` restarts it into the new build when done.
- **Shells:** Solanum finds PowerShell 7, Windows PowerShell, Command Prompt, Git Bash and each WSL distribution, and
  also takes a custom command. New Tab opens the default shell, a menu beside it opens any other, and Settings picks the
  default. A restored tab comes back in the shell it was using. Blocks and folder tracking use each shell's own hook:
  PowerShell's is done, Git Bash and WSL reuse the bash hook, and Command Prompt gets what its `PROMPT` can report (no
  exit status or command start).
- **The card look:** the sidebars, a tab's files and each terminal are rounded cards on the tab bar's color, as on the
  Mac. Layout and hit-testing are unchanged: `TerminalWindow.drawCards` draws the gaps and rounded corners over what's
  already drawn (`sol_canvas_backdrop_frame`), then the outlines, and opens each active tab onto its card.
- **Per-tab history:** each PowerShell tab points PSReadLine at its own file (`%APPDATA%\Solanum\history\<id>.txt`, the
  id kept in the session), so Up gives what ran there. The hook also appends every command to the shared file, so
  Ctrl+R and Command History see them all.
- **Big files:** files over 16 MB and logs over 1 MB open read-only, at their end, and fetch 64 KB pieces as you scroll
  (`FileEditorPanel.pager`). Line numbers appear once the lines before the window are counted, on the host for ssh.
- **Sharing a theme** (`ThemeShare.swift`): Share Theme… in Settings › Appearance (and on a theme's right-click menu) packs one of
  your own with Core's `ThemeMarketplace.package` and, after asking, opens a pull request with `gh` (`shareScript`, in Git for
  Windows' sh); without `gh` signed in, the folder goes to Downloads and the repository's upload page opens.
- **Theme icons:** `ThemeIcon` (the theme's "icon": a planet, the flower, none, or a picture in the themes folder).
  GIF frames are composed by `sol_canvas_load_image_frames` and play while shown. Picking the Quantum Moon as the icon
  brings its tricks.
- **The chat view:** Claude Code in a tab as a conversation, as on the Mac (`ChatController.swift` and the other
  `Chat*.swift`). It reads the session's transcript (`%USERPROFILE%\.claude\projects\<folder>\<session>.jsonl`,
  the session from `ClaudeImages.session`) with Core's `ChatLog`, and types into the same Claude Code: a message is
  pasted, then Return; a slash command typed; a question's buttons press its option; Shift+Tab and `/model` for the
  mode and model. The header with the Chat | Terminal switch takes the top of the tab while Claude Code runs (in
  either view, so switching doesn't resize the terminal); `TerminalWindow.area(for:)` leaves it out. Each item is laid
  out once as ops (`ChatOp`) for its width and state and kept, and text widths are kept by piece, so a long chat draws
  as cheaply as a short one. The rules that don't draw (wrapping, tables' columns, the box's editing, turns, a
  message's pictures) are Core's `ChatText`, `ChatInputText` and `ChatPictures`; `ChatSample` is the transcript the
  window test (`chat view:`) and the Mac's `chat-transcript:` snapshot both show. The cards' buttons go through
  `Projects.call`. Selecting the conversation's text and its turns (`ChatSelection.swift`) work from what the last
  frame placed (`ChatPlaced`): each text op is a run to select in, and your messages' bubbles are where a click picks
  a turn. The terminal's turn commands (Ctrl+Up and Down, Ctrl+J, Ctrl+Shift+C, Ctrl+Alt+C, Ctrl+Shift+E,
  Collapse/Expand All) act on the chat while it shows. Pictures (`ChatPictureBox.swift`): a copied one is saved as a
  PNG in %TEMP% (`ChatClipboard`: the clipboard's "PNG", else its bitmap read by `ChatPictures.rgba` and saved by a
  canvas), and sent as its path pasted on its own where its "[Image #N]" is, which Claude Code takes as a picture.
  Esc and the box's Stop (`ChatStop.swift`, as the Mac's) stop Claude for good: Esc again while it goes on (Core's `AgentStop`,
  the tab's agent looked at now each time, `refreshAgent(now:)`, not once a second), "Stopping…" meanwhile. What was queued is
  brought back to the box first, over what's being written, and so is the message it was on if it hadn't begun to answer, their
  pictures numbered apart (`ChatPictures.numbered`). Under what's queued are Send now (one Esc: Claude Code goes on with its queue) and Edit,
  which is ↑ in an empty box too: the queue comes back to the box and Claude goes on (`pullQueued`). A side question (/btw) is
  a card at the end (`sideCard`), read from Claude Code's panel by Core's `ChatSide` and in full from the transcript
  (`sideAnswers`); one longer than the panel is read whole by paging it once (`ChatSidePanel`, `sideReading`), and arrows (or
  ← and → in an empty box) go between its questions. What's typed asks it another, and Esc closes it before it stops Claude. The window test's `chat stop:` steps
  (`ChatStopWindowTest.swift`) have a stand-in for Claude Code that answers keys as it does (`PretendClaude`). A command's menu (/mcp, /agents) is read off Claude Code's screen
  (`ChatLog.screenMenu`) and drawn over the box, with "Opening /mcp…" until it's there (`watchForMenu`).
  Anything else a command puts in the prompt's place (`ChatLog.hasPrompt`, `pageRows`) is drawn over the box as it is on that
  screen, every key going to it. A message Esc took back before Claude answered is greyed where it is while it's edited, and
  the next one takes its place (`editingID`, `isReplaced`).
  A Lead's chat tells its workers apart (Core's `ChatWorkers.swift` decides whose each part is, who has left the project
  and what still waits for you; `ChatWorkerReader` runs with the transcript's reading, off the window's thread, when what
  it's from changed: `WorkersFrom`). Each has its own color (`WorkerTint.swift`, kept in `ProjectInfo.colors` and the
  session) on its cards, its name, its chips (gray once it's left) and the line at the chat's left edge (`drawThreads`). An item
  is laid out again only when its worker changes or it names one whose color or place changed (`workersLook`), and each of Claude's
  messages is read once (`ChatBlocks`), so another width only lays it out. Reply (`ChatReplies.swift`) puts what's
  picked, or a whole message, in the box as "> " lines, which stay plain text and are drawn as quotes there and in what
  you sent; Ctrl+R does it for what's picked. "Needs you" (`ChatNeedsYouBar.swift`), over the box, lists the questions still
  waiting in any Claude chat but a worker's, the newest at the top, and workers stopped on one in their own tabs; it gives way
  to the lists that open over the box. A question stays until it's answered or Claude checks it off (settle_questions; Core's
  `ChatQuestions`); those closed by hand are kept in `chat-questions.json` by the config. A Lead's chat can show only one
  worker (`ChatController.focus`, set with `focus(on:)` in `ChatFocusing.swift`; Core's `ChatFocus` says what shows): from the
  header's filter (`ChatFilterBar.swift`), a click on its name, or its card. Those layouts are kept apart from everyone's
  (`layoutID`), and the next frame puts what was in view back in place (`pendingPlace`). Code, tables and quotes have a Copy
  button (`ChatCopies.swift`), a quote copied as HTML too (Core's `MarkdownHTML`). The window test's `chat workers:` and `chat filter:` steps
  (`ChatWorkersWindowTest.swift`, `ChatFilterWindowTest.swift`) and nine of the parity scenes show `scripts/parity/chat-workers.jsonl`.
  Codex has the same chat (`isCodex`): its records are read by Core's `CodexLog` into `ChatLog`, from the files `CodexFiles`
  finds (several for one conversation, once you go back to an earlier message or fork it), and its box, busy line,
  questions and menus are read off its screen by `CodexScreen`. `CodexTabs` finds which conversation a tab is on: by the name
  Codex puts in its title, and when it was started (what a process has open, which the Mac looks at first, isn't to be had
  here). It can't give back what's queued, so there's no Edit, and ↑ goes through what you've sent. A full page of its own
  (/resume) says to answer in the terminal. The window test's `chat codex:` steps are in `ChatCodexWindowTest.swift`.
  Antigravity (agy) has it too (`isAgy`): Core's `AgyLog` reads its log (brain\\<id>\\.system_generated\\logs\\transcript_full.jsonl),
  `AgyScreen` its screen (its box is as Claude Code's), and `AgyTabs` finds the conversation by its window title, else its
  folder's latest (the Mac sees the one it has open). Its queue is read off its screen, and Send now is its Alt+M. The
  window test's `chat agy:` steps are in the same file.
- **The Agents side and rings**, as on the Mac: the left sidebar's title row has a Files | Agents switch whose thumb glides
  to the word picked (Show Agents in Sidebar in the palette), the two sides going by under it as if on one strip (`FileSidebar.side`). Each tab keeps its own, kept in the session (`sidebar`),
  and a project starting in a window whose sidebar is out shows Agents, on its Lead's and workers' tabs too. The Agents side (`AgentRail.swift`) follows the
  tab shown: a project's Lead and workers, each with its state in the Mac's words (Core's `AgentRailStatus`), lines
  changed and what it left running; then the project's other tabs. Ctrl+Tab (and the palette's Next and Previous Tab)
  passes over workers, the project's group folded or not, and over tabs hidden in a folded group, staying in the column with the
  keyboard while split; Ctrl+` goes between a Lead and its workers. A plain tab offers New Project Here, which asks the engine for `new_project_here`. An agent that's stopped but
  still waiting (Core's `AgentHold`, in `AgentWaits.swift` with the Mac) has a ring for its dot, orange on a command it
  started that will end, teal for a Lead on busy workers or reports to come, on its tab, the Agents side, the group
  chip's menu (which lists a project's tabs) and the agents pill, whose summary counts them apart ("1 agent waiting on
  workers"). The pill folds a project into its Lead's entry ("Lead + 2 workers") and hides in a window showing the
  Agents side. The tabs an agent opened (open_tab) hang under it on the Agents side, as the Mac's do: each tab's name and what its command is doing (starting, running 12s, done, exit 1, or its own agent's state; Core's `OpenedTabState`), a click going there; the tab you're in, if an agent opened it, shows that agent first. They count toward its hold too. The edge strip
  (`pill-placement = edge`) isn't on Windows yet.
- **Whose files**, as on the Mac: in a project with more than one checkout the Files side has tabs over the tree
  (`FilesTabs.swift`; the rules are Core's `FilePlaces`, which takes Windows' paths with either slash and in any case). A click
  goes to the same folder there, with the folder path and the branch in the status bar, until another tab is shown; a Lead's
  chat filtered to a worker does the same (`TerminalWindow.followChat`). That's the tab's `pickedFolder`, never a pin, and
  isn't kept. The repository's worktrees are read once for these tabs and the Agents side's old worktrees (`WorktreesRead`).
  A worker's copy of an open file has its color and name on its header, and its square on the sub-tab (`FileOwner.swift`).
- **Cards** (forms, questions, the command palette) are frosted glass with the window dimmed around them, not under them
  (`GlassCard.swift`). An agent's page lists that agent's pages in its bar (`WebPagesOfAgentWindows.swift`). The window test's
  steps for these and for whose files are in `FilesTabsWindowTest.swift`.
- **Projects** (the Mac's Projects.swift and AgentTabs.swift): Claude Code in a tab calls Solanum's tools through
  `Solanum.exe --mcp solanum` (registered with "Projects: Let Claude Code Start Workers" in the palette, or first use of
  "Projects: New Project Here"), which passes each call to the app over the named pipe `\\.\pipe\solanum-<pid>`. Every
  tab's shell has `SOLANUM_SOCKET` (the pipe) and `SOLANUM_PANE_ID`; without them the relay walks up its parent processes
  to the app and the tab's shell. The MCP loop itself is Core's (`MCPServer`), shared with the Mac, reading stdin through
  FileHandle so the windowed Solanum.exe can serve it. Differences from the Mac:
  - A worker's name, place, ports and the Lead's env (with `$SOLANUM_PORT` and the like expanded) are in its shell's
    environment from the start; only the setup (through Git for Windows' sh) and Claude Code are typed, in PowerShell's,
    cmd's or a POSIX shell's syntax (Core's `WorkerLaunch`).
  - Its brief is written to `%TEMP%\solanum-briefs` and Claude Code starts with a short prompt pointing at that file:
    the brief itself, quotes and new lines and all, doesn't survive PowerShell 5.1, cmd and npm's `claude.cmd`.
  - Folders of packages and build output (node_modules and the like) aren't brought into a worker's worktree, as Windows
    has no APFS clones and a copy takes minutes; `.env` files and local settings are copied. Claude Code's memory is
    shared as a link, or failing that (links need Developer Mode) a directory junction.
  - A project outlives its last worker: its Lead, name and group stay for the next ones. It ends when the Lead's tab
    closes, or with Stop Project… in its chip's menu (`Projects.stopProject`), which asks what to do with unmerged work.
  - Removing a worker's worktree waits for its tab's shell to go and tries again, as Windows won't delete a folder a
    process is still in.
  - An opened tab whose shell ends closes (Windows tabs go with their shell), and its agent is told so.
  - propose_plan keeps the plan (`ProjectBook.plans`) for the chat's card; until a tab shows one, the Lead is asked to
    write the plan out.
  - `--claim-check` is the hook sharing workers run before each edit. Everything else (reports pasted into the Lead
    when it's free, questions, tell_worker, merging, claims, project_status, the tab tools and their notices, projects
    kept across a restart with workers resuming when their Lead does) is as on the Mac. The window test's "projects:"
    section runs the relay and the tools with `Projects.devWorkerCommand` in place of Claude Code.
- **The edge strip** (Settings › Pills go › Edge strip, `pill-placement = edge`), as on the Mac (`EdgeStrip.swift`): the
  terminals give the status bar's height at their right to a strip with a dot for each agent (rings as above, ringed again with news)
  and, under a rule, a green and red bar for the focused tab's latest prompt's changes with how many files and, sideways
  under it (read top to bottom, `sol_canvas_draw_label_turned`), the lines added and removed. It's click only, as
  on the Mac (pointing at it opens nothing): clicking the dots or the bar opens the agents' list or the files-changed panel just left
  of it. News comes as a line of its own at the top right of the focused terminal, sliding in from the strip. The
  shared `WindowLayout` has its width (`edgeWidth`).
- **Diagnostics:** off unless turned on from the palette for a day (`diagnostics-until`), or with SOLANUM_DIAGNOSTICS=1.
  The log goes to `%LOCALAPPDATA%\Solanum\Logs`: slow ssh, big files' windows, freezes over 2 s, and crashes as
  module+offset, plus at the next launch what Windows Error Reporting kept. `--diagnostics-probe` checks it.

## Setting up the laptop (from milestone 3)

```powershell
winget install --id Microsoft.VisualStudio.2022.Community --exact --force --custom "--add Microsoft.VisualStudio.Component.Windows11SDK.22621 --add Microsoft.VisualStudio.Component.VC.Tools.x86.x64 --add Microsoft.VisualStudio.Component.VC.Tools.ARM64"
winget install --id Swift.Toolchain --exact
winget install --id Git.Git --exact
```

Then, in a new terminal:

```powershell
git clone -b windows-compat https://github.com/sacaarjain/Solanum.git
cd Solanum
.\build.ps1
.\build\windows\Solanum-test.exe --selftest
```
