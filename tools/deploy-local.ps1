# Deploys the Extreme Lite bot scripts into the local Dota 2 install.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File tools/deploy-local.ps1
#   powershell -ExecutionPolicy Bypass -File tools/deploy-local.ps1 -DotaPath "D:\Steam\steamapps\common\dota 2 beta"
#
# The script copies this repository's runtime files into
#   <Dota 2>/game/dota/scripts/vscripts/bots
#   <Dota 2>/game/dota/scripts/vscripts/game
# Any previous copy of the bots folder is renamed instead of deleted.

param(
    [string]$DotaPath = "E:\SteamLibrary\steamapps\common\dota 2 beta",
    [switch]$Force
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$vscripts = Join-Path $DotaPath "game\dota\scripts\vscripts"

if (-not (Test-Path $vscripts)) {
    throw "vscripts directory not found: $vscripts. Pass -DotaPath with your Dota 2 install folder."
}

$targetBots = Join-Path $vscripts "bots"
$targetGame = Join-Path $vscripts "game"

if (Test-Path $targetBots) {
    $isLink = (Get-Item $targetBots).LinkType -ne $null
    if ($isLink -and -not $Force) {
        throw "$targetBots is a symbolic link (Workshop install). Re-run with -Force to replace it, or delete the link first."
    }
    $isOwnDeploy = Test-Path (Join-Path $targetBots "FunLib\perf.lua")
    if ($isOwnDeploy -and -not $isLink) {
        # Previous Extreme Lite deploy: the repository is the source of truth.
        Remove-Item -LiteralPath $targetBots -Recurse -Force
        Write-Host "Removed previous Extreme Lite deploy at $targetBots"
    } else {
        $backup = "$targetBots.backup-" + (Get-Date -Format "yyyyMMdd-HHmmss")
        Move-Item -LiteralPath $targetBots -Destination $backup
        Write-Host "Existing bots folder moved to $backup"
    }
}

Write-Host "Copying bot scripts to $targetBots ..."
New-Item -ItemType Directory -Path $targetBots | Out-Null
$exclude = @("typescript")
robocopy (Join-Path $repoRoot "bots") $targetBots /E /NFL /NDL /NJH /NJS /NP /XD "typescript" | Out-Null
if ($LASTEXITCODE -ge 8) {
    throw "robocopy failed with exit code $LASTEXITCODE"
}

Write-Host "Copying engine glue files to $targetGame ..."
foreach ($file in @("botsinit.lua", "gameinit.lua", "dkjson.lua")) {
    Copy-Item -LiteralPath (Join-Path $repoRoot "game\$file") -Destination (Join-Path $targetGame $file) -Force
}

Write-Host ""
Write-Host "Deployed:"
Write-Host "  $targetBots"
Write-Host "  $targetGame\botsinit.lua, gameinit.lua, dkjson.lua"
Write-Host ""
Write-Host "Start Dota 2, create a Custom Lobby with server location 'Local Host'."
Write-Host "Bots load correctly when their names end with '.OHA'."
