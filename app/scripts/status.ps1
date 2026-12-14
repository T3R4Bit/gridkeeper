. "$PSScriptRoot\common.ps1"

try {
    $s = Get-Settings
    $procs = Get-ServerProcess
    $ip = Get-TailscaleIp
    Write-Host ''
    if ($procs.Count -eq 0) {
        Write-Host 'Server: STOPPED' -ForegroundColor Yellow
    } else {
        $p = $procs[0]
        $up = (Get-Date) - $p.StartTime
        Write-Host ("Server: RUNNING  (PID {0}, up {1:%d}d {1:hh}h {1:mm}m)" -f $p.Id, $up) -ForegroundColor Green
        $info = Get-ServerInfo $s
        if ($info) {
            Write-Host "Name   : $($info.name)"
            $t = $info.track
            Write-Host "Track  : $t"
            Write-Host "Cars   : $(@($info.cars) -join ', ')"
            Write-Host "Players: $($info.clients) / $($info.maxclients)"
            $players = Get-ServerPlayers $s
            foreach ($pl in @($players)) { if ($pl) { Write-Host "   - $($pl.DriverName)  ($($pl.Model))" } }
        } else {
            Write-Host "(web port $($s.httpPort) is not answering)" -ForegroundColor Yellow
        }
    }
    Write-Host ''
    if ($ip) { Write-Host "Tailscale: connected, friends use $($ip):$($s.httpPort)" -ForegroundColor Green }
    else { Write-Host 'Tailscale: NOT connected on this PC' -ForegroundColor Yellow }

    $cur = Join-Path $ServerDir 'logs\current.txt'
    if (Test-Path -LiteralPath $cur) {
        $log = ([IO.File]::ReadAllText($cur)).Trim()
        if (Test-Path -LiteralPath $log) {
            Write-Host ''
            Write-Host "--- last lines of $log" -ForegroundColor DarkGray
            Get-Content -LiteralPath $log -Tail 15 | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray }
        }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
