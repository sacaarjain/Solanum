#!/bin/bash
# The Mac and Windows apps side by side, scene by scene: the Mac's headless snapshot of each scene (on the left) beside
# Windows CI's of the same scene (ParityWindowTest.swift takes them, as parity-<scene>.png), in a folder of PNGs.
#
#   scripts/parity/run.sh [<Windows CI run id | folder of its snapshots>] [<out folder>]
#
# Build the Mac app first (./build.sh --no-install); SOLANUM_APP names another binary. Without a run id or folder, the
# Windows side of each picture is left blank. SCENES="chat review" takes only those. Nothing here shows a window: the
# snapshots are headless (CLAUDE.md), with their own session, settings and scratch repository.
#
# Each scene below is set up as ParityWindowTest.swift sets up its own: the same tabs, project, worker states, screen
# rows and pictures. Change one, change the other.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
app="${SOLANUM_APP:-$root/build/Solanum.app/Contents/MacOS/Solanum}"
work="${PARITY_WORK:-${TMPDIR:-/tmp}/solanum-parity}"
windows="${1:-}"
out="${2:-$work/side-by-side}"
all="agents-empty agents-project agents-rows pill-folded pill-open edge-folded edge-open review chat chat-question chat-picture chat-workers chat-workers-top chat-needs chat-reply chat-filter chat-filter-one chat-filter-many chat-filter-narrow chat-filter-needs files-tabs files-picked palette web web-add web-agent new-project new-worker clean-up split webpages-tab webpages-menu webpages-many webpages-empty webpages-popover webpages-tile-menu webpages-strip-150 webpages-statusbar"

# Puts each scene's Mac snapshot (from this run, or the last one) beside Windows'.
compose() {
  win=""
  if [[ "$windows" =~ ^[0-9]+$ ]]; then
    win="$work/windows-$windows"
    [ -d "$win" ] || gh run download "$windows" -n snapshots -D "$win" -R "$(cd "$root" && gh repo view --json nameWithOwner -q .nameWithOwner)"
  elif [ -n "$windows" ]; then
    win="$windows"
  fi

  args=()
  for name in ${SCENES:-$all}; do args+=("$name" "$work/mac/$name.png" "${win:-/nonexistent}/parity-$name.png"); done
  swift "$here/sidebyside.swift" "$out" "${args[@]}" > /dev/null
  echo "Side by side: $out"
}
# COMPOSE_ONLY=1: the last run's Mac snapshots beside another Windows run's, without taking them again.
if [ -n "${COMPOSE_ONLY:-}" ]; then compose; exit 0; fi

[ -x "$app" ] || { echo "No app at $app: run ./build.sh --no-install first." >&2; exit 1; }

rm -rf "$work/scratch"
mkdir -p "$work/mac" "$work/scratch/home" "$out"
scratch="$(cd "$work/scratch" && pwd -P)"
home="$scratch/home" repo="$scratch/Solanum"

# The repository the project is in: main, an old worktree no one's in, and w1's worktree with a commit of its own.
mkdir -p "$repo"
(
  cd "$repo"
  git init -q -b main && git config user.email parity@example.com && git config user.name Parity
  printf 'one\ntwo\nthree\nfour\n' > notes.txt && git add . && git commit -qm base
  git worktree add -q -b old-one ../Solanum-old
  git worktree add -q -b solanum/w1 ../Solanum-w1
  cd ../Solanum-w1 && printf 'one\n2\nthree\nfour\nfive\n' > notes.txt && printf 'func login() {}\n' > Login.swift && git add . && git commit -qm work
)
base="$(git -C "$repo" rev-parse HEAD)"

# The chat's transcript: Core's ChatSample, as Windows shows it.
python3 - "$root/Sources/Core/ChatSample.swift" "$scratch/chat.jsonl" <<'EOF'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
lines = re.findall(r'###"(.*?)"###,', src)
open(sys.argv[2], "w", encoding="utf-8").write("\n".join(lines) + "\n")
EOF

# Claude Code's screens, as the Windows test feeds them (pane-feed: \e escape, \c a comma).
rule30="$(printf '─%.0s' $(seq 30))" rule40="$(printf '─%.0s' $(seq 40))"
context_screen="\\e[2J\\e[H> \\r\\n$rule30\\r\\n  Opus | ctx 72% | \$1.20\\e[1;3H"
ask_screen="\\e[2J\\e[H● A question before I start.\\r\\n\\r\\n$rule40\\r\\n ☐ Sign-in\\r\\n\\r\\n Which sign-in should the app use?\\r\\n\\r\\n ❯ 1. OAuth\\r\\n      Sign in through the provider's page\\r\\n   2. API key\\r\\n      A key kept in the settings file\\r\\n   3. Magic link\\r\\n      A one-time link sent by email\\r\\n   4. Type something.\\r\\n\\r\\n Enter to select · ↑/↓ to navigate · Esc to cancel"
status_screen="\\e[2J\\e[H● The dev server's running.\\r\\n\\r\\n$rule40\\r\\n❯ \\r\\n$rule40\\r\\n  ✓ │ Solanum │ ███░░░░ 34% │ \$1.20 │ 5h █████████░ 76% (2h 10m) │ wk ████░░░ 93%\\r\\n  ⏵⏵ accept edits on · 2 shells · ↓ to manage\\e[4;3H"
picture="$root/Support/QuantumMoon.png"

# MARK: Sessions

# Each tab shows the sidebar's Files or Agents ($side), as the Windows test sets it for the scene.
tab() { # <title> <cwd> [<extra json>]
  printf '{"title":"%s","sidebar":"%s","focused":0,"layout":{"pane":{"_0":{"cwd":"%s"}}}%s}' "$1" "${side:-files}" "$2" "${3:-}"
}
session() { # <active tab> <groups json> <tabs json>
  printf '{"version":1,"windows":[{"active":%s,"groups":[%s],"tabs":[%s]}]}' "$1" "$2" "$3"
}
# The window test's own tabs come first there: "alpha" (its sidebar steps' folder) and "shell" (its main tab).
first_tabs() { printf '%s,%s' "$(tab alpha "$home")" "$(tab shell "$home")"; }
project_session() {
  local group='{"name":"Solanum","color":"blue","collapsed":false,"project":{"name":"Solanum","folder":"'"$repo"'","ownsGroup":true,"leadTab":2,"leadPane":0}}'
  session 2 "$group" "$(first_tabs),$(tab Lead "$repo" ',"group":0'),$(tab w1 "$scratch/Solanum-w1" ',"group":0,"worker":{"name":"w1","task":"Fix the login page","index":1,"branch":"solanum/w1","folder":"'"$scratch/Solanum-w1"'","base":"'"$base"'"}'),$(tab w2 "$repo" ',"group":0,"worker":{"name":"w2","task":"Add the CSV export","index":2}'),$(tab w3 "$repo" ',"group":0,"worker":{"name":"w3","task":"Write the docs","index":3}'),$(tab notes "$repo" ',"group":0')"
}
# A Lead with the first <n> of these workers, all in its folder: those chat-workers.jsonl is about, then others.
filter_session() { # <n>
  local tabs i=0 group='{"name":"Solanum","color":"blue","collapsed":false,"project":{"name":"Solanum","folder":"'"$repo"'","ownsGroup":true,"leadTab":2,"leadPane":0}}'
  tabs="$(first_tabs),$(tab Lead "$repo" ',"group":0')"
  for w in fix-login csv-export bump-deps emails receipts stock-sync docs fast-search; do
    [ $i -lt "$1" ] || break
    i=$((i + 1))
    tabs="$tabs,$(tab $w "$repo" ',"group":0,"worker":{"name":"'$w'","task":"Work on it","index":'$i'}')"
  done
  session 2 "$group" "$tabs"
}
plain_session() { session 2 "" "$(first_tabs),$(tab Solanum "$repo")"; }
# The project's agents: the Lead done, w1 working, w2 ready to review, w3 asking.
project_states="pretend-claude:done,worker-pretend:w1:working:120:14:0:Edit Sources/Login.swift,worker-pretend:w2:done:48:6:2,worker-pretend:w3:waiting:5:1:0"

# Web Pages' sites: Docs, pinned, at an address nothing answers; for "webpages-many", seven more on the local network.
# (The "webpages-" scenes' Docs is at a port nothing listens on that browsers don't refuse outright, as 9 is.)
docs_site='{"id":"parity-docs","name":"Docs","pinned":true,"pins":{},"url":"http://127.0.0.1:9/"}'
docs_closed='{"id":"parity-docs","name":"Docs","pinned":true,"pins":{},"url":"http://127.0.0.1:41029/"}'
many_sites="$(python3 -c '
import json
names = ["Router", "Home file drop", "Grafana dashboard", "Printer", "Pi-hole", "Synology NAS", "Home Assistant"]
print(",".join(json.dumps({"id": "parity-%d" % i, "name": n, "pinned": False, "pins": {}, "url": "https://192.168.1.%d/" % (i + 10)}) for i, n in enumerate(names)))')"

# MARK: Scenes
# Each sets: session, placement (edge | over), actions, and optionally theme and delay.

scene() {
  side=files project=0 placement=edge actions="" theme="" delay=7 chat=false sites="$docs_site" workers=0
  case "$1" in
    agents-empty) side=agents ;;
    agents-project) side=agents project=1; actions="$project_states" ;;
    agents-rows)
      side=agents project=1
      actions="$project_states,select-tab:3,pane-feed:$context_screen,select-tab:2"
      actions="$actions,tool:open_tab:{\"title\":\"previews\"},tool:highlight_tab:{\"tab\":\"previews\"|\"note\":\"3 design previews to pick from\"}"
      actions="$actions,tool:open_page:{\"url\":\"http://127.0.0.1:9/\"|\"wait\":false}"
      ;;
    pill-folded) project=1 placement=over; actions="$project_states" ;;
    pill-open) project=1 placement=over; actions="$project_states,pill-fold" ;;
    edge-folded) project=1; actions="$project_states" ;;
    edge-open) project=1; actions="$project_states,pill-fold" ;;
    review) project=1 placement=over; actions="$project_states,review-open" ;;
    chat) chat=true; actions="chat-transcript:$scratch/chat.jsonl,pane-feed:$status_screen,chat-read-mode,chat-attach:$picture,chat-type:[Image #1] see this" ;;
    # (The shell's prompt is in first: drawn after the question, it would be what the screen ends with.)
    chat-question) chat=true delay=10; actions="sleep:2,chat-transcript:$scratch/chat.jsonl,chat-question,sleep:1,pane-feed:$ask_screen,chat-question" ;;
    chat-picture) chat=true theme="Parity Picture"; actions="chat-transcript:$scratch/chat.jsonl,pane-feed:$status_screen,chat-read-mode" ;;
    # A Lead's chat with its workers in their colors (chat-workers.jsonl): its end, its top, "Needs you" open with the pointer
    # on a row, and two quotes in the box.
    chat-workers) chat=true delay=9; actions="chat-transcript:$here/chat-workers.jsonl" ;;
    chat-workers-top) chat=true delay=9; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-scroll:top" ;;
    chat-needs) chat=true delay=9; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-press:need.toggle,sleep:0.5,chat-needs-hover:need.1" ;;
    chat-reply) chat=true delay=9; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-type:> fix-login: OK to delete it?\nyes delete it\n\n> csv-export: Do you want a setting for the user's own format?\nno" ;;
    # The filter in a Lead's chat header: everyone, one worker (by a click on its name in the chat) with what's being written
    # to it, eight of them scrolled to the middle, a narrow window, and "Needs you" open on one.
    chat-filter) chat=true delay=9 workers=3; actions="chat-transcript:$here/chat-workers.jsonl" ;;
    chat-filter-one) chat=true delay=9 workers=3; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-focus:fix-login,chat-type:yes show one" ;;
    chat-filter-many) chat=true delay=9 workers=8; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-filter-scroll:middle" ;;
    chat-filter-narrow) chat=true delay=9 workers=8; actions="window-size:640:631,chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-focus:csv-export" ;;
    chat-filter-needs) chat=true delay=9 workers=3; actions="chat-transcript:$here/chat-workers.jsonl,sleep:1.5,chat-focus:fix-login,chat-press:need.toggle" ;;
    # Whose files the Files side shows: the Lead's (w1 in a worktree, w2 and w3 in the Lead's folder), and w1's picked.
    files-tabs) project=1; actions="$project_states" ;;
    files-picked) project=1 delay=9; actions="$project_states,sleep:2,files-of:w1" ;;
    palette) side=agents; actions="palette" ;;
    web) actions="ext-page:web-pages,web-open:Docs" ;;
    # A page an agent opened, the first of its three.
    web-agent)
      delay=10; sites="$docs_closed"
      for page in orders login reports; do actions="$actions,tool:open_page:{\"url\":\"http://127.0.0.1:41029/$page\"|\"wait\":false}"; done
      actions="${actions#,},sleep:2,select-tab:3"
      ;;
    web-add) actions="ext-page:web-pages,web-sheet" ;;
    new-project) side=agents; actions="new-project-sheet" ;;
    new-worker) side=agents project=1; actions="$project_states,add-worker-sheet" ;;
    clean-up) side=agents; actions="sleep:2,clean-up-worktrees" ;;
    split) project=1; actions="$project_states,split-columns" ;;
    # Web Pages (WebPagesParityWindowTest.swift): opened from its icon on the edge strip, in a tab of its own.
    webpages-tab) delay=9; sites="$docs_closed"; actions="edge-press:ext.web-pages" ;;
    webpages-menu) delay=9; sites="$docs_closed"; actions="edge-press:ext.web-pages,sleep:2,web-menu:Docs" ;;
    webpages-many) delay=9; sites="$docs_closed,$many_sites"; actions="edge-press:ext.web-pages" ;;
    webpages-empty) sites=""; actions="edge-press:ext.web-pages" ;;
    webpages-popover) actions="edge-press:extensions" ;;
    webpages-tile-menu) actions="edge-menu:ext.web-pages" ;;
    # (Windows' is at 150%; the Mac's, at 2x, is scaled to 1.5x to compare.)
    webpages-strip-150) ;;
    webpages-statusbar) placement=over; actions="extensions-menu" ;;
    *) echo "No scene $1" >&2; return 1 ;;
  esac
  if [ "$workers" -gt 0 ]; then session="$(filter_session "$workers")"; elif [ "$project" = 1 ]; then session="$(project_session)"; else session="$(plain_session)"; fi
}

for name in ${SCENES:-$all}; do
  scene "$name"
  cfg="$work/mac/$name.config"
  rm -rf "$cfg" && mkdir -p "$cfg/extensions/web-pages" "$cfg/themes"
  # Claude Code shows as its chat only in the chat scenes (the project's Lead shows its terminal, under its header).
  printf 'pill-placement = %s\nclaude-chat = %s\n' "$placement" "$chat" > "$cfg/config"
  [ -n "$theme" ] && printf 'theme = %s\n' "$theme" >> "$cfg/config"
  echo '{"installed":["web-pages"]}' > "$cfg/extensions.json"
  printf '{"sites":[%s]}' "$sites" > "$cfg/extensions/web-pages/sites.json"
  cp "$here/theme.json" "$here/background.jpg" "$cfg/themes/"
  printf '%s' "$session" > "$work/mac/$name.session.json"
  # Sleeps need the actions early and time after them.
  at=$((delay - 4))
  SOLANUM_CONFIG_DIR="$cfg" SOLANUM_SESSION_FILE="$work/mac/$name.session.json" SOLANUM_SNAPSHOT="$work/mac/$name.png" \
    SOLANUM_SNAPSHOT_DELAY="$delay" SOLANUM_SNAPSHOT_ACTIONS_AT="$at" SOLANUM_SNAPSHOT_ACTIONS="window-size:935:631,$actions" \
    "$app" > "$work/mac/$name.log" 2>&1 || echo "$name: the app said $(tail -1 "$work/mac/$name.log")" >&2
  [ -f "$work/mac/$name.png" ] && echo "mac: $name" || echo "mac: $name has no snapshot (see $work/mac/$name.log)" >&2
done

compose
