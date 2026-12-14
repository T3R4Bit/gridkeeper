. "$PSScriptRoot\common.ps1"

try {
    $s = Get-Settings
    Write-Host ''
    Write-Host '=== Starting Assetto Corsa server ===' -ForegroundColor Cyan

    $ip = Get-JoinAddress $s
    if ($s.publicAddress) {
        $svc = Get-Service playitd -ErrorAction SilentlyContinue
        if (-not $svc -or $svc.Status -ne 'Running') {
            Write-Host 'WARNING: the playit.gg service is not running, so friends will not be able to reach the server.' -ForegroundColor Yellow
        }
    } elseif (-not $ip) {
        Write-Host 'WARNING: Tailscale is not connected on this PC, so friends will not be able to reach the server.' -ForegroundColor Yellow
        Write-Host '         Open Tailscale from the system tray and log in, then try again.' -ForegroundColor Yellow
    }

    # Re-apply settings so the server always matches settings.json and the game install.
    $r = Invoke-ApplySettings $s
    $res = Start-AcServer $s
    if (-not $res.Ok) {
        Write-Host $res.Message -ForegroundColor Red
        exit 1
    }
    Write-Host $res.Message -ForegroundColor Green
    if ($res.Log) { Write-Host "Log: $($res.Log)" -ForegroundColor DarkGray }

    $trackName = $r.Track.Name
    Write-Host ''
    Write-Host "Track : $trackName"
    Write-Host "Cars  : $(($r.Cars | ForEach-Object { $_.Name }) -join ', ')"
    Write-Host "Slots : $($r.Slots)$(if ($r.Capped) { " (limited by the track's pit boxes)" })"
    if ($ip) {
        Write-Host ''
        Write-Host "Friends join in Content Manager:  $($ip):$($s.httpPort)" -ForegroundColor Green
    }
    Write-Host ''
    Write-Host "Instructions for friends are in: $FriendsFile" -ForegroundColor DarkGray
    Write-Host 'The server keeps running in the background after you close this window.' -ForegroundColor DarkGray
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
