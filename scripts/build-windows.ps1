param(
    [ValidateSet("Debug", "Release")]
    [string]$Configuration = "Release",
    [switch]$SkipTests,
    [switch]$FrameworkDependent
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$Dotnet = if (Test-Path "$env:USERPROFILE\.dotnet\dotnet.exe") { "$env:USERPROFILE\.dotnet\dotnet.exe" } else { "dotnet" }
$env:DOTNET_CLI_HOME = Join-Path $RepoRoot ".build\dotnet-home"
$env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = "1"
$env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"

$OutDir = Join-Path $RepoRoot "build\windows"
$HelpersDir = Join-Path $OutDir "Helpers"
New-Item -ItemType Directory -Force -Path $HelpersDir | Out-Null

Write-Host "==> [1/4] Building sshmon-netd.exe (Windows native ConPTY + Win32 metrics)..." -ForegroundColor Cyan
& go -C (Join-Path $RepoRoot "mesh") build -o (Join-Path $HelpersDir "sshmon-netd.exe") ./netd/cmd/sshmon-netd
if ($LASTEXITCODE -ne 0) { throw "go build sshmon-netd.exe failed" }

if (-not $SkipTests) {
    Write-Host "==> [2/4] Running Go mesh/netd & proto tests..." -ForegroundColor Cyan
    & go -C (Join-Path $RepoRoot "mesh") test -count=1 ./proto/... ./netd/...
    if ($LASTEXITCODE -ne 0) { throw "go test failed" }

    Write-Host "==> [3/4] Running C# SSHMon.Tests (Core + Native Terminal)..." -ForegroundColor Cyan
    & $Dotnet test (Join-Path $RepoRoot "windows\tests\SSHMon.Tests\SSHMon.Tests.csproj") --no-restore -c $Configuration -m:1 -p:UseSharedCompilation=false
    if ($LASTEXITCODE -ne 0) { throw "dotnet test failed" }
}

Write-Host "==> [4/4] Publishing SSHMon.App ($Configuration)..." -ForegroundColor Cyan
$publishArgs = @(
    "publish", (Join-Path $RepoRoot "windows\src\SSHMon.App\SSHMon.App.csproj"),
    "-c", $Configuration, "-o", $OutDir, "-m:1", "-p:UseSharedCompilation=false"
)
if ($FrameworkDependent) {
    $publishArgs += "--no-restore"
} else {
    # Self-contained: bundles the .NET runtime + WPF so the exe runs on any Windows 10/11 x64 without installing .NET.
    $publishArgs += @("-r", "win-x64", "--self-contained", "true", "-p:PublishSingleFile=false", "-p:IncludeNativeLibrariesForSelfExtract=true")
}
& $Dotnet @publishArgs
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

Write-Host ""
Write-Host "Build succeeded! Output: $OutDir" -ForegroundColor Green
Write-Host "  - Main App:  $(Join-Path $OutDir 'SSHMon.exe')"
Write-Host "  - Mesh Core: $(Join-Path $HelpersDir 'sshmon-netd.exe')"
