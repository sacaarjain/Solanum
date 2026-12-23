#!/bin/bash
# Builds Solanum.app from source and installs it to ~/Applications.
#   ./build.sh            release build + install
#   ./build.sh --debug    debug build + install
#   ./build.sh --no-install   (or SOLANUM_NO_INSTALL=1) builds build/Solanum.app only, leaving the installed app
#                         alone: for a worktree (a Projects worker's), whose build is run as ./build/Solanum.app/…
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Solanum"
BUNDLE_ID="local.solanum.terminal"
# 0.1.<commits on this branch>: every commit pushed to main moves the version up, with nothing to bump by hand.
VERSION="0.1.$(git rev-list --count HEAD 2>/dev/null || echo 0)"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"
INSTALL_DIR="$HOME/Applications"

# Release skips Swift's runtime exclusivity checks: in the emulator's per-byte loops they took more time than the
# parsing itself (a 20 MB cat ran 39% faster without them). Debug builds keep them, to catch a violation.
#
# Optimizing is most of the compile time (all of Core: 270s of CPU optimized, 35s not), and only some code needs it. So
# everything is built unoptimized, and a release build then compiles these files again, optimized:
#   - CORE_HOT: the files of Sources/Core (its own module, SolanumCore) that go through a lot of bytes, cells, pixels or
#     lines: the emulator, parsers, syntax, screen readers. Unoptimized, a 20 MB cat takes over 20s instead of 1s.
#     A new file like that belongs in this list; one that isn't listed works the same, only slower.
#   - HOT: the app files on the path from the pty to the screen. With them unoptimized, the same cat takes 2.5-7s.
# The rest (windows, settings, sidebars, editors, git, projects, self-tests) runs just as well unoptimized.
# The app imports SolanumCore @testable, so its internal names stay visible and no source file needs an import (the
# Windows build still compiles Core into one module with the rest).
CORE_HOT="Terminal Cell TerminalSearch TerminalRestore TextLinks InputCursor PromptBands CodeBoxFinder ImageTokens
  AgentState AgyScreen CodexScreen TabAttention CodeSyntax Syntax LogFormat LogFormatStore MarkdownDoc Prettifier
  EditorFind SearchModel ChatLog ClaudeTranscript CodexLog GitModel GitGraphFilter Deflate ZipArchive NumpyFile NumpyView
  Spreadsheet PlanetArt ThemeBackdrop"
HOT="TerminalView PTY Redraw"
HOT_OPT="-O -enforce-exclusivity=unchecked"; OPT="-Onone -enforce-exclusivity=unchecked"; MODE="release"
NO_INSTALL="${SOLANUM_NO_INSTALL:-}"
for arg in "$@"; do
  case "$arg" in
    --debug) OPT="-Onone -g"; CORE_HOT=""; HOT=""; MODE="debug" ;;
    --no-install) NO_INSTALL=1 ;;
    *) echo "✗ Unknown option $arg (--debug, --no-install)" >&2; exit 1 ;;
  esac
done

fail() { echo "✗ $*" >&2; exit 1; }

# Checked up front, so a Mac that can't build Solanum says why and what to do, not a compiler or linker error.
MACOS="$(sw_vers -productVersion)"
(( ${MACOS%%.*} >= 14 )) || fail "Solanum needs macOS 14 (Sonoma) or later; this Mac has $MACOS."
if ! SWIFT="$(swiftc -version 2>&1)"; then
  echo "$SWIFT" >&2
  case "$SWIFT" in
    *license*) fail "Accept the Xcode license first: sudo xcodebuild -license accept" ;;
    *"developer path"*) fail "The selected developer tools are missing. Run xcode-select --install (or sudo xcode-select --reset if Xcode is installed)." ;;
    *) fail "No working Swift compiler. Install the Command Line Tools with xcode-select --install, or Xcode." ;;
  esac
fi
SDK="$(xcrun --show-sdk-version 2>/dev/null || echo 0)"
(( ${SDK%%.*} >= 14 )) || fail "The macOS SDK ($SDK) is older than 14. Update the Command Line Tools (System Settings › Software Update) or Xcode."
# This Mac's own architecture, also from a Rosetta shell (where uname -m says x86_64 on Apple silicon).
if [[ -n "${SOLANUM_ARCH:-}" ]]; then ARCH="$SOLANUM_ARCH"
elif [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]]; then ARCH="arm64"
else ARCH="x86_64"; fi
echo "› $(grep -m1 -o 'Swift version [^ ]*' <<<"$SWIFT" || echo Swift), macOS $SDK SDK, $ARCH"

mkdir -p "$BUILD_DIR"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Incremental and parallel: objects are kept per mode and architecture in build/obj-<mode>-<arch>/{core,core-hot,app,hot}, so
# a rebuild only recompiles the files that changed (and those depending on what changed). Not
# whole-module: that's one job on one core.
OBJ="$BUILD_DIR/obj-$MODE-$ARCH"
# (Builds before the split kept their objects at the top of this folder.)
[[ -d "$OBJ" ]] && find "$OBJ" -maxdepth 1 -type f -delete
mkdir -p "$OBJ/core" "$OBJ/core-hot" "$OBJ/app" "$OBJ/hot"
filemap() {  # filemap <dir> <sources…>: where swiftc puts each file's object and dependencies
  local dir="$1"; shift
  {
    printf '{"": {"swift-dependencies": "%s/master.swiftdeps"}' "$dir"
    for f in "$@"; do
      b="$(basename "$f" .swift)"
      printf ',\n"%s": {"object": "%s/%s.o", "swift-dependencies": "%s/%s.swiftdeps"}' "$f" "$dir" "$b" "$dir" "$b"
    done
    echo '}'
  } > "$dir/output-file-map.json"
}
filemap "$OBJ/core" Sources/Core/*.swift
filemap "$OBJ/app" Sources/*.swift
TARGET="$ARCH-apple-macosx14.0"
# Half the cores, at a low priority, so the Mac stays usable while it builds (SOLANUM_JOBS=10 uses more).
JOBS="${SOLANUM_JOBS:-$(( ($(sysctl -n hw.ncpu) + 1) / 2 ))}"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || fail "SOLANUM_JOBS must be a number above 0, not \"$JOBS\"."
renice -n 10 -p $$ >/dev/null 2>&1 || true
quiet() { grep -v -E "^(.*warning:|\s*[0-9]*\s*\||\s*$|.*note:)" || true; }
SDK_PATH="$(xcrun --show-sdk-path)"

# compile_hot <names> <objects> <hot objects> <flags…> -- <the module's sources…>: compiles the named files again,
# optimized, when swiftc just recompiled them (it knows when a change elsewhere affects them). They're shared out among
# up to JOBS compilers, each reading the rest of the module as context.
compile_hot() {
  local names=" $(echo $1) " from="$2" to="$3" f b g i n pids=() failed="" flags=() stale=()
  shift 3
  while [[ "$1" != -- ]]; do flags+=("$1"); shift; done; shift
  for f in "$@"; do
    b="$(basename "$f" .swift)"
    [[ "$names" == *" $b "* ]] || continue
    [[ -f "$to/$b.o" && ! "$from/$b.o" -nt "$to/$b.o" ]] || stale+=("$f")
  done
  n=${#stale[@]}
  (( n )) || return 0
  # Biggest first, dealt out in turn, so no compiler gets all the long files.
  stale=($(wc -c "${stale[@]}" | grep -v ' total$' | sort -rn | awk '{print $2}'))
  for (( g = 0; g < JOBS && g < n; g++ )); do
    local mine=" " args=() outs=()
    for (( i = g; i < n; i += JOBS )); do
      mine+="${stale[i]} "
    done
    for f in "$@"; do
      # (The compiler pairs the outputs with the primary files by their order.)
      if [[ "$mine" == *" $f "* ]]; then args+=(-primary-file "$f"); outs+=(-o "$to/$(basename "$f" .swift).o")
      else args+=("$f"); fi
    done
    ( swiftc -frontend -c "${args[@]}" $HOT_OPT -target "$TARGET" "${flags[@]}" -sdk "$SDK_PATH" \
        -target-sdk-version "$SDK" -enable-objc-interop "${outs[@]}" 2>&1 | quiet ||
        { for f in $mine; do rm -f "$to/$(basename "$f" .swift).o"; done; exit 1; } ) &
    pids+=($!)
  done
  for i in "${pids[@]}"; do wait "$i" || failed=1; done
  [[ -z "$failed" ]]
}
# The object to link for each source: the optimized one if it has one.
OBJECTS=()
objects() {  # objects <names> <objects> <hot objects> <sources…>
  local names=" $(echo $1) " from="$2" to="$3" f b; shift 3
  for f in "$@"; do
    b="$(basename "$f" .swift)"
    if [[ "$names" == *" $b "* ]]; then OBJECTS+=("$to/$b.o"); else OBJECTS+=("$from/$b.o"); fi
  done
}

echo "› Compiling…"
CORE_FLAGS=(-swift-version 5 -module-name SolanumCore -parse-as-library -enable-testing)
if ! swiftc $OPT -target "$TARGET" "${CORE_FLAGS[@]}" -c \
  -incremental -enable-batch-mode -j"$JOBS" -output-file-map "$OBJ/core/output-file-map.json" \
  -emit-module -emit-module-path "$OBJ/core/SolanumCore.swiftmodule" \
  Sources/Core/*.swift 2>&1 | quiet; then fail "Build failed (the compiler's errors are above)."; fi

APP_FLAGS=(-swift-version 5 -module-name "$APP_NAME" -I "$OBJ/core" -import-objc-header Support/Bridging.h)
if ! swiftc $OPT -target "$TARGET" "${APP_FLAGS[@]}" -Xfrontend -testable-import-module -Xfrontend SolanumCore -c \
  -incremental -enable-batch-mode -j"$JOBS" -output-file-map "$OBJ/app/output-file-map.json" \
  Sources/*.swift 2>&1 | quiet; then fail "Build failed (the compiler's errors are above)."; fi

compile_hot "$CORE_HOT" "$OBJ/core" "$OBJ/core-hot" "${CORE_FLAGS[@]}" -- Sources/Core/*.swift &&
  compile_hot "$HOT" "$OBJ/app" "$OBJ/hot" "${APP_FLAGS[@]}" -testable-import-module SolanumCore -- Sources/*.swift ||
  fail "Build failed (the compiler's errors are above)."
objects "$CORE_HOT" "$OBJ/core" "$OBJ/core-hot" Sources/Core/*.swift
objects "$HOT" "$OBJ/app" "$OBJ/hot" Sources/*.swift

swiftc -target "$TARGET" "${OBJECTS[@]}" \
  -framework AppKit -framework Carbon -framework UserNotifications -framework AVKit -framework PDFKit -framework WebKit \
  -o "$APP/Contents/MacOS/$APP_NAME" 2>&1 | quiet
[[ -x "$APP/Contents/MacOS/$APP_NAME" ]] || fail "Build failed (the compiler's errors are above)."

# The icon is drawn by a small tool. Without it Solanum still works, with the generic app icon, so a problem here
# doesn't stop the install.
echo "› Generating icon…"
if [[ ! -f "$BUILD_DIR/AppIcon.icns" || Tools/MakeIcon.swift -nt "$BUILD_DIR/AppIcon.icns" || Sources/SolanumArt.swift -nt "$BUILD_DIR/AppIcon.icns" ]]; then
  rm -rf "$BUILD_DIR/AppIcon.iconset" "$BUILD_DIR/AppIcon.icns"
  if ! { swiftc -O -target "$ARCH-apple-macosx14.0" -parse-as-library Tools/MakeIcon.swift Sources/SolanumArt.swift \
           -o "$BUILD_DIR/makeicon" >"$BUILD_DIR/makeicon.log" 2>&1 &&
         "$BUILD_DIR/makeicon" "$BUILD_DIR/AppIcon.iconset" >>"$BUILD_DIR/makeicon.log" 2>&1 &&
         iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$BUILD_DIR/AppIcon.icns" >>"$BUILD_DIR/makeicon.log" 2>&1; }; then
    rm -f "$BUILD_DIR/AppIcon.icns"
    echo "  Couldn't make the icon, so Solanum gets the generic one (details in $BUILD_DIR/makeicon.log)."
  fi
fi
[[ -f "$BUILD_DIR/AppIcon.icns" ]] && cp "$BUILD_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp Support/Bells.svg Support/Solanum.svg Support/QuantumMoon.png Support/Sleeper.png Support/Fonts/SpaceMono-Regular.ttf "$APP/Contents/Resources/"

# Where this build came from, for Solanum's update check (Sources/Updater.swift): the repository (the main
# checkout, also when building in a worktree) and the commit.
REPO=""; COMMIT=""; BRANCH="${SOLANUM_BRANCH:-}"
if git rev-parse --git-dir >/dev/null 2>&1; then
  REPO="$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)"
  COMMIT="$(git rev-parse HEAD)"
  # The branch, for updates to come from (the updater builds detached and says which, in SOLANUM_BRANCH).
  [[ -n "$BRANCH" ]] || BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
  [[ "$BRANCH" == HEAD ]] && BRANCH=""
fi
# Escaped for the plist, so a folder named like "R&D" doesn't break it.
xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <!-- Web Pages may load plain http from the local network (a NAS, a router); everything else stays https only.
       The extension also refuses http to any other address itself (Sources/Core/WebSites.swift). -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>SolanumRepo</key><string>$(xml "$REPO")</string>
  <key>SolanumCommit</key><string>$COMMIT</string>
  <key>SolanumBranch</key><string>$(xml "$BRANCH")</string>
  <!-- Theme files (Name.solanumtheme, a zip of a theme and its pictures: Core/ThemePackFile.swift), Solanum's own. -->
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>app.solanum.theme</string>
      <key>UTTypeDescription</key><string>Solanum Theme</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.archive</string></array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key><array><string>solanumtheme</string></array>
        <key>public.mime-type</key><string>application/vnd.solanum.theme</string>
      </dict>
    </dict>
  </array>
  <!-- Theme links (solanum://theme/…), which offer to install the theme they carry. -->
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>Solanum Theme Link</string>
      <key>CFBundleURLSchemes</key><array><string>solanum</string></array>
    </dict>
  </array>
  <!-- Listed under Finder's Open With for text files (Alternate rank: never made the default app); theme files open
       here when double-clicked (Owner). -->
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Solanum Theme</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>LSItemContentTypes</key><array><string>app.solanum.theme</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Text</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.text</string><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist" || fail "The generated Info.plist is invalid."

# A stable identity keeps macOS privacy grants (Full Disk Access, folders) across rebuilds;
# ad-hoc signatures change every build, so TCC forgets them. Set SOLANUM_SIGN_ID to use a different certificate.
# A certificate that can't sign (no private key, expired, a locked keychain during an update) falls back to ad-hoc.
SIGN_ID="${SOLANUM_SIGN_ID:-Solanum Local}"
SIGNED=""
if security find-identity -p codesigning 2>/dev/null | grep -qF "\"$SIGN_ID\""; then
  echo "› Signing ($SIGN_ID)…"
  if codesign --force --deep -s "$SIGN_ID" "$APP"; then SIGNED=1
  else echo "  Couldn't sign with \"$SIGN_ID\"; signing ad-hoc instead (macOS may ask again for permissions)."; fi
else
  echo "› Signing (ad-hoc; create a \"$SIGN_ID\" code-signing cert to keep permissions across rebuilds)…"
fi
if [[ -z "$SIGNED" ]]; then
  OUT="$(codesign --force --deep -s - "$APP" 2>&1)" || { echo "$OUT" >&2; fail "Couldn't sign the app."; }
fi

if [[ -n "$NO_INSTALL" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$APP" 2>/dev/null || true
  echo "✓ Built $PWD/$APP (not installed; its self-tests: $PWD/$APP/Contents/MacOS/$APP_NAME --selftest)"
  exit 0
fi

# Copied in beside the old copy and then swapped with it, so a failed copy (a full disk) never leaves no Solanum at all.
echo "› Installing to ${INSTALL_DIR}…"
mkdir -p "$INSTALL_DIR"
NEW="$INSTALL_DIR/.$APP_NAME.app.new"; OLD="$INSTALL_DIR/.$APP_NAME.app.old"
# A Solanum that's running keeps its files: replacing them makes macOS lose track of it, and a little later its folder
# access (Desktop, Documents, Full Disk Access) stops working in every tab, with no prompt, until it restarts. So
# then the build waits here, and Solanum moves it into place when it quits or restarts (PendingInstall in Updater.swift).
PENDING="$INSTALL_DIR/.$APP_NAME.app.pending"
rm -rf "$NEW" "$OLD"
cp -R "$APP" "$NEW"
# (ps, not pgrep: pgrep doesn't list the shell's own ancestors, and this often runs in a Solanum tab.)
if [[ -e "$INSTALL_DIR/$APP_NAME.app" ]] && grep -Fxq "$INSTALL_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" <<<"$(ps -axo comm=)"; then
  rm -rf "$PENDING"
  mv "$NEW" "$PENDING"
  INSTALLED="Built; Solanum is running, so the new build goes in when it quits or restarts (⇧⌘R)"
else
  rm -rf "$PENDING"
  [[ -e "$INSTALL_DIR/$APP_NAME.app" ]] && mv "$INSTALL_DIR/$APP_NAME.app" "$OLD"
  mv "$NEW" "$INSTALL_DIR/$APP_NAME.app"
  rm -rf "$OLD"
  INSTALLED="Installed $INSTALL_DIR/$APP_NAME.app"
fi
# Only the installed copy is Solanum to macOS: a registered build/ copy can be launched beside it (a second Solanum).
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$APP" 2>/dev/null || true
echo "✓ $INSTALLED"
