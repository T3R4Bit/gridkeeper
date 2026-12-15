# Chat-command + race-incident plugin for the Kunos acServer (UDP plugin protocol).
# Started automatically by Start-AcServer and exits when the server process exits.
# Listens on 127.0.0.1:<pluginPort>, sends commands to 127.0.0.1:<pluginServerPort>.
param([int]$ServerPid = 0)

. "$PSScriptRoot\common.ps1"
$s = Get-Settings
$LogPath = Join-Path $ServerDir 'logs\plugin.log'
$StatePath = Join-Path $ServerDir 'logs\plugin_state.json'
[IO.File]::WriteAllText($LogPath, '', $Utf8NoBom)

function Write-Log([string]$m) {
    try { [IO.File]::AppendAllText($LogPath, ('{0:HH:mm:ss} {1}' -f (Get-Date), $m) + "`r`n", $Utf8NoBom) } catch { }
}

# ---------------------------------------------------------------- protocol ids
$NEW_SESSION = 50; $NEW_CONNECTION = 51; $CONNECTION_CLOSED = 52; $CAR_INFO = 54
$END_SESSION = 55; $CHAT = 57; $CLIENT_LOADED = 58; $SESSION_INFO = 59; $ERROR_MSG = 60
$LAP_COMPLETED = 73; $CLIENT_EVENT = 130
$CE_COLLISION_WITH_CAR = 10; $CE_COLLISION_WITH_ENV = 11
$GET_CAR_INFO = 201; $SEND_CHAT = 202; $BROADCAST_CHAT = 203; $GET_SESSION_INFO = 204
$REALTIME_POS = 200; $CAR_UPDATE = 53; $KICK_USER = 206; $NEXT_SESSION = 207; $RESTART_SESSION = 208
$PANEL_COMMAND = 250   # not part of the AC protocol: sent by the local control panel (localhost only)

$SessionTypeNames = @{ 0 = 'Booking'; 1 = 'Practice'; 2 = 'Qualify'; 3 = 'Race' }
# Session order written by Write-ServerFiles: 0 = Practice, 1 = Qualify, 2 = Race.
$script:typeToIndex = @{ 1 = 0; 2 = 1; 3 = 2 }

# ---------------------------------------------------------------- state
$script:cars = @{}          # car id -> @{ Name; Guid; Model }
$script:incidents = @{}     # guid -> count (reset every new session)
$script:lastIncident = @{}  # guid -> time of last counted contact/wall hit
$script:best = @{}          # guid -> @{ Name; Ms; Model }  (hotlap leaderboard)
$script:mode = [string]$s.mode
$script:hotlap = ($script:mode -eq 'Hotlap')
# Session type to stay in (1 practice, 2 qualifying, 0 = follow the normal order).
$script:homeType = switch ($script:mode) { 'Free roam' { 1 } 'Practice' { 1 } 'Hotlap' { 1 } 'Qualifying' { 2 } default { 0 } }
$script:switchUntil = [datetime]::MinValue
$script:autoRace = ($script:mode -eq 'Race')          # Race: warm-up countdown, then race
$script:raceAt = $null
$script:raceWarned = $false
$script:raceHadCars = $false
$RaceWarmupSeconds = 60 * [Math]::Max(1, [int]$s.practiceMinutes)
$script:curIndex = -1
$script:curType = -1
$script:curName = ''
$script:sessionCount = 3
$script:pending = New-Object System.Collections.ArrayList
$script:limit = [int]$s.raceIncidentLimit
$script:penOn = [bool]$s.penaltyLaps
$script:race = @{}          # guid -> @{ Name; Laps; Pen; LastAt }  (kept if someone reconnects)
$script:raceDone = $false
# Forced break: a driver parks, types !break and stays stopped for breakMinutes.
$script:breakLen = 60 * [int]$s.breakMinutes
$script:breakFrom = 60 * [int]$s.breakFirst                                                       # earliest start
$script:breakTo = 60 * ([int]$s.raceMinutes - [int]$s.breakLast - [int]$s.breakMinutes)           # latest start
$script:breakOn = $script:penOn -and $script:breakLen -gt 0 -and [int]$s.raceMinutes -gt 0 -and $script:breakTo -ge $script:breakFrom
$script:raceStart = $null
$script:breakStage = 0      # 0 = not open yet, 1 = open, 2 = last call sent, 3 = closed
$script:speeds = @{}        # car id -> km/h
# In-game leaderboard app: it types !board once, then gets short data messages that it hides from chat.
$script:boardSubs = @{}     # car id -> $true
$script:boardSeq = 0
$script:boardSig = ''
$script:boardAt = [datetime]::MinValue
$script:admins = @($s.adminGuids | ForEach-Object { [string]$_ })

# ---------------------------------------------------------------- sending
$script:udp = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, [int]$s.pluginPort)))
$script:udp.Client.ReceiveTimeout = 250
try { [void]$script:udp.Client.IOControl(-1744830452, [byte[]](0, 0, 0, 0), $null) } catch { }  # ignore ICMP "port unreachable" resets
$script:serverEp = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, [int]$s.pluginServerPort)

function New-Packet([int]$Id) { $l = New-Object 'System.Collections.Generic.List[byte]'; $l.Add([byte]$Id); return , $l }
function Add-StringW($l, [string]$t) {
    $b = [Text.Encoding]::UTF32.GetBytes($t)
    if ($b.Length -gt 255 * 4) { $b = $b[0..(255 * 4 - 1)] }
    $l.Add([byte]($b.Length / 4)); $l.AddRange([byte[]]$b)
}
function Send-Packet($l) { $a = $l.ToArray(); [void]$script:udp.Send($a, $a.Length, $script:serverEp) }

function Send-Chat([int]$CarId, [string]$Msg) {
    if ($CarId -lt 0) { Write-Log "reply to host: $Msg"; return }   # command came from the control panel
    $p = New-Packet $SEND_CHAT; $p.Add([byte]$CarId); Add-StringW $p $Msg; Send-Packet $p
}
function Send-All([string]$Msg) { $p = New-Packet $BROADCAST_CHAT; Add-StringW $p $Msg; Send-Packet $p; Write-Log "say: $Msg" }
function Send-Kick([int]$CarId) { $p = New-Packet $KICK_USER; $p.Add([byte]$CarId); Send-Packet $p }
function Send-Simple([int]$Id) { Send-Packet (New-Packet $Id) }
function Request-SessionInfo([int]$Index) { $p = New-Packet $GET_SESSION_INFO; $p.AddRange([BitConverter]::GetBytes([int16]$Index)); Send-Packet $p }
function Request-CarInfo([int]$CarId) { $p = New-Packet $GET_CAR_INFO; $p.Add([byte]$CarId); Send-Packet $p }

function Add-Pending([double]$Seconds, [string]$Kind, $Arg) {
    [void]$script:pending.Add(@{ At = (Get-Date).AddSeconds($Seconds); Kind = $Kind; Arg = $Arg })
}

# ---------------------------------------------------------------- reading
function Read-Str($br) { $n = $br.ReadByte(); return [Text.Encoding]::UTF8.GetString($br.ReadBytes($n)) }
function Read-StrW($br) { $n = $br.ReadByte(); return [Text.Encoding]::UTF32.GetString($br.ReadBytes($n * 4)) }

function Format-Lap([long]$Ms) { $t = [TimeSpan]::FromMilliseconds($Ms); return ('{0}:{1:00}.{2:000}' -f [int][Math]::Floor($t.TotalMinutes), $t.Seconds, $t.Milliseconds) }
function Get-CarName([int]$CarId) { if ($CarId -lt 0) { return 'Host' }; $c = $script:cars[$CarId]; if ($c -and $c.Name) { return $c.Name }; return "car $CarId" }
function Test-Admin([int]$CarId) { if ($CarId -lt 0) { return $true }; $c = $script:cars[$CarId]; return ($c -and $c.Guid -and ($script:admins -contains $c.Guid)) }

function Write-State {
    # Snapshot for the control panel (players, incidents, session).
    $players = @(foreach ($id in @($script:cars.Keys | Sort-Object)) {
        $c = $script:cars[$id]
        $b = $script:best[$c.Guid]
        [ordered]@{ car = [int]$id; name = $c.Name; model = $c.Model; incidents = [int]$script:incidents[$c.Guid]; laps = [int]$script:race[$c.Guid].Laps; penalty = [int]$script:race[$c.Guid].Pen; break = (Get-BreakText $script:race[$c.Guid]); best = $(if ($b) { Format-Lap $b.Ms } else { '' }) }
    })
    $st = [ordered]@{
        updated = (Get-Date).ToString('o'); sessionIndex = $script:curIndex; sessionType = $script:curType
        sessionName = $script:curName; hotlap = $script:hotlap; limit = $script:limit; penalties = $script:penOn; players = $players
    }
    try { [IO.File]::WriteAllText($StatePath, (ConvertTo-Json $st -Depth 4), $Utf8NoBom) } catch { }
}

# ---------------------------------------------------------------- incidents (race only)
function Add-Incident([int]$CarId, [string]$Why, [int]$Points = 1) {
    if ($script:curType -ne 3 -or $script:limit -le 0) { return }
    $c = $script:cars[$CarId]
    if (-not $c -or -not $c.Guid) { return }
    $g = $c.Guid
    $n = [int]$script:incidents[$g] + $Points
    $script:incidents[$g] = $n
    Write-Log "incident: $($c.Name) $Why -> $n/$($script:limit)"
    if ($n -ge $script:limit) {
        Send-All "$($c.Name) hit the incident limit ($n/$($script:limit)) and is out of the race."
        Add-Pending 2 'kick' $CarId
    } else {
        Send-Chat $CarId "Incident $n/$($script:limit): $Why"
        if ($n -eq $script:limit - 1) { Send-Chat $CarId 'WARNING: one more incident and you are out of the race.' }
    }
}

function Test-Debounced([int]$CarId, [string]$Kind = '') {
    # One contact usually produces a burst of collision events; count it once.
    $c = $script:cars[$CarId]; if (-not $c) { return $false }
    $now = Get-Date
    $key = $c.Guid + $Kind
    $last = $script:lastIncident[$key]
    if ($last -and ($now - $last).TotalSeconds -lt 3) { return $false }
    $script:lastIncident[$key] = $now
    return $true
}

# ---------------------------------------------------------------- penalty laps (race only)
# The AC server cannot change the game's own lap count, so the official score is kept here.
function Get-RaceEntry([int]$CarId) {
    $c = $script:cars[$CarId]
    if (-not $c -or -not $c.Guid) { return $null }
    if (-not $script:race.ContainsKey($c.Guid)) {
        $script:race[$c.Guid] = [pscustomobject]@{ Name = $c.Name; Laps = 0; Pen = 0; LastAt = [datetime]::MaxValue; BreakStart = $null; BreakDone = $false; BreakMissed = $false; MovedAt = $null }
    }
    return $script:race[$c.Guid]
}

function Add-Penalty([int]$CarId, [string]$Why, [int]$Laps) {
    if (-not $script:penOn -or $script:curType -ne 3 -or $script:raceDone -or $Laps -le 0) { return }
    $e = Get-RaceEntry $CarId
    if (-not $e -or $e.BreakStart) { return }      # parked on a break: not their fault
    $e.Pen += $Laps
    Send-All "PENALTY: $($e.Name) +$Laps lap(s), $Why. Score $($e.Laps - $e.Pen) ($($e.Laps) driven - $($e.Pen) penalty)"
}

function Get-HitLaps([int]$Base, [double]$Speed) {
    if (-not $s.penBySpeed) { return $Base }
    if ($Speed -ge 80) { return 3 * $Base }
    if ($Speed -ge 40) { return 2 * $Base }
    return $Base
}

# ---------------------------------------------------------------- forced break
function Format-Clock([double]$Sec) { $n = [int][Math]::Max(0, [Math]::Ceiling($Sec)); return ('{0}:{1:00}' -f [int][Math]::Floor($n / 60), ($n % 60)) }

function Get-BreakText($e) {
    if (-not $script:breakOn -or $script:curType -ne 3) { return '' }
    if (-not $e) { return 'not yet' }
    if ($e.BreakDone) { return 'done' }
    if ($e.BreakMissed) { return 'missed' }
    if ($e.BreakStart) { return "$(Format-Clock ($script:breakLen - ((Get-Date) - $e.BreakStart).TotalSeconds)) left" }
    return 'not yet'
}

function Start-Break([int]$CarId) {
    if (-not $script:breakOn) { Send-Chat $CarId 'There is no forced break on this server.'; return }
    if ($script:curType -ne 3 -or $script:raceDone -or -not $script:raceStart) { Send-Chat $CarId 'Breaks only work during the race.'; return }
    $e = Get-RaceEntry $CarId
    if (-not $e) { return }
    $el = ((Get-Date) - $script:raceStart).TotalSeconds
    if ($e.BreakDone) { Send-Chat $CarId 'You already took your break.' }
    elseif ($e.BreakStart) { Send-Chat $CarId "On a break: $(Get-BreakText $e). Stay stopped." }
    elseif ($el -lt $script:breakFrom) { Send-Chat $CarId "Too early. Breaks open in $(Format-Clock ($script:breakFrom - $el))." }
    elseif ($el -gt $script:breakTo) { Send-Chat $CarId 'Too late: the break window is closed.' }
    elseif ([double]$script:speeds[$CarId] -gt 10) { Send-Chat $CarId 'Park in the pits first, then type !break.' }
    else {
        $e.BreakStart = Get-Date; $e.MovedAt = $null
        Send-All "BREAK: $($e.Name) is on a $($script:breakLen / 60) minute break."
        Send-Chat $CarId 'Stay stopped until I tell you to go. Driving off early cancels it.'
    }
}

function Stop-Break($e, [string]$Why) {
    $e.BreakStart = $null; $e.MovedAt = $null
    Send-All "BREAK CANCELLED: $($e.Name) $Why. The full break has to be taken again."
}

function Update-Breaks([datetime]$Now) {
    if (-not $script:breakOn -or $script:curType -ne 3 -or $script:raceDone -or -not $script:raceStart) { return }
    foreach ($e in @($script:race.Values)) {
        if ($e.BreakStart -and ($Now - $e.BreakStart).TotalSeconds -ge $script:breakLen) {
            $e.BreakStart = $null; $e.BreakDone = $true
            Send-All "BREAK DONE: $($e.Name) can go."
        }
    }
    $el = ($Now - $script:raceStart).TotalSeconds
    if ($script:breakStage -eq 0 -and $el -ge $script:breakFrom) {
        $script:breakStage = 1
        Send-All "BREAKS ARE OPEN: park in the pits and type !break. Start it within $(Format-Clock ($script:breakTo - $el)) or get +$($s.breakPenalty) laps."
    }
    if ($script:breakStage -eq 1 -and $el -ge $script:breakTo - 300) {
        $script:breakStage = 2
        $late = @($script:cars.Keys | ForEach-Object { Get-RaceEntry $_ } | Where-Object { $_ -and -not $_.BreakDone -and -not $_.BreakStart } | ForEach-Object { $_.Name })
        if ($late.Count -gt 0 -and $script:breakTo -gt $el) { Send-All "LAST CALL for breaks ($(Format-Clock ($script:breakTo - $el)) left to start): $($late -join ', ')" }
    }
    if ($el -gt $script:breakTo) {
        $script:breakStage = 3
        foreach ($id in @($script:cars.Keys)) { [void](Get-RaceEntry $id) }
        foreach ($e in @($script:race.Values)) {
            if ($e.BreakDone -or $e.BreakStart -or $e.BreakMissed) { continue }
            $e.BreakMissed = $true; $e.Pen += [int]$s.breakPenalty
            Send-All "PENALTY: $($e.Name) +$($s.breakPenalty) lap(s), missed the forced break. Score $($e.Laps - $e.Pen)"
        }
    }
}

function Get-Standings {
    @($script:race.Values | Sort-Object @{ Expression = { $_.Laps - $_.Pen }; Descending = $true }, @{ Expression = { $_.LastAt } })
}

function Show-Standings([int]$CarId) {
    $rows = @(Get-Standings)
    if ($rows.Count -eq 0) { Send-Chat $CarId 'No race laps yet.'; return }
    $i = 0
    foreach ($r in ($rows | Select-Object -First 10)) { $i++; Send-Chat $CarId "$i. $($r.Name)  $($r.Laps - $r.Pen)  ($($r.Laps) driven - $($r.Pen) penalty)" }
}

# ---------------------------------------------------------------- in-game leaderboard app
# ~GK1|H|seq|phase|row count|forced break (0/1)      phase: W = no race, R = racing, F = final result
# ~GK1|R|seq|first row|car,laps,penalty,break,name;...   break: n = not yet, b<sec> = on it, d = done, m = missed
function Get-BoardMessages {
    $phase = if ($script:curType -ne 3) { 'W' } elseif ($script:raceDone) { 'F' } else { 'R' }
    $rows = @()
    if ($phase -ne 'W') {
        $ids = @{}
        foreach ($id in $script:cars.Keys) { $ids[[string]$script:cars[$id].Guid] = [int]$id }
        $list = @(foreach ($g in $script:race.Keys) { $e = $script:race[$g]; [pscustomobject]@{ Id = $(if ($ids.ContainsKey($g)) { $ids[$g] } else { -1 }); Name = $e.Name; Laps = $e.Laps; Pen = $e.Pen; LastAt = $e.LastAt; E = $e } })
        $list += @(foreach ($id in $script:cars.Keys) { $c = $script:cars[$id]; if ($c.Guid -and -not $script:race.ContainsKey($c.Guid)) { [pscustomobject]@{ Id = [int]$id; Name = $c.Name; Laps = 0; Pen = 0; LastAt = [datetime]::MaxValue; E = $null } } })
        $rows = @($list | Sort-Object @{ Expression = { $_.Laps - $_.Pen }; Descending = $true }, @{ Expression = { $_.LastAt } }, @{ Expression = { $_.Id } } | ForEach-Object {
            $b = ''
            if ($script:breakOn) {
                $b = 'n'
                if ($_.E) {
                    if ($_.E.BreakDone) { $b = 'd' } elseif ($_.E.BreakMissed) { $b = 'm' }
                    elseif ($_.E.BreakStart) { $b = "b$([int][Math]::Max(0, $script:breakLen - ((Get-Date) - $_.E.BreakStart).TotalSeconds))" }
                }
            }
            $n = ([string]$_.Name -replace '[,;|~\x00-\x1f]', ' ').Trim()
            if ($n.Length -gt 18) { $n = $n.Substring(0, 18) }
            "$($_.Id),$($_.Laps),$($_.Pen),$b,$n"
        })
    }
    $script:boardSeq = ($script:boardSeq + 1) % 1000
    "~GK1|H|$($script:boardSeq)|$phase|$($rows.Count)|$([int]$script:breakOn)"
    for ($i = 0; $i -lt $rows.Count; $i += 4) {
        "~GK1|R|$($script:boardSeq)|$i|$(@($rows | Select-Object -Skip $i -First 4) -join ';')"
    }
}

function Send-Board([switch]$Force, [int]$Only = -1) {
    if ($script:boardSubs.Count -eq 0) { return }
    $msgs = @(Get-BoardMessages)
    if ($Only -ge 0) { foreach ($m in $msgs) { Send-Chat $Only $m }; return }
    # Only send when something changed (the app counts the break down itself), or every 30 seconds.
    $sig = (@($msgs | ForEach-Object { $_ -replace '^(~GK1\|.)\|\d+', '$1' }) -join "`n") -replace ',b\d+,', ',b,'
    if (-not $Force -and $sig -ceq $script:boardSig -and ((Get-Date) - $script:boardAt).TotalSeconds -lt 30) { return }
    $script:boardSig = $sig; $script:boardAt = Get-Date
    foreach ($id in @($script:boardSubs.Keys)) { foreach ($m in $msgs) { Send-Chat $id $m } }
}

function Complete-Race {
    # Announce and save the official result once, when the race session ends.
    if ($script:raceDone -or $script:curType -ne 3) { return }
    $script:raceDone = $true
    Send-Board -Force
    $rows = @(Get-Standings)
    if (-not $script:penOn -or $rows.Count -eq 0) { return }
    $lines = @(); $i = 0
    foreach ($r in $rows) { $i++; $lines += "$i. $($r.Name)  $($r.Laps - $r.Pen)  ($($r.Laps) driven - $($r.Pen) penalty)" }
    Send-All 'OFFICIAL RESULT, penalty laps included:'
    foreach ($l in ($lines | Select-Object -First 10)) { Send-All $l }
    $dir = Join-Path $ServerDir 'results'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $file = Join-Path $dir ('penalty_results_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date))
    [IO.File]::WriteAllText($file, ((@('GridKeeper official result (laps driven - penalty laps)', '') + $lines) -join "`r`n") + "`r`n", $Utf8NoBom)
    Write-Log "result saved: $file"
}

# ---------------------------------------------------------------- all-time records
# Fastest clean lap per track + layout + car, from any session. Kept in server\records.json, so it survives restarts.
$RecordsPath = Join-Path $ServerDir 'records.json'
$script:records = @{}       # "track|layout|car" -> one entry of records.json
$script:carNames = @{}

function Get-RecordKey([string]$Track, [string]$Layout, [string]$Car) { return "$Track|$Layout|$Car".ToLower() }

function Get-CarTitle([string]$Model) {
    if (-not $script:carNames.ContainsKey($Model)) {
        $i = $null
        try { $i = Get-CarInfo $s.acPath $Model } catch { }
        $script:carNames[$Model] = $(if ($i) { $i.Name } else { $Model })
    }
    return $script:carNames[$Model]
}

function Set-Record([string]$Track, [string]$Layout, [string]$Car, [long]$Ms, [string]$Driver, [string]$Date) {
    # Returns $true when this lap beats the stored one.
    if ($Ms -lt 10000 -or $Ms -gt 3600000 -or -not $Car) { return $false }
    $k = Get-RecordKey $Track $Layout $Car
    if ($script:records[$k] -and $script:records[$k].ms -le $Ms) { return $false }
    $script:records[$k] = [pscustomobject][ordered]@{ track = $Track; layout = $Layout; car = $Car; ms = $Ms; time = (Format-Lap $Ms); driver = $Driver; date = $Date }
    return $true
}

function Save-Records {
    $list = @($script:records.Values | Sort-Object track, layout, car)
    $tmp = "$RecordsPath.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $list -Depth 3), $Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $RecordsPath -Force
}

function Initialize-Records {
    if (Test-Path -LiteralPath $RecordsPath) {
        try {
            $list = ConvertFrom-Json ([IO.File]::ReadAllText($RecordsPath))
            foreach ($r in $list) { if ($r) { [void](Set-Record $r.track $r.layout $r.car $r.ms $r.driver $r.date) } }
            Write-Log "records: $($script:records.Count) loaded"
            return
        } catch {
            Write-Log "records.json could not be read, kept as records.bad.json: $($_.Exception.Message)"
            Move-Item -LiteralPath $RecordsPath -Destination (Join-Path $ServerDir 'records.bad.json') -Force
            $script:records = @{}
        }
    }
    # First run: take the fastest clean laps from the server's saved session results.
    foreach ($f in @(Get-ChildItem -Path (Join-Path $ServerDir 'results\*.json') -ErrorAction SilentlyContinue)) {
        try {
            $j = ConvertFrom-Json ([IO.File]::ReadAllText($f.FullName))
            foreach ($l in $j.Laps) { if ($l -and $l.Cuts -eq 0) { [void](Set-Record $j.TrackName $j.TrackConfig $l.CarModel $l.LapTime $l.DriverName $f.LastWriteTime.ToString('yyyy-MM-dd')) } }
        } catch { Write-Log "records: skipped $($f.Name): $($_.Exception.Message)" }
    }
    Save-Records
    Write-Log "records: $($script:records.Count) found in past results"
}

function Get-CarRecord([int]$CarId) {
    $c = $script:cars[$CarId]
    if (-not $c) { return $null }
    return $script:records[(Get-RecordKey $s.track $s.layout $c.Model)]
}

function Send-Record([int]$CarId) {
    # For the leaderboard app: ~GK1|L|milliseconds (0 = none yet)|driver|car
    $c = $script:cars[$CarId]
    if (-not $c -or -not $script:boardSubs.ContainsKey($CarId)) { return }
    $r = Get-CarRecord $CarId
    $clean = { param($t) $t = ([string]$t -replace '[|~\x00-\x1f]', ' ').Trim(); if ($t.Length -gt 40) { $t.Substring(0, 40) } else { $t } }
    Send-Chat $CarId "~GK1|L|$(if ($r) { $r.ms } else { 0 })|$(if ($r) { & $clean $r.driver })|$(& $clean (Get-CarTitle $c.Model))"
}

function Show-Record([int]$CarId, [switch]$Quiet) {
    $c = $script:cars[$CarId]
    if (-not $c) { if (-not $Quiet) { Send-Chat $CarId 'Records are per car: type !record in the game.' }; return }
    $r = Get-CarRecord $CarId
    if ($r) { Send-Chat $CarId "All-time record, $(Get-CarTitle $c.Model): $(Format-Lap $r.ms) by $($r.driver) ($($r.date))" }
    elseif (-not $Quiet) { Send-Chat $CarId "No clean lap yet in the $(Get-CarTitle $c.Model) on this track." }
}

function Update-Record([int]$CarId, [long]$Ms) {
    $c = $script:cars[$CarId]
    if (-not $c) { return }
    $old = Get-CarRecord $CarId
    if (-not (Set-Record $s.track $s.layout $c.Model $Ms $c.Name (Get-Date).ToString('yyyy-MM-dd'))) { return }
    Save-Records
    Send-All "ALL-TIME RECORD, $(Get-CarTitle $c.Model): $(Format-Lap $Ms) by $($c.Name)$(if ($old) { " (was $(Format-Lap $old.ms) by $($old.driver))" })"
    foreach ($id in @($script:cars.Keys)) { if ($script:cars[$id].Model -eq $c.Model) { Send-Record $id } }
}

# ---------------------------------------------------------------- session switching
function Switch-To([int]$Type, [int]$ByCar) {
    $target = $script:typeToIndex[$Type]
    $name = $SessionTypeNames[$Type]
    if ($null -eq $target) { Send-Chat $ByCar "No $name session on this server."; return }
    if ($script:curIndex -lt 0) { Send-Chat $ByCar 'Still reading the session list, try again in a second.'; Request-SessionInfo -1; return }
    $steps = ($target - $script:curIndex + $script:sessionCount) % $script:sessionCount
    if ($steps -eq 0) { Send-Chat $ByCar "Already in $name. Use !restart to restart it."; return }
    Send-All $(if ($ByCar -lt 0) { "Switching to $name..." } else { "Admin $(Get-CarName $ByCar): switching to $name..." })
    for ($i = 0; $i -lt $steps; $i++) { Add-Pending (1 + 3 * $i) 'next' $null }
    $script:switchUntil = (Get-Date).AddSeconds(3 + 3 * $steps)
}

function Update-StartMode([datetime]$Now) {
    if ($script:curIndex -lt 0) { return }
    if ($Now -lt $script:switchUntil) { return }      # a switch is still going through
    if ($script:homeType -gt 0 -and $script:curType -ne $script:homeType) { Switch-To $script:homeType -1; return }
    if (-not $script:autoRace) { $script:raceAt = $null; return }
    if ($script:curType -eq 3) {
        # Everyone left: go back to the warm-up so people can join again.
        if ($script:cars.Count -gt 0) { $script:raceHadCars = $true }
        elseif ($script:raceHadCars) { $script:raceHadCars = $false; Switch-To 1 -1 }
        return
    }
    if ($script:curType -ne 1 -or $script:cars.Count -eq 0) { $script:raceAt = $null; return }
    if (-not $script:raceAt) {
        $script:raceAt = $Now.AddSeconds($RaceWarmupSeconds); $script:raceWarned = ($RaceWarmupSeconds -le 60)
        Send-All "Warm-up: the race starts in $($RaceWarmupSeconds / 60) minute(s). Admins can type !race to start now."
    } elseif ($Now -ge $script:raceAt) { $script:raceAt = $null; Switch-To 3 -1 }
    elseif (-not $script:raceWarned -and ($script:raceAt - $Now).TotalSeconds -le 60) {
        $script:raceWarned = $true; Send-All 'The race starts in 1 minute.'
    }
}

function Show-Top([int]$CarId) {
    $rows = @($script:best.Values | Sort-Object Ms | Select-Object -First 5)
    if ($rows.Count -eq 0) { Send-Chat $CarId 'No clean laps yet.'; return }
    $i = 0
    foreach ($r in $rows) { $i++; Send-Chat $CarId ("{0}. {1}  {2}" -f $i, (Format-Lap $r.Ms), $r.Name) }
}

function Invoke-ChatCommand([int]$CarId, [string]$Text) {
    $parts = @($Text.Trim().Split(' ', [StringSplitOptions]::RemoveEmptyEntries))
    $cmd = $parts[0].ToLower()
    $arg = if ($parts.Count -gt 1) { $parts[1] } else { '' }
    $adminCmds = '!practice', '!hotlap', '!qual', '!qualify', '!race', '!restart', '!next', '!limit', '!kick', '!penalty'
    if (($adminCmds -contains $cmd) -and -not (Test-Admin $CarId)) {
        Send-Chat $CarId 'That command is for server admins only.'; return
    }
    Write-Log "cmd from $(Get-CarName $CarId): $Text"
    if ($cmd -eq '!board') { if ($CarId -ge 0) { $script:boardSubs[$CarId] = $true; Send-Record $CarId; Send-Board -Only $CarId }; return }
    switch ($cmd) {
        '!help' {
            Send-Chat $CarId 'Commands: !incidents  !top  !record  !standings  !break  !help'
            if (Test-Admin $CarId) {
                Send-Chat $CarId 'Admin: !practice  !hotlap  !qual  !race  !restart  !next'
                Send-Chat $CarId "Admin: !limit <n>  (race incident limit, 0 = off; now $($script:limit))"
                Send-Chat $CarId 'Admin: !kick <name>   !penalty <name> <laps>  (use -1 to take a lap back)'
            }
        }
        '!incidents' {
            $c = $script:cars[$CarId]
            $n = if ($c) { [int]$script:incidents[$c.Guid] } else { 0 }
            if ($script:limit -gt 0) { Send-Chat $CarId "Your race incidents: $n/$($script:limit)" }
            else { Send-Chat $CarId 'The race incident limit is off.' }
        }
        '!top' { Show-Top $CarId }
        '!record' { Show-Record $CarId }
        { $_ -in '!standings', '!laps' } { Show-Standings $CarId }
        '!break' { Start-Break $CarId }
        '!penalty' {
            # !penalty <name> <laps>   (negative gives laps back; works for people who dropped out)
            $n = 0
            if ($parts.Count -lt 3 -or -not [int]::TryParse($parts[-1], [ref]$n) -or $n -eq 0) { Send-Chat $CarId 'Usage: !penalty <name> <laps>   e.g. !penalty Sam 1  or  !penalty Sam -1'; return }
            if ($script:curType -ne 3 -or $script:raceDone) { Send-Chat $CarId 'Penalty laps only work during a race.'; return }
            $q = $parts[1..($parts.Count - 2)] -join ' '
            foreach ($id in @($script:cars.Keys)) { [void](Get-RaceEntry $id) }
            if ($q -match '^#(\d+)$') { $hits = @(Get-RaceEntry ([int]$Matches[1]) | Where-Object { $_ }) }
            else { $hits = @($script:race.Values | Where-Object { $_.Name -like "*$q*" }) }
            if ($hits.Count -ne 1) { Send-Chat $CarId "!penalty: $($hits.Count) players match '$q'. Be more specific."; return }
            $e = $hits[0]; $e.Pen = [Math]::Max(0, $e.Pen + $n)
            Send-All "$($e.Name): penalty laps now $($e.Pen), set by $(Get-CarName $CarId). Score $($e.Laps - $e.Pen)"
        }
        '!practice' { $script:hotlap = $false; $script:autoRace = $false; $script:homeType = 1; if ($script:curType -eq 1) { Send-All 'Hotlap mode off: normal practice.' } else { Switch-To 1 $CarId } }
        '!hotlap' {
            $script:hotlap = $true; $script:autoRace = $false; $script:homeType = 1; $script:best = @{}
            if ($script:curType -eq 1) { Send-All 'HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.' }
            else { Switch-To 1 $CarId }
        }
        { $_ -in '!qual', '!qualify' } { $script:hotlap = $false; $script:autoRace = $false; $script:homeType = 2; Switch-To 2 $CarId }
        '!race' { $script:hotlap = $false; $script:autoRace = ($script:mode -eq 'Race'); $script:homeType = 0; Switch-To 3 $CarId }
        '!restart' { Send-All "Admin $(Get-CarName $CarId): restarting this session..."; Add-Pending 1 'restart' $null }
        '!next' { $script:homeType = 0; $script:autoRace = $false; Send-All "Admin $(Get-CarName $CarId): skipping to the next session..."; Add-Pending 1 'next' $null }
        '!limit' {
            $n = 0
            if (-not [int]::TryParse($arg, [ref]$n) -or $n -lt 0) { Send-Chat $CarId "Usage: !limit <number>  (0 = off). Now: $($script:limit)"; return }
            $script:limit = $n
            try { $cur = Get-Settings; $cur.raceIncidentLimit = $n; Save-Settings $cur } catch { }
            if ($n -eq 0) { Send-All 'Race incident limit turned OFF.' } else { Send-All "Race incident limit set to $n." }
        }
        '!kick' {
            # !kick <name or part of it>   (the panel sends !kick #<car id>)
            $q = ($parts | Select-Object -Skip 1) -join ' '
            $hits = @()
            if ($q -match '^#(\d+)$') { if ($script:cars.ContainsKey([int]$Matches[1])) { $hits = @([int]$Matches[1]) } }
            elseif ($q) { $hits = @($script:cars.Keys | Where-Object { $script:cars[$_].Name -like "*$q*" }) }
            if ($hits.Count -ne 1) { Send-Chat $CarId "!kick: $($hits.Count) players match '$q'. Be more specific."; return }
            Send-All "$(Get-CarName $hits[0]) was kicked by $(Get-CarName $CarId)."
            Add-Pending 1 'kick' $hits[0]
        }
        default { Send-Chat $CarId "Unknown command $cmd - type !help" }
    }
}

# ---------------------------------------------------------------- incoming packets
function Read-Connection($br) {
    $name = Read-StrW $br; $guid = Read-StrW $br; $id = $br.ReadByte(); $model = Read-Str $br; [void](Read-Str $br)
    return @{ Id = [int]$id; Name = $name; Guid = $guid; Model = $model }
}

function Handle-Packet([byte[]]$Data) {
    $ms = New-Object System.IO.MemoryStream(, $Data)
    $br = New-Object System.IO.BinaryReader($ms)
    $type = [int]$br.ReadByte()
    switch ($type) {
        { $_ -eq $NEW_SESSION -or $_ -eq $SESSION_INFO } {
            [void]$br.ReadByte()                       # protocol version
            $idx = [int]$br.ReadByte(); $curIdx = [int]$br.ReadByte(); $count = [int]$br.ReadByte()
            [void](Read-StrW $br); [void](Read-Str $br); [void](Read-Str $br)   # server name, track, layout
            $name = Read-Str $br; $stype = [int]$br.ReadByte()
            if ($type -eq $NEW_SESSION) { Complete-Race }      # still the old session here
            if ($count -gt 0) { $script:sessionCount = $count }
            $script:typeToIndex[$stype] = $idx
            if ($idx -eq $curIdx) {
                $script:curIndex = $idx; $script:curType = $stype; $script:curName = $name
                if ($stype -eq 3) {
                    [void]$br.ReadBytes(8)                 # time, laps, wait time, temperatures
                    [void](Read-Str $br)                   # weather
                    $script:raceStart = (Get-Date).AddMilliseconds(-$br.ReadInt32())   # negative until the green light
                }
            }
            if ($type -eq $NEW_SESSION) {
                Write-Log "new session: $idx $name (type $stype)"
                $script:incidents = @{}; $script:lastIncident = @{}; $script:raceHadCars = $false
                $script:race = @{}; $script:raceDone = $false; $script:breakStage = 0
                $p = New-Packet $REALTIME_POS
                $p.AddRange([BitConverter]::GetBytes([uint16]$(if ($script:breakOn -and $stype -eq 3) { 1000 } else { 0 }))); Send-Packet $p
                if ($stype -eq 3 -and $script:breakOn) {
                    Add-Pending 8 'say' "FORCED BREAK: $($s.breakMinutes) minutes, you choose when. Start it between minute $($s.breakFirst) and $($script:breakTo / 60): park in the pits and type !break."
                }
                if ($stype -eq 3 -and $script:penOn) {
                    Add-Pending 6 'say' "PENALTY LAPS ON: off track +$($s.penOffTrack), car contact +$($s.penCarHit), wall +$($s.penWallHit)$(if ($s.penBySpeed) { ', x2 or x3 for hard hits' }). Score = laps driven - penalties. !standings shows it."
                }
                if ($stype -eq 3 -and $script:limit -gt 0) {
                    Add-Pending 5 'say' "RACE: incident limit is $($script:limit) (car contact, wall hits, track cuts). Reach it and you are out. !incidents shows yours."
                } elseif ($stype -eq 1 -and $script:hotlap) {
                    Add-Pending 5 'say' 'HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.'
                }
            }
        }
        $NEW_CONNECTION {
            $c = Read-Connection $br
            $script:cars[$c.Id] = $c; $script:boardSubs.Remove($c.Id)
            Write-Log "connect: car $($c.Id) $($c.Name) $($c.Guid)"
        }
        $CONNECTION_CLOSED {
            $c = Read-Connection $br
            $script:cars.Remove($c.Id); $script:speeds.Remove($c.Id); $script:boardSubs.Remove($c.Id)
            Write-Log "disconnect: car $($c.Id) $($c.Name)"
        }
        $CAR_INFO {
            $id = [int]$br.ReadByte(); $connected = $br.ReadByte()
            $model = Read-StrW $br; [void](Read-StrW $br); $name = Read-StrW $br; [void](Read-StrW $br); $guid = Read-StrW $br
            if ($connected) { $script:cars[$id] = @{ Id = $id; Name = $name; Guid = $guid; Model = $model } }
        }
        $CLIENT_LOADED {
            $id = [int]$br.ReadByte()
            $c = $script:cars[$id]
            if (-not $c) { Request-CarInfo $id; return }
            if ($script:curType -eq 3 -and $script:limit -gt 0 -and [int]$script:incidents[$c.Guid] -ge $script:limit) {
                Send-Chat $id 'You already hit the incident limit this race. Wait for the next session.'
                Add-Pending 3 'kick' $id
                return
            }
            Send-Chat $id 'Welcome to GridKeeper! Type !help for server commands.'
            Show-Record $id -Quiet
            if ($script:curType -eq 1 -and $script:hotlap) { Send-Chat $id 'HOTLAP mode: clean laps only. Type !top for the leaderboard.' }
            if ($script:raceAt) { Send-Chat $id "Warm-up: the race starts in about $([int][Math]::Max(0, ($script:raceAt - (Get-Date)).TotalSeconds)) seconds." }
            if ($script:curType -eq 3 -and $script:limit -gt 0) { Send-Chat $id "Race incident limit: $($script:limit)." }
        }
        $CHAT {
            $id = [int]$br.ReadByte(); $msg = Read-StrW $br
            if (-not $msg.StartsWith('!')) { return }
            if (-not $script:cars[$id]) { Request-CarInfo $id; Send-Chat $id 'One sec, the server is still loading your info. Try again.'; return }
            Invoke-ChatCommand $id $msg
        }
        $LAP_COMPLETED {
            $id = [int]$br.ReadByte(); $ms2 = [long]$br.ReadUInt32(); $cuts = [int]$br.ReadByte()
            if ($cuts -eq 0) { try { Update-Record $id $ms2 } catch { Write-Log "record error: $($_.Exception.Message)" } }
            if ($script:curType -eq 3 -and -not $script:raceDone) {
                $e = Get-RaceEntry $id
                if ($e) { $e.Laps++; $e.LastAt = Get-Date; if ($e.BreakStart) { Stop-Break $e 'finished a lap during the break' } }
            }
            if ($cuts -gt 0) {
                if ($script:curType -eq 3) {
                    Add-Incident $id "$cuts track cut(s)" $cuts
                    Add-Penalty $id "off track x$cuts" ($cuts * [int]$s.penOffTrack)
                }
                elseif ($script:curType -eq 1 -and $script:hotlap) { Send-Chat $id "Lap invalid ($cuts cut(s)): $(Format-Lap $ms2)" }
                return
            }
            if ($script:curType -eq 1 -and $script:hotlap -and $ms2 -gt 0) {
                $c = $script:cars[$id]; if (-not $c) { return }
                $prev = $script:best[$c.Guid]
                if (-not $prev -or $ms2 -lt $prev.Ms) {
                    $fastest = @($script:best.Values | Sort-Object Ms | Select-Object -First 1)
                    $script:best[$c.Guid] = [pscustomobject]@{ Name = $c.Name; Ms = $ms2; Model = $c.Model }
                    if ($fastest.Count -eq 0 -or $ms2 -lt $fastest[0].Ms) { Send-All "FASTEST LAP: $($c.Name)  $(Format-Lap $ms2)" }
                    else { Send-Chat $id "New personal best: $(Format-Lap $ms2)" }
                }
            }
        }
        $CLIENT_EVENT {
            $ev = [int]$br.ReadByte(); $id = [int]$br.ReadByte()
            $other = -1
            if ($ev -eq $CE_COLLISION_WITH_CAR) { $other = [int]$br.ReadByte() }
            $speed = $br.ReadSingle()
            if ($script:curType -ne 3 -or $speed -lt 5) { return }
            if ($script:penOn -and $speed -ge [int]$s.penMinSpeed -and (Test-Debounced $id '|pen')) {
                if ($ev -eq $CE_COLLISION_WITH_CAR) { Add-Penalty $id "contact with $(Get-CarName $other) at $([int]$speed) km/h" (Get-HitLaps $s.penCarHit $speed) }
                else { Add-Penalty $id "hit a wall/barrier at $([int]$speed) km/h" (Get-HitLaps $s.penWallHit $speed) }
            }
            if (-not (Test-Debounced $id)) { return }
            if ($ev -eq $CE_COLLISION_WITH_CAR) { Add-Incident $id "contact with $(Get-CarName $other)" }
            else { Add-Incident $id 'hit a wall/barrier' }
        }
        $CAR_UPDATE {
            $id = [int]$br.ReadByte(); [void]$br.ReadBytes(12)
            $vx = $br.ReadSingle(); $vy = $br.ReadSingle(); $vz = $br.ReadSingle()
            $kmh = 3.6 * [Math]::Sqrt($vx * $vx + $vy * $vy + $vz * $vz)
            $script:speeds[$id] = $kmh
            $c = $script:cars[$id]; if (-not $c) { return }
            $e = $script:race[$c.Guid]
            if (-not $e -or -not $e.BreakStart) { return }
            if ($kmh -le 10) { $e.MovedAt = $null }
            elseif (-not $e.MovedAt) { $e.MovedAt = Get-Date; Send-Chat $id "You are on a break ($(Get-BreakText $e)). Stop within 10 seconds or it is cancelled." }
            elseif (((Get-Date) - $e.MovedAt).TotalSeconds -ge 10) { Stop-Break $e 'drove off early' }
        }
        $PANEL_COMMAND {
            $txt = (Read-StrW $br).Trim()
            if (-not $txt) { return }
            if ($txt.StartsWith('!')) { Invoke-ChatCommand -1 $txt }
            else { Send-All "[Host] $txt" }
        }
        $ERROR_MSG { Write-Log "server error: $(Read-StrW $br)" }
        $END_SESSION { Write-Log 'session ended'; Complete-Race }
    }
}

# ---------------------------------------------------------------- main loop
Write-Log "plugin started (listen $($s.pluginPort), server $($s.pluginServerPort), limit $($script:limit), admins $($script:admins.Count), mode $($script:mode))"
try { Initialize-Records } catch { Write-Log "records error: $($_.Exception.Message)" }
Request-SessionInfo -1
for ($i = 0; $i -lt 3; $i++) { Request-SessionInfo $i }
for ($i = 0; $i -lt [int]$s.maxClients; $i++) { Request-CarInfo $i }

$remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
$lastCheck = Get-Date
while ($true) {
    $now = Get-Date
    if ($ServerPid -and ($now - $lastCheck).TotalSeconds -ge 2) {
        $lastCheck = $now
        if (-not (Get-Process -Id $ServerPid -ErrorAction SilentlyContinue)) { Write-Log 'server stopped, plugin exiting'; break }
    }
    if (-not $lastState -or ($now - $lastState).TotalSeconds -ge 2) {
        $lastState = $now; Write-State
        try { Send-Board } catch { Write-Log "leaderboard error: $($_.Exception.Message)" }
    }
    if ($script:breakOn -and (-not $lastBreak -or ($now - $lastBreak).TotalSeconds -ge 1)) {
        $lastBreak = $now
        try { Update-Breaks $now } catch { Write-Log "break error: $($_.Exception.Message)" }
    }
    try { Update-StartMode $now } catch { Write-Log "start mode error: $($_.Exception.Message)" }
    for ($i = $script:pending.Count - 1; $i -ge 0; $i--) {
        $p = $script:pending[$i]
        if ($p.At -le $now) {
            $script:pending.RemoveAt($i)
            try {
                switch ($p.Kind) {
                    'next'    { Send-Simple $NEXT_SESSION }
                    'restart' { Send-Simple $RESTART_SESSION }
                    'kick'    { Send-Kick $p.Arg }
                    'say'     { Send-All $p.Arg }
                }
            } catch { Write-Log "pending error: $($_.Exception.Message)" }
        }
    }
    try { $data = $script:udp.Receive([ref]$remote) } catch { continue }
    try { Handle-Packet $data } catch { Write-Log "packet error (type $($data[0])): $($_.Exception.Message)" }
}
$script:udp.Close()
Remove-Item -LiteralPath $StatePath -ErrorAction SilentlyContinue
