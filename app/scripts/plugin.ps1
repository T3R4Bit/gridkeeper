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
$KICK_USER = 206; $NEXT_SESSION = 207; $RESTART_SESSION = 208
$PANEL_COMMAND = 250   # not part of the AC protocol: sent by the local control panel (localhost only)

$SessionTypeNames = @{ 0 = 'Booking'; 1 = 'Practice'; 2 = 'Qualify'; 3 = 'Race' }
# Session order written by Write-ServerFiles: 0 = Practice, 1 = Qualify, 2 = Race.
$script:typeToIndex = @{ 1 = 0; 2 = 1; 3 = 2 }

# ---------------------------------------------------------------- state
$script:cars = @{}          # car id -> @{ Name; Guid; Model }
$script:incidents = @{}     # guid -> count (reset every new session)
$script:lastIncident = @{}  # guid -> time of last counted contact/wall hit
$script:best = @{}          # guid -> @{ Name; Ms; Model }  (hotlap leaderboard)
$script:hotlap = $false
$script:curIndex = -1
$script:curType = -1
$script:curName = ''
$script:sessionCount = 3
$script:pending = New-Object System.Collections.ArrayList
$script:limit = [int]$s.raceIncidentLimit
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
        [ordered]@{ car = [int]$id; name = $c.Name; model = $c.Model; incidents = [int]$script:incidents[$c.Guid]; best = $(if ($b) { Format-Lap $b.Ms } else { '' }) }
    })
    $st = [ordered]@{
        updated = (Get-Date).ToString('o'); sessionIndex = $script:curIndex; sessionType = $script:curType
        sessionName = $script:curName; hotlap = $script:hotlap; limit = $script:limit; players = $players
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

function Test-Debounced([int]$CarId) {
    # One contact usually produces a burst of collision events; count it once.
    $c = $script:cars[$CarId]; if (-not $c) { return $false }
    $now = Get-Date
    $last = $script:lastIncident[$c.Guid]
    if ($last -and ($now - $last).TotalSeconds -lt 3) { return $false }
    $script:lastIncident[$c.Guid] = $now
    return $true
}

# ---------------------------------------------------------------- session switching
function Switch-To([int]$Type, [int]$ByCar) {
    $target = $script:typeToIndex[$Type]
    $name = $SessionTypeNames[$Type]
    if ($null -eq $target) { Send-Chat $ByCar "No $name session on this server."; return }
    if ($script:curIndex -lt 0) { Send-Chat $ByCar 'Still reading the session list, try again in a second.'; Request-SessionInfo -1; return }
    $steps = ($target - $script:curIndex + $script:sessionCount) % $script:sessionCount
    if ($steps -eq 0) { Send-Chat $ByCar "Already in $name. Use !restart to restart it."; return }
    Send-All "Admin $(Get-CarName $ByCar): switching to $name..."
    for ($i = 0; $i -lt $steps; $i++) { Add-Pending (1 + 3 * $i) 'next' $null }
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
    $adminCmds = '!practice', '!hotlap', '!qual', '!qualify', '!race', '!restart', '!next', '!limit', '!kick'
    if (($adminCmds -contains $cmd) -and -not (Test-Admin $CarId)) {
        Send-Chat $CarId 'That command is for server admins only.'; return
    }
    Write-Log "cmd from $(Get-CarName $CarId): $Text"
    switch ($cmd) {
        '!help' {
            Send-Chat $CarId 'Commands: !incidents  !top  !help'
            if (Test-Admin $CarId) {
                Send-Chat $CarId 'Admin: !practice  !hotlap  !qual  !race  !restart  !next'
                Send-Chat $CarId "Admin: !limit <n>  (race incident limit, 0 = off; now $($script:limit))"
                Send-Chat $CarId 'Admin: !kick <name>'
            }
        }
        '!incidents' {
            $c = $script:cars[$CarId]
            $n = if ($c) { [int]$script:incidents[$c.Guid] } else { 0 }
            if ($script:limit -gt 0) { Send-Chat $CarId "Your race incidents: $n/$($script:limit)" }
            else { Send-Chat $CarId 'The race incident limit is off.' }
        }
        '!top' { Show-Top $CarId }
        '!practice' { $script:hotlap = $false; if ($script:curType -eq 1) { Send-All 'Hotlap mode off: normal practice.' } else { Switch-To 1 $CarId } }
        '!hotlap' {
            $script:hotlap = $true; $script:best = @{}
            if ($script:curType -eq 1) { Send-All 'HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.' }
            else { Switch-To 1 $CarId }
        }
        { $_ -in '!qual', '!qualify' } { $script:hotlap = $false; Switch-To 2 $CarId }
        '!race' { $script:hotlap = $false; Switch-To 3 $CarId }
        '!restart' { Send-All "Admin $(Get-CarName $CarId): restarting this session..."; Add-Pending 1 'restart' $null }
        '!next' { Send-All "Admin $(Get-CarName $CarId): skipping to the next session..."; Add-Pending 1 'next' $null }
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
            if ($count -gt 0) { $script:sessionCount = $count }
            $script:typeToIndex[$stype] = $idx
            if ($idx -eq $curIdx) { $script:curIndex = $idx; $script:curType = $stype; $script:curName = $name }
            if ($type -eq $NEW_SESSION) {
                Write-Log "new session: $idx $name (type $stype)"
                $script:incidents = @{}; $script:lastIncident = @{}
                if ($stype -eq 3 -and $script:limit -gt 0) {
                    Add-Pending 5 'say' "RACE: incident limit is $($script:limit) (car contact, wall hits, track cuts). Reach it and you are out. !incidents shows yours."
                } elseif ($stype -eq 1 -and $script:hotlap) {
                    Add-Pending 5 'say' 'HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.'
                }
            }
        }
        $NEW_CONNECTION {
            $c = Read-Connection $br
            $script:cars[$c.Id] = $c
            Write-Log "connect: car $($c.Id) $($c.Name) $($c.Guid)"
        }
        $CONNECTION_CLOSED {
            $c = Read-Connection $br
            $script:cars.Remove($c.Id)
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
            Send-Chat $id 'Welcome! Type !help for server commands.'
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
            if ($cuts -gt 0) {
                if ($script:curType -eq 3) { Add-Incident $id "$cuts track cut(s)" $cuts }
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
            if (-not (Test-Debounced $id)) { return }
            if ($ev -eq $CE_COLLISION_WITH_CAR) { Add-Incident $id "contact with $(Get-CarName $other)" }
            else { Add-Incident $id 'hit a wall/barrier' }
        }
        $PANEL_COMMAND {
            $txt = (Read-StrW $br).Trim()
            if (-not $txt) { return }
            if ($txt.StartsWith('!')) { Invoke-ChatCommand -1 $txt }
            else { Send-All "[Host] $txt" }
        }
        $ERROR_MSG { Write-Log "server error: $(Read-StrW $br)" }
        $END_SESSION { Write-Log 'session ended' }
    }
}

# ---------------------------------------------------------------- main loop
Write-Log "plugin started (listen $($s.pluginPort), server $($s.pluginServerPort), limit $($script:limit), admins $($script:admins.Count))"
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
    if (-not $lastState -or ($now - $lastState).TotalSeconds -ge 2) { $lastState = $now; Write-State }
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
