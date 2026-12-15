# GridKeeper installer for Windows.
#
#   One-liner (PowerShell):
#     irm https://raw.githubusercontent.com/T3R4Bit/gridkeeper/main/install.ps1 | iex
#   Or download the repo / release zip and double-click "Install GridKeeper.bat".
#
# Options (environment variables, so they also work with the one-liner):
#   GRIDKEEPER_DIR   install folder            (default: %USERPROFILE%\GridKeeper)
#   GRIDKEEPER_AC    Assetto Corsa folder      (default: found through Steam)
#   GRIDKEEPER_YES   set to 1 to accept every default without questions
#   GRIDKEEPER_SKIP  any of: shortcuts, tailscale, firewall, launch   (comma separated)
#
# Running it again on an existing install upgrades the app and keeps your settings.
# Nothing from Kunos is downloaded or bundled: the dedicated server program is copied
# from your own Assetto Corsa install.

$ErrorActionPreference = 'Stop'
$Repo = 'T3R4Bit/gridkeeper'
$Branch = 'main'
$Unattended = ($env:GRIDKEEPER_YES -eq '1')
$Skip = @("$env:GRIDKEEPER_SKIP".ToLower().Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Ask([string]$q, [string]$default) {
    if ($Unattended) { return $default }
    $a = Read-Host "$q [$default]"
    if ([string]::IsNullOrWhiteSpace($a)) { return $default }
    return $a.Trim().Trim('"')
}
function Confirm([string]$q, [bool]$default = $true) {
    if ($Unattended) { return $default }
    $d = if ($default) { 'Y/n' } else { 'y/N' }
    $a = Read-Host "$q ($d)"
    if ([string]::IsNullOrWhiteSpace($a)) { return $default }
    return ($a.Trim().ToLower() -in 'y', 'yes')
}

try {
    Say ''
    Say '  ============================================' DarkCyan
    Say '   GridKeeper  -  Assetto Corsa server installer' Cyan
    Say '  ============================================' DarkCyan
    Say ''

    # ---- 1. get the app files (local checkout, or download when run through irm | iex)
    $src = $null
    if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'app\scripts\common.ps1'))) {
        $src = $PSScriptRoot
    } else {
        Say "Downloading GridKeeper from github.com/$Repo ..."
        $tmp = Join-Path $env:TEMP ('gridkeeper-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $zip = Join-Path $tmp 'gridkeeper.zip'
        Invoke-WebRequest -Uri "https://github.com/$Repo/archive/refs/heads/$Branch.zip" -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp
        $src = (Get-ChildItem -LiteralPath $tmp -Directory | Select-Object -First 1).FullName
    }
    $app = Join-Path $src 'app'

    # Reuse the app's own helpers (Steam library lookup etc.)
    . (Join-Path $app 'scripts\common.ps1')
    $ErrorActionPreference = 'Stop'

    # ---- 2. find Assetto Corsa
    $ac = if ($env:GRIDKEEPER_AC) { $env:GRIDKEEPER_AC } else { Find-AcPath }
    while (-not $ac -or -not (Test-Path -LiteralPath (Join-Path $ac 'server\acServer.exe'))) {
        if ($Unattended) { throw 'Assetto Corsa (with its server\acServer.exe) was not found. Set GRIDKEEPER_AC to your assettocorsa folder.' }
        Say 'Could not find Assetto Corsa automatically.' Yellow
        $ac = (Read-Host 'Paste the path to your "assettocorsa" folder (the one with server\acServer.exe)').Trim().Trim('"')
    }
    Say "Assetto Corsa:  $ac" Green

    # ---- 3. install folder
    $defaultDir = if ($env:GRIDKEEPER_DIR) { $env:GRIDKEEPER_DIR } else { Join-Path $env:USERPROFILE 'GridKeeper' }
    $dir = Ask 'Install GridKeeper to' $defaultDir
    $upgrade = Test-Path -LiteralPath (Join-Path $dir 'settings.json')
    if ($upgrade) { Say "Existing install found - upgrading it and keeping your settings." Yellow }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    # ---- 4. copy the app
    Say 'Copying GridKeeper...'
    Copy-Item -Path (Join-Path $app '*') -Destination $dir -Recurse -Force

    # ---- 5. dedicated server files from the user's own AC install
    $srv = Join-Path $dir 'server'
    foreach ($d in 'cfg', 'content\cars', 'content\tracks', 'logs\session', 'logs\error', 'results') {
        New-Item -ItemType Directory -Force -Path (Join-Path $srv $d) | Out-Null
    }
    Say 'Copying the dedicated server program from your Assetto Corsa install...'
    Copy-Item -LiteralPath (Join-Path $ac 'server\acServer.exe') -Destination $srv -Force
    Copy-Item -LiteralPath (Join-Path $ac 'server\system') -Destination $srv -Recurse -Force
    if (-not (Test-Path -LiteralPath (Join-Path $srv 'blacklist.txt'))) { New-Item -ItemType File -Path (Join-Path $srv 'blacklist.txt') | Out-Null }

    # ---- 6. settings (created on first install, acPath kept up to date on upgrades)
    $common = Join-Path $dir 'scripts\common.ps1'
    $cmd = ". '$($common -replace "'", "''")'; `$s = Get-Settings; `$s.acPath = '$($ac -replace "'", "''")'; Save-Settings `$s"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $cmd | Out-Null

    # ---- GridKeeper.exe: a tiny launcher with the logo, compiled here from launcher\GridKeeper.cs
    $exe = Join-Path $dir 'GridKeeper.exe'
    try { & (Join-Path $dir 'launcher\build.ps1') } catch { Say "Could not build GridKeeper.exe ($($_.Exception.Message)). GridKeeper.bat works the same." Yellow }

    # ---- in-game leaderboard app: into this PC's game, plus a zip to send to friends
    $cmd = ". '$($common -replace "'", "''")'; [void](Export-LeaderboardApp); [void](Install-LeaderboardApp '$($ac -replace "'", "''")')"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $cmd
    if ($LASTEXITCODE -ne 0) { Say 'Could not set up the in-game leaderboard app. Everything else works without it.' Yellow }

    # ---- 7. shortcuts (Desktop + Start menu) with the GridKeeper icon
    $panel = Join-Path $dir 'scripts\panel.ps1'
    $icon = Join-Path $dir 'branding\gridkeeper.ico'
    if ($Skip -notcontains 'shortcuts') {
    $sh = New-Object -ComObject WScript.Shell
    $places = @([Environment]::GetFolderPath('Desktop'), (Join-Path ([Environment]::GetFolderPath('Programs')) 'GridKeeper'))
    foreach ($p in $places) {
        New-Item -ItemType Directory -Force -Path $p | Out-Null
        $lnk = $sh.CreateShortcut((Join-Path $p 'GridKeeper.lnk'))
        if (Test-Path -LiteralPath $exe) {
            $lnk.TargetPath = $exe; $lnk.Arguments = ''
        } else {
            $lnk.TargetPath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
            $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$panel`""
        }
        $lnk.WorkingDirectory = $dir
        $lnk.IconLocation = "$icon,0"
        $lnk.WindowStyle = 7
        $lnk.Description = 'GridKeeper - Assetto Corsa server panel'
        $lnk.Save()
    }
    Say 'Shortcuts added to your Desktop and Start menu.' Green
    }

    # ---- 8. Tailscale
    if ($Skip -contains 'tailscale') { }
    elseif (Get-TailscaleExe) {
        Say 'Tailscale is installed.' Green
    } else {
        Say ''
        Say 'Tailscale is not installed. Friends connect to your server through it.' Yellow
        if ((Get-Command winget -ErrorAction SilentlyContinue) -and (Confirm 'Install Tailscale now with winget?' $true)) {
            winget install --id Tailscale.Tailscale -e --accept-package-agreements --accept-source-agreements
            Say 'After it installs, sign in to Tailscale from the system tray.' Yellow
        } else {
            Say 'Get it from https://tailscale.com/download and sign in.'
        }
    }

    # ---- 9. firewall
    Say ''
    if ($Skip -contains 'firewall') { }
    elseif (Confirm 'Open the server ports in Windows Firewall for Tailscale addresses only? (asks for admin)' $true) {
        Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $dir 'scripts\firewall.ps1')`""
    } else {
        Say 'You can do it later from the panel (Getting started tab).'
    }

    Say ''
    Say "Done! GridKeeper is installed in $dir" Green
    Say 'Open it any time from the GridKeeper shortcut on your Desktop.'
    Say ''
    if (($Skip -notcontains 'launch') -and (Confirm 'Open GridKeeper now?' $true)) {
        if (Test-Path -LiteralPath $exe) { Start-Process -FilePath $exe }
        else { Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$panel`"" }
    }
} catch {
    Say ''
    Say "Install failed: $($_.Exception.Message)" Red
}
