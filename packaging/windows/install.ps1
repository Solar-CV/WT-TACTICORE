param([string]$Root = "", [switch]$NoPause)

# TACTICORE ground-AI + client patch - installer
# ASCII only: Windows PowerShell 5.1 reads a .ps1 without a BOM as ANSI, and any
# non-ASCII message breaks the parser before a single line runs. Chinese text
# lives in the .md files and in the .cmd launcher (which is GBK encoded).

$ErrorActionPreference = 'Stop'
$pkg = Split-Path -Parent $MyInvocation.MyCommand.Path
$archives = Join-Path $pkg 'archives'
$expectedVersion = '2.61.0.11'

$items = @(
    @{ Name = 'game.vromfs.bin'; Hash = 'b617102c30df8cb57df49757bd7b1660cd2ae9d7f8b49e82b7d32cf68ab190d5'; Pin = 'gameSHA256' },
    @{ Name = 'gui.vromfs.bin';  Hash = '00ea2e0647ae6d686acb72619e21ec2331ecbc223bf33d8f1d5b79f876d19269'; Pin = 'guiSHA256' },
    @{ Name = 'aces.vromfs.bin'; Hash = 'f905adbf70188b6baa4d7fb3067df2564a3f9ef4a83ef6fe300c5ddfc5bed312'; Pin = 'acesSHA256' }
)

function Fail($message) {
    Write-Host ""
    Write-Host "[FAIL] $message" -ForegroundColor Red
    Write-Host ""
    if (-not $NoPause) { Read-Host "Press Enter to exit" }
    exit 1
}

function Sha256($path) {
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
}

function Test-GameRoot($path) {
    if (-not $path) { return $false }
    $path = $path.Trim().TrimEnd('\', '/')
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { return $false }
    return (Test-Path -LiteralPath (Join-Path $path 'client\game.vromfs.bin')) -and
           (Test-Path -LiteralPath (Join-Path $path 'client\aces.vromfs.bin')) -and
           (Test-Path -LiteralPath (Join-Path $path 'data\client-build.json'))
}

Write-Host "===== TACTICORE v2.5b / install =====" -ForegroundColor Cyan

# 1. Locate the game. An explicit -Root is authoritative: falling back to the
#    hardcoded paths would patch somebody else's install without a word.
$game = $null
$explicit = $false
if ($Root) {
    $explicit = $true
    $candidate = $Root.Trim().Trim('"').TrimEnd('\', '/')
    if (Test-GameRoot $candidate) { $game = $candidate }
} else {
    foreach ($candidate in @(
            'D:\Warthunder\WarThunderOffline_0.9.5\WarThunderOffline',
            'D:\WarThunderOffline',
            'E:\WarThunderOffline',
            'F:\WarThunderOffline',
            'C:\WarThunderOffline')) {
        if (Test-GameRoot $candidate) { $game = $candidate.TrimEnd('\', '/'); break }
    }
}
if (-not $game) {
    if ($explicit) {
        Fail "That folder is not a game root: $Root`nIt must contain client\game.vromfs.bin, client\aces.vromfs.bin and data\client-build.json."
    }
    Fail "Game folder not found. Drag the game folder onto install.cmd, or run:`n  powershell -ExecutionPolicy Bypass -File install.ps1 -Root `"your game folder`""
}
Write-Host "Game folder: $game"

# 2. Version gate
$pinsPath = Join-Path $game 'data\client-build.json'
try {
    $pins = Get-Content -LiteralPath $pinsPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Fail "Cannot read data\client-build.json. This is probably not a complete game folder."
}
if ($pins.clientVersion -and $pins.clientVersion -ne $expectedVersion) {
    Fail "Client version is $($pins.clientVersion); this patch only supports $expectedVersion."
}
Write-Host "Client version: $($pins.clientVersion)"

# 3. Game must be closed
if (Get-Process -Name 'aces' -ErrorAction SilentlyContinue) {
    Fail "The game is running. Exit it completely first."
}

# 4. Verify the package
foreach ($it in $items) {
    $source = Join-Path $archives $it.Name
    if (-not (Test-Path -LiteralPath $source)) { Fail "Package incomplete: archives\$($it.Name) missing" }
    if ((Sha256 $source) -ne $it.Hash) { Fail "Package corrupt: $($it.Name) checksum mismatch, re-extract." }
}
Write-Host "Package verified" -ForegroundColor Green

# 5. Backup. Prefer next to the package; fall back to the user profile when the
#    package folder is read-only (USB stick, Program Files, zip preview).
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$backup = Join-Path $pkg "backup_$stamp"
try {
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $game 'client\game.vromfs.bin') -Destination $backup -Force
} catch {
    $backup = Join-Path $env:LOCALAPPDATA "TACTICORE\backup_$stamp"
    try {
        New-Item -ItemType Directory -Path $backup -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $game 'client\game.vromfs.bin') -Destination $backup -Force
    } catch {
        Fail "No writable backup location. Extract the package to D: or the Desktop and retry."
    }
}
foreach ($it in $items) { Copy-Item -LiteralPath (Join-Path $game "client\$($it.Name)") -Destination $backup -Force }
Copy-Item -LiteralPath $pinsPath -Destination $backup -Force
Set-Content -LiteralPath (Join-Path $backup 'source-root.txt') -Value $game -Encoding UTF8
Write-Host "Backup: $backup"

# 6. Replace
try {
    foreach ($it in $items) {
        $target = Join-Path $game "client\$($it.Name)"
        $incoming = "$target.incoming"
        Copy-Item -LiteralPath (Join-Path $archives $it.Name) -Destination $incoming -Force
        Move-Item -LiteralPath $incoming -Destination $target -Force
    }
} catch {
    Write-Host "[ROLLBACK] replace failed, restoring backup" -ForegroundColor Yellow
    foreach ($it in $items) {
        $leftover = Join-Path $game "client\$($it.Name).incoming"
        if (Test-Path -LiteralPath $leftover) { Remove-Item -LiteralPath $leftover -Force -ErrorAction SilentlyContinue }
        Copy-Item -LiteralPath (Join-Path $backup $it.Name) -Destination (Join-Path $game "client\$($it.Name)") -Force
    }
    Copy-Item -LiteralPath (Join-Path $backup 'client-build.json') -Destination $pinsPath -Force
    Fail "Replace failed: $($_.Exception.Message)"
}

# 7. Sync the build pins
foreach ($it in $items) { $pins.($it.Pin) = $it.Hash }
$pins | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $pinsPath -Encoding UTF8
Write-Host "Build pins synced"

# 8. Verify
$ok = $true
foreach ($it in $items) {
    if ((Sha256 (Join-Path $game "client\$($it.Name)")) -ne $it.Hash) {
        $ok = $false
        Write-Host "[VERIFY FAILED] $($it.Name)" -ForegroundColor Red
    }
}
if (-not $ok) {
    Write-Host "[ROLLBACK] verification failed, restoring backup" -ForegroundColor Yellow
    foreach ($it in $items) { Copy-Item -LiteralPath (Join-Path $backup $it.Name) -Destination (Join-Path $game "client\$($it.Name)") -Force }
    Copy-Item -LiteralPath (Join-Path $backup 'client-build.json') -Destination $pinsPath -Force
    Fail "Verification failed, game restored to the pre-install state."
}

Write-Host ""
Write-Host "[OK] Installed. Launch the game." -ForegroundColor Green
Write-Host "To revert: run uninstall.cmd"
Write-Host ""
if (-not $NoPause) { Read-Host "Press Enter to exit" }
