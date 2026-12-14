# One console for the server: shows status, then start / stop / restart from the same window.
# Launched by "GridKeeper.bat <option>".  Pass -Action start|stop|restart|status to skip the menu.
param([string]$Action = '', [string]$Path = '')

. "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Continue'

function Show-Status {
    Clear-Host
    Write-Host '============================================' -ForegroundColor DarkCyan
    Write-Host '   GRIDKEEPER  -  AC server control' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor DarkCyan
    & "$PSScriptRoot\status.ps1"
}

function Invoke-Start { & "$PSScriptRoot\start.ps1" }
function Invoke-Stop { Write-Host ''; Write-Host (Stop-AcServer) -ForegroundColor Green }

function Get-PlayerCount {
    $st = Get-PluginState
    if ($st) { return @($st.players | Where-Object { $_ }).Count }
    return 0
}

function Confirm-Drop([string]$What) {
    $n = Get-PlayerCount
    if ($n -le 0) { return $true }
    Write-Host ''
    Write-Host "$n player(s) are connected. $What anyway? (y/n) " -ForegroundColor Yellow -NoNewline
    $k = [Console]::ReadKey($true).KeyChar
    Write-Host $k
    return ($k -eq 'y' -or $k -eq 'Y')
}

switch ($Action.ToLower()) {
    'start'   { Invoke-Start; return }
    'stop'    { Invoke-Stop; return }
    'restart' { Invoke-Stop; Invoke-Start; return }
    'status'  { & "$PSScriptRoot\status.ps1"; return }
    'copy'    { $cur = Get-Settings; $a = Get-JoinAddress $cur; if ($a) { Set-Clipboard -Value "$($a):$($cur.httpPort)"; Write-Host "Copied: $($a):$($cur.httpPort)" } else { Write-Host 'Tailscale is not connected.' }; return }
    'export-linux' {
        $out = if ($Path) { $Path } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'gridkeeper-linux-pack.tar.gz' }
        Write-Host 'Building the Linux pack (all usable cars and tracks)... this takes a minute.'
        $r = Export-LinuxPack (Get-Settings) $out
        Write-Host ("Done: {0}  ({1} MB, {2} track layouts, {3} cars)" -f $r.File, $r.SizeMB, $r.Tracks, $r.Cars) -ForegroundColor Green
        Write-Host 'Copy it to the Linux machine and run:  ./install.sh gridkeeper-linux-pack.tar.gz'
        return
    }
    'invite'  { Set-Clipboard -Value (Get-InviteText (Get-Settings)); Write-Host 'Invite message copied to the clipboard.'; return }
    { $_ -in '', 'console', 'menu' } { }   # fall through to the menu below
    default {
        Write-Host "Unknown option '$Action'. Use: start, stop, restart, status, copy, invite, export-linux [file], console (or no option to open the GridKeeper panel)." -ForegroundColor Yellow
        return
    }
}

while ($true) {
    Show-Status
    $running = @(Get-ServerProcess).Count -gt 0
    Write-Host ''
    Write-Host '--------------------------------------------' -ForegroundColor DarkCyan
    if ($running) {
        Write-Host ' [S] Stop server    [R] Restart server' -ForegroundColor White
    } else {
        Write-Host ' [S] Start server' -ForegroundColor White
    }
    Write-Host ' [C] Copy join address   [I] Copy invite message' -ForegroundColor White
    Write-Host ' [U] Update status  [P] Open panel  [Q] Quit' -ForegroundColor White
    Write-Host '--------------------------------------------' -ForegroundColor DarkCyan
    Write-Host ' Choice: ' -NoNewline
    $key = ([string][Console]::ReadKey($true).KeyChar).ToLower()
    Write-Host $key

    switch ($key) {
        's' {
            if ($running) { if (Confirm-Drop 'Stop') { Invoke-Stop } }
            else { Invoke-Start }
            Write-Host ''; Write-Host 'Press any key to go back to the status screen...' -ForegroundColor DarkGray
            [void][Console]::ReadKey($true)
        }
        'r' {
            if ($running -and (Confirm-Drop 'Restart')) {
                Invoke-Stop; Invoke-Start
                Write-Host ''; Write-Host 'Press any key to go back to the status screen...' -ForegroundColor DarkGray
                [void][Console]::ReadKey($true)
            }
        }
        'p' {
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$PSScriptRoot\panel.ps1`"")
        }
        'c' {
            $cur = Get-Settings; $a = Get-JoinAddress $cur
            if ($a) { Set-Clipboard -Value "$($a):$($cur.httpPort)"; Write-Host "Copied: $($a):$($cur.httpPort)" -ForegroundColor Green }
            else { Write-Host 'Tailscale is not connected, nothing to copy.' -ForegroundColor Yellow }
            Start-Sleep -Milliseconds 1200
        }
        'i' {
            Set-Clipboard -Value (Get-InviteText (Get-Settings))
            Write-Host 'Invite message copied - paste it to your friend.' -ForegroundColor Green
            Start-Sleep -Milliseconds 1200
        }
        'q' { return }
        default { }   # U or anything else: refresh
    }
}
