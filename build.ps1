# Builds Solanum for Windows into build\windows:
#   Solanum.exe         the app
#   Solanum-test.exe    the same code as a console program, for --selftest and --window-test
#
#   .\build.ps1            release build (optimized)
#   .\build.ps1 -Debug     debug build
#   .\build.ps1 -Restart   then restarts the Solanum that's running into the new build, everything open coming back
#                          (Ctrl+Shift+R in Solanum does the same, whenever you like)
#   .\build.ps1 -Clean     starts from nothing, as after changing compilers
#
# Builds are incremental: Swift files compile in parallel, each on its own, and only those changed (or affected by a
# change) compile again; the canvas and icon only when they've changed; nothing links when nothing changed. Compiling the
# files separately rather than as one whole module was measured to leave the emulator just as fast (`Solanum-test
# --bench`), and takes a full build from about 95 seconds to about 35, and a typical one to a few seconds.
param([switch]$Debug, [switch]$Restart, [switch]$Clean)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

foreach ($tool in 'swiftc', 'clang-cl') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Error "$tool not found. Install Swift (see WINDOWS.md), then open a new terminal."
    }
}

$out = 'build\windows'
# Debug and release objects are kept apart, as they're compiled differently.
$objects = "$PWD\$out\$(if ($Debug) { 'debug' } else { 'release' })"
if ($Clean) { Remove-Item -Recurse -Force $objects -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force -Path $objects | Out-Null
$started = Get-Date

function Is-Newer($source, $target) { -not (Test-Path $target) -or (Get-Item $source).LastWriteTime -gt (Get-Item $target).LastWriteTime }

$canvasObject = "$objects\canvas.obj"
$canvasSources = 'Sources\Windows\CCanvas\canvas.cpp', 'Sources\Windows\CCanvas\canvas.h'
if ($canvasSources | Where-Object { Is-Newer $_ $canvasObject }) {
    Write-Host '> Compiling the canvas...'
    # A Visual Studio newer than the Clang that comes with Swift refuses it ("expected Clang 22 or newer", as on CI's
    # runners): the canvas uses little of its library, so it's let through.
    $cArgs = @('/nologo', '/MD', '/std:c++17', '/EHs-c-', '/GR-', '/c', '/D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH')
    if ($Debug) { $cArgs += '/Od', '/Zi' } else { $cArgs += '/O2' }
    & clang-cl @cArgs "/Fo$canvasObject" 'Sources\Windows\CCanvas\canvas.cpp'
    if ($LASTEXITCODE -ne 0) { Write-Error 'The canvas failed to compile (the errors are above).' }
}

# PDFs and media (Windows' PDF renderer through C++/WinRT, which needs exceptions, so it's compiled apart).
$mediaObject = "$objects\media.obj"
$mediaSources = 'Sources\Windows\CCanvas\media.cpp', 'Sources\Windows\CCanvas\canvas.h'
if ($mediaSources | Where-Object { Is-Newer $_ $mediaObject }) {
    Write-Host '> Compiling media...'
    $mArgs = @('/nologo', '/MD', '/std:c++20', '/EHsc', '/c', '/D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH', '-Wno-everything')
    if ($Debug) { $mArgs += '/Od', '/Zi' } else { $mArgs += '/O2' }
    & clang-cl @mArgs "/Fo$mediaObject" 'Sources\Windows\CCanvas\media.cpp'
    if ($LASTEXITCODE -ne 0) { Write-Error 'media.cpp failed to compile (the errors are above).' }
}

# The Web Pages extension's web view, WebView2 (webview.cpp). Its SDK, the headers and the loader linked in statically
# (so no DLL ships beside Solanum), comes from Microsoft's NuGet package, fetched once into build\ and checked against
# the hash of the version pinned here. The runtime itself is Edge's, already on Windows 10 and 11.
$webView2Version = '1.0.4191.47'
$webView2Hash = 'F492BBF547D0DA329553B6727435B677579B1E9F91CC9E4A1AD029366D5F23D0'
$webView2 = "$PWD\build\webview2-$webView2Version"
if (-not (Test-Path "$webView2\build\native\include\WebView2.h")) {
    Write-Host "> Fetching the WebView2 SDK $webView2Version..."
    New-Item -ItemType Directory -Force -Path build | Out-Null
    $package = "$PWD\build\webview2-$webView2Version.zip"
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -UseBasicParsing -OutFile $package `
        "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$webView2Version/microsoft.web.webview2.$webView2Version.nupkg"
    if ((Get-FileHash -Algorithm SHA256 $package).Hash -ne $webView2Hash) {
        Remove-Item $package
        Write-Error "The WebView2 SDK downloaded isn't the one expected (its SHA-256 differs), so it wasn't used."
    }
    Expand-Archive -Force $package $webView2
    Remove-Item $package
}
$webView2Arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
$webView2Loader = "$webView2\build\native\$webView2Arch\WebView2LoaderStatic.lib"
$webviewObject = "$objects\webview.obj"
$webviewSources = 'Sources\Windows\CCanvas\webview.cpp', 'Sources\Windows\CCanvas\webview.h'
if ($webviewSources | Where-Object { Is-Newer $_ $webviewObject }) {
    Write-Host '> Compiling the web view...'
    $wArgs = @('/nologo', '/MD', '/std:c++17', '/EHsc', '/c', '/D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH', '-Wno-everything', "/I$webView2\build\native\include")
    if ($Debug) { $wArgs += '/Od', '/Zi' } else { $wArgs += '/O2' }
    & clang-cl @wArgs "/Fo$webviewObject" 'Sources\Windows\CCanvas\webview.cpp'
    if ($LASTEXITCODE -ne 0) { Write-Error 'webview.cpp failed to compile (the errors are above).' }
}

# The icon, and the Quantum Moon's script, symbol and font, need a resource compiler: LLVM's comes with Swift, and
# Windows' with its SDK. Without either Solanum still works, with the generic icon and no reading on the Quantum Moon,
# so a problem here doesn't stop the build.
$iconResource = "$objects\Solanum.res"
$iconSources = 'Support\Windows\Solanum.rc', 'Support\Windows\Solanum.ico', 'Support\Bells.svg', 'Support\Solanum.svg', 'Support\QuantumMoon.png',
               'Support\Fonts\SpaceMono-Regular.ttf'
if ($iconSources | Where-Object { Is-Newer $_ $iconResource }) {
    Write-Host '> Compiling the icon and resources...'
    $rc = (Get-Command llvm-rc, rc -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $rc) {
        $rc = (Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\rc.exe" -ErrorAction SilentlyContinue | Select-Object -Last 1).FullName
    }
    if ($rc) { & $rc /nologo "/fo$iconResource" 'Support\Windows\Solanum.rc' 2>&1 | Write-Host }
}
$linkIcon = @()
if (Test-Path $iconResource) { $linkIcon = @('-Xlinker', $iconResource) } else { Write-Host "  Couldn't make the icon, so Solanum gets the generic one." }

Write-Host '> Compiling Swift...'
# As in build.sh: release skips the runtime exclusivity checks, which are costly in the emulator's per-byte loops.
$opt = if ($Debug) { '-Onone', '-g' } else { '-O', '-enforce-exclusivity=unchecked' }
$sources = Get-ChildItem 'Sources\Core\*.swift', 'Sources\UI\*.swift', 'Sources\Windows\*.swift' | ForEach-Object { $_.FullName }
# Where each file's object and dependencies go, which is what lets swiftc compile only what a change affects.
$map = @{ '' = @{ 'swift-dependencies' = "$objects\module.swiftdeps" } }
$swiftObjects = foreach ($s in $sources) {
    $name = [IO.Path]::GetFileNameWithoutExtension($s)
    $map[$s] = @{ object = "$objects\$name.obj"; 'swift-dependencies' = "$objects\$name.swiftdeps" }
    "$objects\$name.obj"
}
$map | ConvertTo-Json -Depth 3 | Set-Content -Encoding utf8 "$objects\output-file-map.json"
& swiftc @opt -swift-version 5 -module-name Solanum -c -incremental -enable-batch-mode -j $env:NUMBER_OF_PROCESSORS `
    -output-file-map "$objects\output-file-map.json" -I 'Sources\Windows\CCanvas' @sources
if ($LASTEXITCODE -ne 0) { Write-Error 'Swift failed to compile (the errors are above).' }

# Nothing to link when nothing has changed since the programs were made.
$inputs = @($swiftObjects) + $canvasObject + $mediaObject + $webviewObject + @(if (Test-Path $iconResource) { $iconResource })
$newest = ($inputs | ForEach-Object { (Get-Item $_).LastWriteTime } | Measure-Object -Maximum).Maximum
$programs = "$out\Solanum.exe", "$out\Solanum-test.exe"
$kind = if ($Debug) { 'debug' } else { 'release' }
$lastKind = Get-Content "$out\last-build.txt" -ErrorAction SilentlyContinue
$upToDate = $lastKind -eq $kind -and -not ($programs | Where-Object { -not (Test-Path $_) -or (Get-Item $_).LastWriteTime -lt $newest })
if ($upToDate) {
    Write-Host "Nothing changed: $out\Solanum.exe is up to date."
} else {
    Write-Host '> Linking...'
    # The linker announces the import library it makes for each program, which nothing here uses.
    # comdlg32: the Open dialog, for uploading files to an ssh host.
    # WindowsApp, propsys: PDFs and media's details (media.cpp).
    # WebView2's loader, and crypt32, shlwapi, version, ole32: the web view (webview.cpp).
    function Link-Program { & swiftc -module-name Solanum @swiftObjects $canvasObject $mediaObject $webviewObject @linkIcon -lcomdlg32 -lWindowsApp -lpropsys `
        -Xlinker $webView2Loader -lcrypt32 -lshlwapi -lversion -lole32 -ladvapi32 -lshell32 @args 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -notmatch 'Creating library' } | Write-Host }
    Link-Program -o "$out\Solanum-test.exe"
    if ($LASTEXITCODE -ne 0) { Write-Error 'Linking Solanum-test.exe failed.' }
    # A running Solanum.exe can't be overwritten, but it can be renamed: it carries on as Solanum.old-<time>.exe and the
    # new build takes its name, which is what a restart starts. (Run inside Solanum, closing it here would stop the build
    # itself.) Each one moved aside gets a name of its own, as one from a build before may still be running; those that
    # have closed since are cleared away.
    Get-ChildItem "$out\Solanum.old*.exe" -ErrorAction SilentlyContinue | Remove-Item -ErrorAction SilentlyContinue
    if (Test-Path "$out\Solanum.exe") {
        $aside = "$out\Solanum.old-$(Get-Date -Format 'yyyyMMdd-HHmmss').exe"
        try { Move-Item -Force "$out\Solanum.exe" $aside -ErrorAction Stop }
        catch { Write-Error "Couldn't move Solanum.exe aside ($($_.Exception.Message)). Close Solanum and build again." }
    }
    Link-Program -o "$out\Solanum.exe" -Xlinker /SUBSYSTEM:WINDOWS -Xlinker /ENTRY:mainCRTStartup
    if ($LASTEXITCODE -ne 0) { Write-Error 'Linking Solanum.exe failed.' }
    Set-Content "$out\last-build.txt" $kind
    Write-Host "Built $out\Solanum.exe and $out\Solanum-test.exe in $([int]((Get-Date) - $started).TotalSeconds)s"
}

# The commit and branch built, for updates (Updater.swift): Solanum checks that branch on origin against it (main when
# origin hasn't got it). The updater builds detached and says which branch in SOLANUM_BRANCH.
try {
    $commit = git rev-parse HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $commit) { Set-Content "$out\built-commit.txt" $commit }
    $branch = $env:SOLANUM_BRANCH
    if (-not $branch) { $branch = git rev-parse --abbrev-ref HEAD 2>$null }
    if ($branch -and $branch -ne 'HEAD') { Set-Content "$out\built-branch.txt" $branch }
    else { Remove-Item "$out\built-branch.txt" -ErrorAction SilentlyContinue }
} catch { }

if ($Restart) {
    # Asks the running Solanum to save what's open and restart into this build (or starts it, if none is running). Run
    # inside Solanum, this shell goes with it and comes back in the new one, showing this build's output.
    Write-Host 'Restarting Solanum...'
    & "$out\Solanum.exe" --restart-running
} elseif (-not $upToDate -and (Get-Process -Name 'Solanum*' -ErrorAction SilentlyContinue)) {
    Write-Host 'Solanum is running: press Ctrl+Shift+R in it to restart into this build.'
}
