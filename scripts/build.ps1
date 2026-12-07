#Requires -Version 7.3
# Builds Chromium for Windows x64 at the tag in version.txt and packages it.
# Resumable: rerun with the same -WorkDir to continue. -StopAt stops the build cleanly at that time
# (CI stages); without it the build runs to the end. Writes done=true|false to GITHUB_OUTPUT.
param(
    [string]$WorkDir = "$PSScriptRoot\..\work",
    [Nullable[datetime]]$StopAt,
    [int]$Jobs  # parallel compile jobs; 0 = autoninja's default. Lower it if RAM runs out.
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true  # a failing git/gclient/gn stops the script

$Root = Resolve-Path "$PSScriptRoot\.."
$Version = (Get-Content "$Root\version.txt" -Raw).Trim()
if ($Version -notmatch '^\d+\.\d+\.\d+\.\d+$') { throw "version.txt invalide : '$Version'" }

New-Item -ItemType Directory -Force $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path
Set-Location $WorkDir

# Use the local Visual Studio, not Google's internal toolchain.
$env:DEPOT_TOOLS_WIN_TOOLCHAIN = '0'
git config --global core.autocrlf false
git config --global core.filemode false
git config --global core.longpaths true

if (-not (Test-Path depot_tools)) {
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
}
$env:PATH = "$WorkDir\depot_tools;$env:PATH"

# Sources, patches and gn gen, once per version and patch set: editing, adding or removing a
# patch re-applies them all on the pristine tag, and only the files they touch get recompiled.
$Patches = @(Get-ChildItem "$Root\patches" -Filter *.patch | Sort-Object Name)
$State = (@($Version) + ($Patches | ForEach-Object { "$($_.Name):$((Get-FileHash $_.FullName).Hash)" })) -join ' '
$Marker = "$WorkDir\setup-done.txt"
$Previous = Get-Content $Marker -ErrorAction Ignore
$Fresh = $Previous -ne $State
if ($Fresh -and "$Previous".Split(' ')[0] -ne $Version) {
    gclient --version  # first run bootstraps depot_tools' python/git
    # PGO profiles are required by is_official_build.
    @"
solutions = [{
  'name': 'src',
  'url': 'https://chromium.googlesource.com/chromium/src.git',
  'managed': False,
  'custom_deps': {},
  'custom_vars': {'checkout_pgo_profiles': True},
}]
"@ | Set-Content .gclient -Encoding utf8NoBOM
    gclient sync --revision "src@refs/tags/$Version" --no-history --reset
}
if ($Fresh) {
    # Back to the pristine tag, dropping earlier patches and the files they added.
    # Discards manual edits under src; ignored files (out\, hook outputs) are kept.
    git -C src reset --hard --quiet
    git -C src clean -fd --quiet
    foreach ($Patch in $Patches) {
        Write-Host "Patch: $($Patch.Name)"
        git -C src apply --check $Patch.FullName
        git -C src apply $Patch.FullName
    }

    New-Item -ItemType Directory -Force src\out\Default | Out-Null
    @'
is_debug = false
is_official_build = true
symbol_level = 0
target_cpu = "x64"
'@ | Set-Content src\out\Default\args.gn -Encoding utf8NoBOM
}

# Windows SDK at the exact version this Chromium wants (headers/libs + Debugging Tools for dbghelp.dll).
# Checked on every run: it is machine state, not part of the saved work dir, and compiling uses it.
$Sdk = [regex]::Match((Get-Content src\build\vs_toolchain.py -Raw), "SDK_VERSION = '([\d.]+)'").Groups[1].Value
if (-not $Sdk) { throw 'SDK_VERSION introuvable dans src\build\vs_toolchain.py' }
$Kits = "${env:ProgramFiles(x86)}\Windows Kits\10"
$Needed = "$Kits\Include\$Sdk\um\windows.h", "$Kits\Lib\$Sdk\um\x64\kernel32.lib", "$Kits\Debuggers\x64\dbghelp.dll"
if ($Needed | Where-Object { -not (Test-Path $_) }) {
    $Id = 'Microsoft.WindowsSDK.' + ($Sdk -replace '\.0$')  # 10.0.28000.0 -> Microsoft.WindowsSDK.10.0.28000
    $PSNativeCommandUseErrorActionPreference = $false  # winget's exit code is unreliable; the file check decides
    winget install --id $Id --force --silent --disable-interactivity `
        --accept-package-agreements --accept-source-agreements `
        --override '/features OptionId.DesktopCPPx86 OptionId.DesktopCPPx64 OptionId.SigningTools OptionId.WindowsDesktopDebuggers /quiet /norestart'
    $PSNativeCommandUseErrorActionPreference = $true
    $Missing = $Needed | Where-Object { -not (Test-Path $_) }
    if ($Missing) { throw "Windows SDK $Sdk incomplet après installation ($Id) : $Missing" }
}

if ($Fresh) {
    Push-Location src
    gn gen out\Default
    Pop-Location
    $State | Set-Content $Marker
}

# Build until done or until StopAt. On timeout, Ctrl+Break makes siso/ninja stop cleanly and keep
# their state, so the next run resumes where this one stopped (a hard kill could leave bad outputs).
$Timer = "$WorkDir\run_until.py"
@'
import signal, subprocess, sys
p = subprocess.Popen([sys.executable] + sys.argv[2:], creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
try:
    sys.exit(p.wait(timeout=float(sys.argv[1]) or None))
except subprocess.TimeoutExpired:
    p.send_signal(signal.CTRL_BREAK_EVENT)
    p.wait()
    sys.exit(124)
'@ | Set-Content $Timer -Encoding utf8NoBOM

$Timeout = if ($StopAt) { [math]::Floor(($StopAt.Value - (Get-Date)).TotalSeconds) } else { 0 }
if ($StopAt -and $Timeout -le 0) {
    $Code = 124
} else {
    Set-Location "$WorkDir\src"
    $PSNativeCommandUseErrorActionPreference = $false
    $J = if ($Jobs) { '-j', $Jobs } else { @() }
    python3 $Timer $Timeout "$WorkDir\depot_tools\autoninja.py" @J -C out\Default chrome
    $Code = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    # autoninja.py dies at once on Ctrl+Break; siso/ninja keep shutting down after it.
    Get-Process siso, ninja -ErrorAction Ignore | Wait-Process
    Set-Location $WorkDir
}
if ($Code -ne 0 -and $Code -ne 124) { throw "Build échoué (code $Code)" }
$Done = $Code -eq 0
if ($env:GITHUB_OUTPUT) { "done=$("$Done".ToLower())" >> $env:GITHUB_OUTPUT }
if (-not $Done) { Write-Host 'Build interrompu à StopAt, reprise au prochain lancement.'; exit 0 }

# Package: runtime files only (the full out dir is tens of GB of obj/ and .lib).
# shortcut: extension filter, not chrome/tools/build/win/FILES.cfg; switch to FILES.cfg if a runtime file is missing.
$Out = "$WorkDir\src\out\Default"
$Name = "chrome-$Version-win64"
$Stage = "$WorkDir\$Name"
Remove-Item -Recurse -Force $Stage -ErrorAction Ignore
New-Item -ItemType Directory $Stage | Out-Null
Get-ChildItem "$Out\*" -File -Include *.exe, *.dll, *.pak, *.bin, *.dat, *.json, *.manifest |
    Copy-Item -Destination $Stage
Copy-Item -Recurse "$Out\locales" $Stage
if (-not (Test-Path "$Stage\chrome.exe")) { throw 'chrome.exe absent de la sortie' }

$Zip = "$Root\$Name.zip"
Remove-Item -Force $Zip -ErrorAction Ignore
Compress-Archive -Path $Stage -DestinationPath $Zip
$Hash = (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLower()
"$Hash  $Name.zip" | Set-Content "$Zip.sha256" -Encoding ascii -NoNewline
Write-Host "OK: $Zip ($Hash)"
