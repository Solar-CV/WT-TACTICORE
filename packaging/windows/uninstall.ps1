param([string]$Root = "", [switch]$NoPause)

# TACTICORE - uninstaller. Restores the newest backup (kept beside the package or
# under %LOCALAPPDATA%\TACTICORE) and re-syncs the build pins from the restored
# files. ASCII only, same reasoning as install.ps1.

$ErrorActionPreference = 'Stop'
$pkg = Split-Path -Parent $MyInvocation.MyCommand.Path
$names = @('game.vromfs.bin', 'gui.vromfs.bin', 'aces.vromfs.bin')

function Fail($message) {
    Write-Host ""
    Write-Host "[FAIL] $message" -ForegroundColor Red
    Write-Host ""
    if (-not $NoPause) { Read-Host "Press Enter to exit" }
    exit 1
}

function Find-NewestBackup {
    $roots = @($pkg, (Join-Path $env:LOCALAPPDATA 'TACTICORE'))
    $found = @()
    foreach ($dir in $roots) {
        if (Test-Path -LiteralPath $dir) {
            $found += Get-ChildItem -LiteralPath $dir -Directory -Filter 'backup_*' -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'game.vromfs.bin') }
        }
    }
    if (-not $found) { return $null }
    return ($found | Sort-Object Name -Descending | Select-Object -First 1)
}

Write-Host "===== TACTICORE v2.5b / uninstall =====" -ForegroundColor Cyan

if (Get-Process -Name 'aces' -ErrorAction SilentlyContinue) {
    Fail "The game is running. Exit it completely first."
}

$backup = Find-NewestBackup
if (-not $backup) {
    Fail "No backup found (backup_*). Use the launcher's file verification instead."
}
Write-Host "Backup: $($backup.FullName)"

$game = $null
$record = Join-Path $backup.FullName 'source-root.txt'
if (Test-Path -LiteralPath $record) {
    $recorded = (Get-Content -LiteralPath $record -Raw -Encoding UTF8).Trim()
    if ($recorded -and (Test-Path -LiteralPath (Join-Path $recorded 'client\aces.vromfs.bin'))) { $game = $recorded }
}
if (-not $game -and $Root) {
    $candidate = $Root.Trim().Trim('"').TrimEnd('\', '/')
    if (Test-Path -LiteralPath (Join-Path $candidate 'client\aces.vromfs.bin')) { $game = $candidate }
}
if (-not $game) {
    foreach ($candidate in @(
            'D:\Warthunder\WarThunderOffline_0.9.5\WarThunderOffline',
            'D:\WarThunderOffline',
            'E:\WarThunderOffline',
            'F:\WarThunderOffline',
            'C:\WarThunderOffline')) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'client\aces.vromfs.bin')) { $game = $candidate; break }
    }
}
if (-not $game) {
    Fail "Game folder not found. Drag the game folder onto uninstall.cmd."
}
Write-Host "Game folder: $game"

try {
    foreach ($name in $names) {
        $src = Join-Path $backup.FullName $name
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $game "client\$name") -Force
        }
    }
    $pinsFile = Join-Path $backup.FullName 'client-build.json'
    $pinsPath = Join-Path $game 'data\client-build.json'
    # Take the backup copy for every other field (modsFingerprint, display
    # version, ...), then recompute the three archive hashes from the files that
    # are actually on disk. Trusting the backup blindly left the pins pointing at
    # the patch whenever the pre-install pins were already inconsistent, and the
    # launcher then refuses to start with an inconsistent archive error.
    if (Test-Path -LiteralPath $pinsFile) {
        Copy-Item -LiteralPath $pinsFile -Destination $pinsPath -Force
    }
    $pins = Get-Content -LiteralPath $pinsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($pair in @(@('game.vromfs.bin','gameSHA256'), @('gui.vromfs.bin','guiSHA256'), @('aces.vromfs.bin','acesSHA256'))) {
        $file = Join-Path $game ("client\" + $pair[0])
        if (Test-Path -LiteralPath $file) {
            $pins.($pair[1]) = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower()
        }
    }
    $pins | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $pinsPath -Encoding UTF8
} catch {
    Fail "Restore failed: $($_.Exception.Message)"
}

Write-Host ""
Write-Host "[OK] Restored to the pre-install state." -ForegroundColor Green
Write-Host ""
if (-not $NoPause) { Read-Host "Press Enter to exit" }
