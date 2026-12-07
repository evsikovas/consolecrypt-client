# Windows: .\client\scripts\build-windows.ps1 -Installer   (-NoCli: without bin\consolecrypt-cli.exe)
# Prerequisites: docs/public/BUILD_WINDOWS.md
param([switch]$Debug, [string]$Commit = '', [switch]$Mock, [switch]$NoCli, [switch]$Installer, [switch]$PackageOnly)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command failed (exit $LASTEXITCODE)" }
}
function Find-InnoSetup {
    $command = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        foreach ($relative in @('Inno Setup 6\ISCC.exe', 'Programs\Inno Setup 6\ISCC.exe')) {
            $candidate = Join-Path $base $relative
            if (Test-Path $candidate) { return $candidate }
        }
    }
    throw 'Inno Setup 6 is required for -Installer: https://jrsoftware.org/isdl.php'
}
function Find-VcRuntime {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path $vswhere)) { throw 'Visual Studio C++ tools are missing; see docs/public/BUILD_WINDOWS.md' }
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $vs) { throw 'Visual Studio Desktop development with C++ is required' }
    $redist = Join-Path $vs 'VC\Redist\MSVC'
    if (Test-Path $redist) {
        foreach ($version in (Get-ChildItem $redist -Directory | Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } | Sort-Object { [version]$_.Name } -Descending)) {
            $x64 = Join-Path $version.FullName 'x64'
            if (-not (Test-Path $x64)) { continue }
            foreach ($crt in (Get-ChildItem $x64 -Directory -Filter 'Microsoft.VC*.CRT')) {
                $required = @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')
                if (@($required | Where-Object { -not (Test-Path (Join-Path $crt.FullName $_)) }).Count -eq 0) { return $crt.FullName }
            }
        }
    }
    throw 'Visual C++ x64 runtime DLLs not found. Install current MSVC C++ tools in Visual Studio Installer.'
}
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Src = $Repo
$TmpWt = $null
$OriginalLocation = Get-Location
$OriginalCargoTarget = $env:CARGO_TARGET_DIR
$OriginalBridgeTarget = $env:CONSOLECRYPT_CARGO_TARGET_DIR
try {
    if ($Debug -and $Installer) { throw 'Installers require a release build; remove -Debug' }
    if ($PackageOnly -and ($Debug -or $Mock -or $Commit -ne '' -or -not $NoCli)) {
        throw '-PackageOnly requires the current release bundle and -NoCli'
    }
    foreach ($tool in @('flutter', 'cargo', 'rustup', 'perl', 'git', 'python')) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Missing $tool; see docs/public/BUILD_WINDOWS.md" }
    }
    $Iscc = if ($Installer) { Find-InnoSetup } else { $null }
    $Runtime = if (-not $Debug) { Find-VcRuntime } else { $null }
    if ($Commit -ne '') {
        $TmpWt = Join-Path $env:TEMP ('consolecrypt-build-' + [guid]::NewGuid().ToString('N'))
        Invoke-Checked git @('-C', $Repo, 'worktree', 'add', '--detach', $TmpWt, $Commit)
        $Src = $TmpWt
    }
    if (Test-Path (Join-Path $Src 'client\rust\rdp-core')) {
        Invoke-Checked python @((Join-Path $Src 'client\scripts\verify-release-identity.py'), '--root', $Src)
    }
    $Mode = if ($Debug) { 'debug' } else { 'release' }
    # OpenSSL adds long source paths below Cargo's target directory. Keep it
    # out of Flutter's deeply nested build/windows/.../plugins directory.
    $env:CONSOLECRYPT_CARGO_TARGET_DIR = if ($env:CC_CARGO_TARGET_ROOT) { Join-Path $env:CC_CARGO_TARGET_ROOT 'windows-rust' } else { Join-Path $Src 'target\windows-rust' }
    $Out = Join-Path $Repo 'dist\windows'
    New-Item -ItemType Directory -Force -Path $Out | Out-Null
    if ($PackageOnly) {
        $pubspec = Get-Content (Join-Path $Src 'client/flutter/pubspec.yaml') -Raw
        if ($pubspec -notmatch '(?m)^version:\s*(\S+)') { throw 'Missing source build version' }
        $BuildVersion = $Matches[1]
    } else {
        $BuildVersion = & python (Join-Path $Repo 'client\scripts\bump-version.py') --root $Repo --source-root $Src
        if ($LASTEXITCODE -ne 0) { throw 'Version bump failed' }
    }
    $BuildVersion = "$BuildVersion".Trim()
    # A historical -Commit checkout may predate this helper. Use the policy
    # shipped with the build script, as bump-version.py above already does.
    $FileVersion = & python (Join-Path $PSScriptRoot 'windows-file-version.py') $BuildVersion
    if ($LASTEXITCODE -ne 0) { throw 'Invalid Windows build version' }
    $FileVersion = "$FileVersion".Trim()
    Write-Host "==> ConsoleCrypt $BuildVersion ($Mode, Windows x64)"
    Set-Location (Join-Path $Src 'client\flutter')
    if (-not $PackageOnly) {
        Invoke-Checked flutter @('pub', 'get')
        $BuildArgs = @('build', 'windows', "--$Mode")
        if ($Mock) { $BuildArgs += '--dart-define=CC_MOCK=true' }
        Invoke-Checked flutter $BuildArgs
    }
    $Configuration = if ($Debug) { 'Debug' } else { 'Release' }
    $Built = Join-Path (Get-Location) "build\windows\x64\runner\$Configuration"
    if ($PackageOnly) {
        $builtExe = Get-Item (Join-Path $Built 'ConsoleCrypt.exe')
        $info = $builtExe.VersionInfo
        $actualVersion = "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart).$($info.FilePrivatePart)"
        if ($actualVersion -ne $FileVersion -or $info.FileVersion -ne $BuildVersion -or $info.ProductVersion -ne $BuildVersion) {
            throw 'Existing runner has a different build version'
        }
    }
    $AppOut = Join-Path $Out 'ConsoleCrypt'
    $ExpectedAppOut = [IO.Path]::GetFullPath((Join-Path $Repo 'dist\windows\ConsoleCrypt'))
    if ([IO.Path]::GetFullPath($AppOut) -ne $ExpectedAppOut) { throw 'Unexpected Windows staging directory' }
    foreach ($directory in @((Join-Path $Repo 'dist'), $Out, $AppOut)) {
        if ((Test-Path -LiteralPath $directory) -and
            ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to replace a linked staging directory: $directory"
        }
    }
    if (Test-Path $AppOut) { Remove-Item -Recurse -Force $AppOut }
    Copy-Item -Recurse $Built $AppOut
    if ($Runtime) { Copy-Item (Join-Path $Runtime '*.dll') $AppOut -Force }
    $RequiredBundle = @('ConsoleCrypt.exe', 'flutter_windows.dll', 'cc_bridge.dll', 'data\icudtl.dat')
    if (Test-Path (Join-Path $Src 'client\flutter\windows\terminal_tools\imgcat.cpp')) {
        $RequiredBundle += 'data\terminal-tools\imgcat.exe'
    }
    $TerminalLauncher = Join-Path $Src 'client\packaging\windows\ConsoleCrypt Terminal.cmd'
    if (Test-Path -LiteralPath $TerminalLauncher -PathType Leaf) {
        Copy-Item -LiteralPath $TerminalLauncher -Destination $AppOut
        $RequiredBundle += 'ConsoleCrypt Terminal.cmd'
    }
    if (-not $Debug) {
        # The optional llama.cpp child runs from appdata and resolves these
        # app-local CRT libraries through the application's directory in PATH.
        $RequiredBundle += @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')
    }
    foreach ($required in $RequiredBundle) {
        $bundleFile = Join-Path $AppOut $required
        if (-not (Test-Path $bundleFile -PathType Leaf) -or (Get-Item $bundleFile).Length -eq 0) { throw "Incomplete Flutter bundle: $required" }
    }
    if (Test-Path (Join-Path $Src 'LICENSE')) {
        Copy-Item (Join-Path $Src 'LICENSE') $AppOut -Force
    } else {
        # Historical commits retain the licenses originally published with them.
        Copy-Item (Join-Path $Src 'LICENSE-MIT'), (Join-Path $Src 'LICENSE-APACHE') $AppOut -Force
    }
    if (Test-Path (Join-Path $Src 'client\rust\rdp-core')) {
        Copy-Item (Join-Path $Src 'client\rust\rdp-core\THIRD_PARTY_NOTICES.txt') (Join-Path $AppOut 'RDP-THIRD-PARTY-NOTICES.txt')
    }
    if (-not $NoCli) {
        Set-Location (Join-Path $Src 'client\rust')
        $env:CARGO_TARGET_DIR = Join-Path $Src 'client\rust\target\dist'
        Invoke-Checked cargo @('build', '--release', '--locked', '-p', 'cc-cli')
        # Settings → Command line adds this folder to the user's PATH.
        $CliDir = Join-Path $AppOut 'bin'
        New-Item -ItemType Directory -Force $CliDir | Out-Null
        Copy-Item (Join-Path $env:CARGO_TARGET_DIR 'release\consolecrypt-cli.exe') (Join-Path $CliDir 'consolecrypt-cli.exe') -Force
        $stagedCli = Join-Path $CliDir 'consolecrypt-cli.exe'
        $reported = & $stagedCli --version
        if ($LASTEXITCODE -ne 0 -or $reported -ne "consolecrypt-cli $BuildVersion") {
            throw "Bundled CLI version does not match $BuildVersion"
        }
        $RequiredBundle += 'bin\consolecrypt-cli.exe'
    }
    $Zip = Join-Path $Out 'ConsoleCrypt-windows.zip'
    if (Test-Path $Zip) { Remove-Item -Force $Zip }
    Compress-Archive -Path (Join-Path $AppOut '*') -DestinationPath $Zip
    # Verify the delivered ZIP boundary, not merely the staging folder. A
    # machine-wide Visual C++ redistributable must not mask a missing DLL.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipContents = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $entries = @{}
        foreach ($entry in $zipContents.Entries) { $entries[$entry.FullName.Replace('\', '/').ToLowerInvariant()] = $entry }
        foreach ($required in $RequiredBundle) {
            $name = $required.Replace('\', '/').ToLowerInvariant()
            if (-not $entries.ContainsKey($name) -or $entries[$name].Length -eq 0) { throw "Incomplete Windows ZIP: $required" }
        }
    } finally { $zipContents.Dispose() }
    $Artifacts = @($Zip)
    if ($Installer) {
        $SetupName = "ConsoleCrypt-$BuildVersion-windows-x64-setup"
        Invoke-Checked $Iscc @("/DAppVersion=$BuildVersion", "/DFileVersion=$FileVersion", "/DAppSource=$AppOut", "/DRepoRoot=$Src", "/DOutputDir=$Out", "/DOutputName=$SetupName", (Join-Path $Src 'client\packaging\windows\ConsoleCrypt.iss'))
        $Setup = Join-Path $Out "$SetupName.exe"
        if (-not (Test-Path $Setup)) { throw 'Inno Setup produced no installer' }
        $Artifacts += $Setup
    }
    foreach ($file in $Artifacts) {
        $hash = (Get-FileHash -Algorithm SHA256 $file).Hash.ToLowerInvariant()
        Set-Content -Path "$file.sha256" -Value "$hash  $([IO.Path]::GetFileName($file))" -Encoding ascii
    }
    Set-Content -Path (Join-Path $Out 'ConsoleCrypt.version') -Value $BuildVersion -Encoding ascii
    Write-Host "Done -> $Out"
    Write-Host 'Keep the complete app folder together. Public installers need Windows code signing.'
}
finally {
    Set-Location $OriginalLocation
    $env:CARGO_TARGET_DIR = $OriginalCargoTarget
    $env:CONSOLECRYPT_CARGO_TARGET_DIR = $OriginalBridgeTarget
    if ($TmpWt -and (Test-Path $TmpWt)) { & git -C $Repo worktree remove --force $TmpWt }
}
