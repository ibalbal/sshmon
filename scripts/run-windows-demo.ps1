param(
    [switch]$RealMode
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$ExePath = Join-Path $RepoRoot "build\windows\SSHMon.exe"

if (-not (Test-Path $ExePath)) {
    Write-Host "SSHMon.exe not found, running build-windows.ps1 first..." -ForegroundColor Yellow
    & (Join-Path $PSScriptRoot "build-windows.ps1") -Configuration Release -SkipTests
}

# Self-contained build bundles its own .NET runtime; no DOTNET_ROOT needed.

$argsList = @()
if (-not $RealMode) {
    $argsList += "--demo"
}

if ($argsList.Count -gt 0) {
    Start-Process -FilePath $ExePath -ArgumentList $argsList
} else {
    Start-Process -FilePath $ExePath
}
Write-Host "Launched $ExePath $($argsList -join ' ')" -ForegroundColor Green
