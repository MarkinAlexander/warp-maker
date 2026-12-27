# WARP-MAKER elevated helper: import configs into the AmneziaWG UI store
# and/or install a tunnel service. Called by warp-maker.ps1 with admin rights.
# ASCII only on purpose: no encoding surprises in elevated PowerShell.
param(
    [string]$Mode,                 # connect | import
    [string]$ConfPath = '',
    [string[]]$Paths = @(),
    [string]$AWGExe = ''
)
$ErrorActionPreference = 'Stop'
$store = Join-Path $env:ProgramFiles 'AmneziaWG\Data\Configurations'

function Add-ToStore([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { Write-Output "MISSING: $path"; return }
    $name = [IO.Path]::GetFileName($path)
    if (-not (Test-Path -LiteralPath $store)) { New-Item -ItemType Directory -Path $store -Force | Out-Null }
    $plain = Join-Path $store $name
    $dpapi = $plain + '.dpapi'
    if ((Test-Path -LiteralPath $plain) -or (Test-Path -LiteralPath $dpapi)) {
        Write-Output "EXISTS: $name"
        return
    }
    # dropping the file here makes the manager service encrypt it (DPAPI),
    # after which the tunnel shows up in the AmneziaWG window and tray menu
    Copy-Item -LiteralPath $path -Destination $plain -Force
    Write-Output "IMPORTED: $name"
}

if ($Mode -eq 'connect') {
    Add-ToStore $ConfPath
    & $AWGExe /installtunnelservice $ConfPath
    exit $LASTEXITCODE
}
if ($Mode -eq 'import') {
    foreach ($p in $Paths) { Add-ToStore $p }
    exit 0
}
exit 2
