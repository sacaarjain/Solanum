# Git views audit: worktrees, repositories in a folder, sidebar badges

How I checked it: a build of commit c6920e3 (`./build.sh --no-install`) in headless snapshot runs with a scratch session file
and a copy of the config dir (`SOLANUM_CONFIG_DIR`). Themes: New York City (the user's own, dark) and Light Modern.
Scratch data is under `/tmp/solanum-audit-git/Projects`:
- `Solanum`, with 6 worktrees: one with changes (fix-login), one whose folder was deleted (old-spike), one stale
  (experiment/metal, 12 days old, ↑5 ↓32), and one under `.claude/worktrees/audit` as Projects makes them.
- 7 more repos at depths 1–3, with and without upstreams, ahead, behind, detached, a long branch name, one too deep to
  find and one inside `node_modules`.

Comparison images are in `audit/git/`. Each one is the mockup on top and the app below.

Ranked by how much each would bother a user.

## 1. The sidebar's repo badges are cut off at the right edge
- **What's wrong:** on every folder, the badge runs past the sidebar's right edge. You see `1 repo` cut mid-word,
  `main ●` with its count clipped, `develop ↑2` cut, `2 repos` cut, and `feature/…uncation`. This happens in both themes.
- **Mockup:** a badge pill sits inside the row with a margin: `main ●3`, `develop ↑2`, `1 repo inside`, `2 worktrees`.
- **Image:** `audit/git/sidebar-badges.png`
- **Fix:** in `Sources/FileSidebar.swift`, `SidebarRowView.drawBackground`, the badge is placed from `pill.maxX - 7`,
  which ignores the outline's trailing inset or scroller. Measure from the visible row width instead (the row's
  `visibleRect`, or the clip view's width). Also make sure the name column's trailing reserve (around line 1088) uses the
  same width.

## 2. Worktrees are listed as separate repositories
- **What's wrong:** the folder page says "10 repositories". `Solanum-metal`, `Solanum.worktrees/bump-deps` and
  `Solanum.worktrees/fix-login` each get a row of their own with "no upstream". The sidebar labels `Solanum.worktrees` as
  "2 repos".
- **Mockup:** "5 repositories". Solanum's card says "3 changed · 2 worktrees", and the sidebar labels
  `Solanum.worktrees` as "2 worktrees".
- **Image:** `audit/git/parent-dark.png`
- **Fix:** `GitRepoScan` already flags these (`linked`, because `.git` is a file). Two changes:
  - In `Sources/GitRepos.swift`, fold linked checkouts into their main repository and show "N worktrees" on that row.
    To find the main repository, read `.git` → `gitdir:` → `commondir`, which takes one more field in the script.
  - In `FileSidebar.repoBadge`, say "N worktrees" when everything inside the folder is linked.

## 3. The worktree table is pushed below the fold, and the changes with it
- **What's wrong:** the commit box and buttons (about 200 pt) come before the branch line and the worktrees. With 6
  worktrees, the 6th row (the `.claude/worktrees/audit` one) and every changed file sit below the panel's bottom edge.
  At the default split, the page as first opened shows no files at all.
- **Mockup:** branch line, then the worktree table, then "CHANGES IN MAIN · 3", all visible. There's no commit box.
- **Images:** `audit/git/worktrees-dark.png`, `audit/git/worktrees-light.png`
- **Fix:** in `Sources/GitStatusView.swift`, move the commit box below the changes or collapse it to one line until it's
  focused. Also consider collapsing the worktree section past about 4 rows ("+2 more").

## 4. Worktrees are free-form rows, not a table, and the columns don't line up
- **What's wrong:** each row right-aligns its own pieces ("vs main ↑5 ↓32 clean 12 days ago"), so "vs main", the
  pills and "clean" start at a different x on every row. There are no column headings, and there's no Folder column:
  where a worktree lives (`../Solanum.worktrees/…`, `.claude/worktrees/…`, `../Solanum-metal`) is never shown.
- **Mockup:** a bordered table headed Name | Branch | Folder | vs main | Changes | Who | (buttons), in fixed columns.
  The HTML also has buttons on each row: Graph, Open, Compare, Merge, Remove. The 1600 px PNG crops them off.
- **Image:** `audit/git/worktrees-dark.png`
- **Fix:** in `GitStatusRowsView.drawWorktree`, lay out fixed column x positions computed once per rebuild (the widest
  name and branch), add a heading row and a dimmed folder column, and put a light rounded container behind the section.

## 5. A worktree's "Changes" is a file count, not lines, and its work isn't shown
- **What's wrong:** fix-login shows "2 changed". The mockup shows "+42 −7". The main row's "3 changed" matches the
  mockup, but a worker's line counts are what tell you how big its work is.
- **Mockup:** "+42 −7" and "+12 −12" for worker worktrees, and "3 changed" for the main one.
- **Fix:** in `Sources/Core/GitWorktrees.swift` (`script`), add `git diff --shortstat` against the main worktree's
  commit, or `HEAD` plus the working tree, for each worktree. Draw it in `drawWorktree`.

## 6. Who is in each worktree: everything says "no tab", workers aren't named, and there's no "this tab"
- **What's wrong:**
  - The Who text says "no tab" for every worktree, including ones a Projects worker owns. The `.claude/worktrees/audit`
    row is named just "audit", with nothing marking it as a worker's.
  - The main checkout says "showing" in accent, not "this tab".
- **Mockup:** "this tab" badge, "worker fix-login · ready", "worker bump-deps · working" with the agent dot, and
  "no tab · 12 days" faded.
- **Fix:** in `GitStatusView.tabNames(for:)` and `drawWorktree`, look up project workers (`Projects.swift`,
  `ProjectTools.Worktree`) by path and show "worker <name> · <state>". Mark `.claude/worktrees/*` worktrees as Solanum's.

## 7. Missing UI: the Git sidebar tab, the repo picker, "Showing:" and the Git Graph sub-tab
None of these exist in code.
- **Git sidebar tab:** `FileSidebarView.Mode` is only `files | agents`. ChatPropose.png, GitWorktrees.png and others show
  Files | Agents | Git, with a WORKTREES list (branch, ↑n, "worker fix-login · ready") and BRANCHES.
- **Repo picker:** the mockup's header button `Solanum ▾` switches between the repos found in the parent folder. GitParent's
  hint promises "its name in the header becomes a switcher", but the app shows only the path and a "‹ All repositories in
  …" row.
- **"Showing:" segmented control:** the mockup's main | fix-login | bump-deps | experiment. In the app you click a
  worktree row instead, which works but is less discoverable.
- **Git Graph sub-tab:** the mockup has it beside Git Changes.

Images: `audit/git/worktrees-dark.png`, `audit/git/repo-shown-back.png`.

**Fix:**
- Add `case git` to `FileSidebarView.Mode` (`Sources/FileSidebar.swift`) and the segmented control
  (`SidebarModeSwitch`, around line 2067), with a list view that reuses `GitWorktree` and the branch list.
- For the picker: when `FileEditor.reposParent` is set, make the header subtitle a `ThemedDropdown` of the repos from
  the last scan.

## 8. The folder page is a dense list, not cards, and leaves out the last commit's subject
- **What's wrong:**
  - Each repo is one 34 pt row: icon, `Archive/legacy-api`, branch in dim mono, then "no upstream · clean · 2 years,
    7 months ago" on the right. The last commit's subject is never shown.
  - "no upstream" repeats on most rows as noise.
  - The title is the absolute path with a folder icon. Its subtitle reads "Not a repository · 10 repositories inside, up
    to 3 folders down".
  - The 10th repo (`work/team/app`, ↓3) is below the fold.
- **Mockup:**
  - A 2-column grid of cards: bold name with the branch top-right in gold, the path in mono, "3 changed · 2 worktrees" or
    "↑2 to push · clean", then "Last commit 2h ago · <subject>".
  - The title is "~/Projects isn't a repository", followed by "5 repositories inside it · looked 3 levels down,
    skipping node_modules and build folders".
  - A hint line explains clicking.
- **Image:** `audit/git/parent-dark.png`
- **Fix:** in `Sources/GitRepos.swift`, `GitReposListView`:
  - Lay out cards in 2 columns when the page is wider than about 700 pt.
  - Add `%s` to the scan's `git log` format in `Sources/Core/GitRepoScan.swift`.
  - Say "↑2 to push" and "↓3 to pull" in words.
  - Drop "no upstream", or show it only on hover.
  - Word the title as in the mockup.

## 9. Colors: ahead and behind look alike, and orange on light is faint
- **What's wrong:**
  - In New York City, the ↑ pill uses the theme accent (orange), and ↓ and "N changed" use the M badge color (orange as
    well). So ↑5 and ↓32 read as the same thing.
  - In Light Modern, "3 changed" and the ↓32 pill are pale orange on light grey, close to illegible.
  - The branch name isn't gold-mono as in the mockup. It's bold system text, with a large accent icon.
- **Mockup:** ↑ is green (`#8ee08e`), ↓ is red (`#ff8a8a`), and changed counts and branches are gold (`#f2d98a`).
- **Images:** `audit/git/worktrees-dark.png`, `audit/git/worktrees-light.png`
- **Fix:** in `drawWorktree`, `drawTop` (`GitStatusView.swift`) and `GitReposListView.drawRow`, use the A badge color
  (green) for ahead and the D badge color (red) for behind. On light themes, darken the M color (or apply the
  minimum-contrast helper the terminal uses).

## 10. Smaller functional notes (all buttons worked)
- **What worked:**
  - Prune removed `old-spike`.
  - Remove on fix-login, which had changes, removed it with `--force`. Its confirm says how many changes will be lost.
    The headless run skips the dialog, so I didn't see the dialog itself.
  - New Worktree made `Solanum.worktrees/feature-new-thing` on `feature/new-thing`.
  - Open in a New Tab opened a second tab.
  - Picking a repo row showed "Git Changes · dotfiles", and the back row returned to the list.
  - The eziopath badge opened its Git Changes.
- **Rough edges:**
  - **Slow updates:** after a worktree is removed or added, the sidebar's badges keep the old set for up to 20 s
    (`FileSidebarView.refreshRepos` throttle). The worktree action doesn't post anything that resets
    `lastRepoScan`. Fix: have `.solanumGitStatusChanged` reset `lastRepoScan`.
  - **Sheet input:** New Worktree is a bare `NSAlert` with a text field. The mockup style (`.sheet`, `.inp`) suggests a
    themed sheet. `ThemedAlert.swift` exists and could host it.
  - **Missing row label:** the `old-spike` (prunable) row shows no branch, only "folder gone". It should still say what
    branch it was on, because Prune doesn't delete the branch.
  - **Unclear action:** the main worktree's hover action is only "Open in a New Tab". The mockup's Graph, Compare and
    Merge buttons don't exist. Merge for a worker exists only in the chat cards.
