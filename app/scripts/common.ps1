# Shared helpers for the AC server scripts. Dot-source this file.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Stop'

$Root         = Split-Path -Parent $PSScriptRoot
$ServerDir    = Join-Path $Root 'server'
$SettingsPath = Join-Path $Root 'settings.json'
$FriendsFile  = Join-Path $Root 'SEND THIS TO FRIENDS.txt'
$Utf8NoBom    = New-Object System.Text.UTF8Encoding($false)

$TimeOfDayAngles = [ordered]@{
    'Morning (9:00)'    = -64
    'Midday (13:00)'    = 0
    'Afternoon (15:00)' = 32
    'Evening (17:30)'   = 72
}
$Modes = @('Free roam', 'Practice', 'Hotlap', 'Qualifying', 'Race', 'Race weekend')
$ModeHelp = @{
    'Free roam'    = 'Free roam: open driving for 10 hours, ignores the practice time.'
    'Practice'     = 'Practice: repeats practice until an admin switches session.'
    'Hotlap'       = 'Hotlap: clean laps only, fastest lap is announced, !top shows the leaderboard.'
    'Qualifying'   = 'Qualifying: repeats qualifying until an admin switches session.'
    'Race'         = 'Race: practice time is the warm-up once someone joins, then the race.'
    'Race weekend' = 'Race weekend: practice, then qualifying, then the race, on a timer.'
}

# ---------------------------------------------------------------- settings

function New-RandomPassword([int]$Length = 10) {
    $chars = 'abcdefghjkmnpqrstuvwxyz23456789'.ToCharArray()
    -join (1..$Length | ForEach-Object { $chars | Get-Random })
}

function Get-DefaultSettings {
    [ordered]@{
        acPath        = ''              # found automatically (Find-AcPath) on first run
        serverName    = 'GridKeeper Server'
        password      = ''
        adminPassword = ''
        maxClients    = 12
        mode          = 'Free roam'
        raceLaps      = 5
        timeOfDay     = 'Afternoon (15:00)'
        weather       = '3_clear'
        damage        = 0
        track         = 'magione'
        layout        = ''
        cars          = @('bmw_m3_e30')
        tcpPort       = 9600
        udpPort       = 9600
        httpPort      = 8081
        # playit.gg address (e.g. "something.ply.gg"). When set, friends join through
        # playit instead of Tailscale. Leave blank to use Tailscale.
        publicAddress = ''
        # Chat-command / incident plugin
        raceIncidentLimit = 10        # 0 = off
        practiceMinutes   = 10        # also the warm-up length in Race mode
        qualifyMinutes    = 10
        raceMinutes       = 0         # 0 = race by laps (raceLaps), otherwise a timed race
        # Endurance / Lemons-style penalty laps (score = laps driven - penalty laps)
        penaltyLaps       = $false
        penOffTrack       = 1         # laps per track cut
        penCarHit         = 1         # laps per car contact (both drivers)
        penWallHit        = 1         # laps per wall/barrier hit
        penMinSpeed       = 15        # ignore hits slower than this (km/h)
        penBySpeed        = $true     # hits from 40 km/h cost x2, from 80 km/h x3
        breakMinutes      = 0         # forced break length, 0 = off (needs penalty laps + a timed race)
        breakFirst        = 30        # no break in the first N minutes
        breakLast         = 30        # the break must be over N minutes before the end
        breakPenalty      = 10        # penalty laps for not taking it
        fuelRate          = 100
        tyreWear          = 100
        raceOverMinutes   = 3         # time to finish after the winner
        raceOpenJoin      = $false    # allow joining while the race is running
        raceExtraLap      = $false    # timed races: one more lap when time runs out
        adminGuids        = @()       # Steam IDs (7656...) allowed to use admin chat commands
        pluginPort        = 11000     # plugin listens here (localhost only)
        pluginServerPort  = 12000     # acServer listens for plugin commands here (localhost only)
    }
}

function Get-SteamLibraries {
    # All Steam library folders on this PC (from the registry + libraryfolders.vdf).
    $roots = @()
    foreach ($k in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        $v = Get-ItemProperty $k -ErrorAction SilentlyContinue
        foreach ($p in @($v.SteamPath, $v.InstallPath)) { if ($p) { $roots += ($p -replace '/', '\') } }
    }
    $roots += Join-Path ${env:ProgramFiles(x86)} 'Steam'
    $libs = @()
    foreach ($r in ($roots | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $libs += $r
        $vdf = Join-Path $r 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace '\\\\', '\') }
        }
    }
    return @($libs | Select-Object -Unique)
}

function Find-AcPath {
    # Assetto Corsa install folder that has the dedicated server (server\acServer.exe).
    foreach ($lib in Get-SteamLibraries) {
        $p = Join-Path $lib 'steamapps\common\assettocorsa'
        if (Test-Path -LiteralPath (Join-Path $p 'server\acServer.exe')) { return $p }
    }
    return ''
}

function Get-HostSteamId {
    # SteamID64 of the account signed in to Steam on this PC right now (or most recently).
    $active = (Get-ItemProperty 'HKCU:\Software\Valve\Steam\ActiveProcess' -ErrorAction SilentlyContinue).ActiveUser
    if ($active -and [int64]$active -gt 0) { return [string](76561197960265728 + [int64]$active) }
    $v = Join-Path ${env:ProgramFiles(x86)} 'Steam\config\loginusers.vdf'
    if (-not (Test-Path -LiteralPath $v)) { return $null }
    $t = [IO.File]::ReadAllText($v)
    $bestId = $null; $bestTs = -1
    foreach ($m in [regex]::Matches($t, '"(7656\d{13})"\s*\{([^}]*)\}')) {
        $body = $m.Groups[2].Value
        if ($body -match '(?i)"mostrecent"\s*"1"') { return $m.Groups[1].Value }
        $ts = 0; if ($body -match '(?i)"timestamp"\s*"(\d+)"') { $ts = [int64]$Matches[1] }
        if ($ts -gt $bestTs) { $bestTs = $ts; $bestId = $m.Groups[1].Value }
    }
    return $bestId
}

function Get-Settings {
    $s = Get-DefaultSettings
    $exists = Test-Path -LiteralPath $SettingsPath
    if ($exists) {
        $j = [IO.File]::ReadAllText($SettingsPath) | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $s[$p.Name] = $p.Value }
    }
    $s.cars = @($s.cars | Where-Object { $_ })
    $needSave = (-not $exists) -or (-not $j.adminPassword)
    if (-not $s.acPath -or -not (Test-Path -LiteralPath $s.acPath)) {
        $found = Find-AcPath
        if ($found) { $s.acPath = $found; $needSave = $true }
    }
    if (-not $s.adminPassword) { $s.adminPassword = New-RandomPassword }
    if (-not $exists -or -not $j.PSObject.Properties['adminGuids']) {
        # First run with the plugin: make whoever is signed in to Steam here an admin.
        $id = Get-HostSteamId
        $s.adminGuids = @(if ($id) { $id })
        $needSave = $true
    }
    $s.adminGuids = @($s.adminGuids | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() })
    if ($needSave -or -not $j.PSObject.Properties['raceIncidentLimit']) { Save-Settings $s }
    return $s
}

function Save-Settings($s) {
    $s.cars = @($s.cars)
    $s.adminGuids = @($s.adminGuids)
    [IO.File]::WriteAllText($SettingsPath, ($s | ConvertTo-Json -Depth 5), $Utf8NoBom)
}

# ---------------------------------------------------------------- content lookup

function Read-Text([string]$Path) {
    try { return [IO.File]::ReadAllText($Path) } catch { return '' }
}

function Get-JsonString([string]$Text, [string]$Key) {
    # Regex instead of ConvertFrom-Json: lots of mod ui_*.json files are not valid JSON.
    $m = [regex]::Match($Text, '"' + [regex]::Escape($Key) + '"\s*:\s*"((?:[^"\\]|\\.)*)"')
    if (-not $m.Success) { return '' }
    $v = $m.Groups[1].Value
    try { $v = [regex]::Unescape($v) } catch { }
    return ($v -replace '\s+', ' ').Trim()
}

function Get-JsonArray([string]$Text, [string]$Key) {
    $m = [regex]::Match($Text, '"' + [regex]::Escape($Key) + '"\s*:\s*\[([^\]]*)\]')
    if (-not $m.Success) { return @() }
    @([regex]::Matches($m.Groups[1].Value, '"((?:[^"\\]|\\.)*)"') | ForEach-Object { $_.Groups[1].Value.Trim() } | Where-Object { $_ })
}

function Get-JsonRaw([string]$Text, [string]$Key) {
    # Value as text whether it's quoted or a bare number: "bhp": "238bhp" / "year": 2023
    $m = [regex]::Match($Text, '"' + [regex]::Escape($Key) + '"\s*:\s*"?([^",}\]\r\n]*)')
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
}

function ConvertTo-Number([string]$v) {
    $v = $v -replace '(\d),(\d{3})', '$1$2'
    $m = [regex]::Match($v, '\d+(?:\.\d+)?')
    if ($m.Success) { return [double]::Parse($m.Value, [Globalization.CultureInfo]::InvariantCulture) }
    return $null
}

function Get-LengthKm([string]$v) {
    $n = ConvertTo-Number $v
    if ($null -eq $n) { return $null }
    if ($v -match '(?i)mi') { return [Math]::Round($n * 1.609, 2) }
    if ($v -match '(?i)km') { return $n }
    if ($n -gt 100) { return [Math]::Round($n / 1000, 2) }   # plain metres (Kunos style)
    return $n
}

function Get-KunosIds([string]$AcPath) {
    # The stock server folder ships with data for every official car and track.
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($kind in 'cars', 'tracks') {
        $dir = Join-Path $AcPath "server\content\$kind"
        if (Test-Path -LiteralPath $dir) {
            Get-ChildItem -LiteralPath $dir -Directory | ForEach-Object { [void]$set.Add($_.Name) }
        }
    }
    return , $set
}

function Get-TrackInfo([string]$AcPath, [string]$Id, [string]$Layout) {
    $tdir = Join-Path $AcPath "content\tracks\$Id"
    if ($Layout) {
        $ui   = Join-Path $tdir "ui\$Layout\ui_track.json"
        $data = Join-Path $tdir "$Layout\data"
    } else {
        $ui   = Join-Path $tdir 'ui\ui_track.json'
        $data = Join-Path $tdir 'data'
    }
    # DLC you don't own only has dlc_ui_track.json and no data folder, so it is skipped here.
    if (-not (Test-Path -LiteralPath $ui) -or -not (Test-Path -LiteralPath (Join-Path $data 'surfaces.ini'))) { return $null }
    $txt  = Read-Text $ui
    $name = Get-JsonString $txt 'name'
    if (-not $name) { $name = $Id }
    $pits = 0
    $m = [regex]::Match($txt, '"pitboxes"\s*:\s*"?\s*(\d+)')
    if ($m.Success) { $pits = [int]$m.Groups[1].Value }
    $year = ConvertTo-Number (Get-JsonRaw $txt 'year')
    [pscustomobject]@{
        Id = $Id; Layout = $Layout; Name = $name; Pitboxes = $pits; Dir = $tdir; DataDir = $data
        Country = Get-JsonString $txt 'country'; City = Get-JsonString $txt 'city'; Author = Get-JsonString $txt 'author'
        Tags = @(Get-JsonArray $txt 'tags'); LengthKm = Get-LengthKm (Get-JsonRaw $txt 'length'); Year = $year
    }
}

function Get-AcTracks([string]$AcPath) {
    foreach ($t in Get-ChildItem -LiteralPath (Join-Path $AcPath 'content\tracks') -Directory) {
        $info = Get-TrackInfo $AcPath $t.Name ''
        if ($info) { $info }
        $uiDir = Join-Path $t.FullName 'ui'
        if (Test-Path -LiteralPath $uiDir) {
            foreach ($l in Get-ChildItem -LiteralPath $uiDir -Directory) {
                $info = Get-TrackInfo $AcPath $t.Name $l.Name
                if ($info) { $info }
            }
        }
    }
}

function Get-CarInfo([string]$AcPath, [string]$Id) {
    $cdir    = Join-Path $AcPath "content\cars\$Id"
    $ui      = Join-Path $cdir 'ui\ui_car.json'
    $hasAcd  = Test-Path -LiteralPath (Join-Path $cdir 'data.acd')
    $hasData = Test-Path -LiteralPath (Join-Path $cdir 'data')
    # DLC you don't own only has dlc_ui_car.json, so it is skipped here.
    if (-not (Test-Path -LiteralPath $ui) -or -not ($hasAcd -or $hasData)) { return $null }
    $txt = Read-Text $ui
    $name = Get-JsonString $txt 'name'
    if (-not $name) { $name = $Id }
    [pscustomobject]@{
        Id = $Id; Name = $name; Dir = $cdir; HasAcd = $hasAcd
        Brand = Get-JsonString $txt 'brand'; Class = Get-JsonString $txt 'class'; Country = Get-JsonString $txt 'country'
        Author = Get-JsonString $txt 'author'; Tags = @(Get-JsonArray $txt 'tags')
        Year = ConvertTo-Number (Get-JsonRaw $txt 'year'); Bhp = ConvertTo-Number (Get-JsonRaw $txt 'bhp')
        Weight = ConvertTo-Number (Get-JsonRaw $txt 'weight'); TopSpeed = ConvertTo-Number (Get-JsonRaw $txt 'topspeed')
    }
}

function Get-AcCars([string]$AcPath) {
    foreach ($c in Get-ChildItem -LiteralPath (Join-Path $AcPath 'content\cars') -Directory) {
        $info = Get-CarInfo $AcPath $c.Name
        if ($info) { $info }
    }
}

function Get-CarSkins($Car) {
    $dir = Join-Path $Car.Dir 'skins'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -Directory | Select-Object -ExpandProperty Name)
}

function Get-WeatherList([string]$AcPath) {
    $dir = Join-Path $AcPath 'content\weather'
    if (-not (Test-Path -LiteralPath $dir)) { return @('3_clear') }
    @(Get-ChildItem -LiteralPath $dir -Directory | Select-Object -ExpandProperty Name)
}

# ---------------------------------------------------------------- writing the server config

function Clean-Ini([string]$v) { return (($v -replace '[\r\n]', ' ').Trim()) }

function Sync-ServerContent($Track, $Cars) {
    # The dedicated server only needs a few small files per car/track (for checksums and
    # surface data). Rebuilt from the game install each time so mods stay in sync.
    $content = Join-Path $ServerDir 'content'
    foreach ($kind in 'cars', 'tracks') {
        $d = Join-Path $content $kind
        if (Test-Path -LiteralPath $d) { Get-ChildItem -LiteralPath $d | Remove-Item -Recurse -Force }
        else { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }

    foreach ($c in $Cars) {
        $dst = Join-Path $content "cars\$($c.Id)"
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        if ($c.HasAcd) { Copy-Item -LiteralPath (Join-Path $c.Dir 'data.acd') -Destination $dst }
        else { Copy-Item -LiteralPath (Join-Path $c.Dir 'data') -Destination $dst -Recurse }
    }

    $tdst = Join-Path $content "tracks\$($Track.Id)"
    New-Item -ItemType Directory -Force -Path $tdst | Out-Null
    Get-ChildItem -LiteralPath $Track.Dir -Filter 'models*.ini' -File | Copy-Item -Destination $tdst
    $ddst = if ($Track.Layout) { Join-Path $tdst "$($Track.Layout)\data" } else { Join-Path $tdst 'data' }
    New-Item -ItemType Directory -Force -Path $ddst | Out-Null
    foreach ($f in 'surfaces.ini', 'drs_zones.ini') {
        $p = Join-Path $Track.DataDir $f
        if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $ddst }
    }
}

function Write-ServerFiles($s, $Track, $Cars, [int]$Slots) {
    $angle = $TimeOfDayAngles[$s.timeOfDay]
    if ($null -eq $angle) { $angle = 32 }

    $cfg = @"
[SERVER]
NAME=$(Clean-Ini $s.serverName)
CARS=$(($Cars | ForEach-Object { $_.Id }) -join ';')
CONFIG_TRACK=$($Track.Layout)
TRACK=$($Track.Id)
SUN_ANGLE=$angle
PASSWORD=$(Clean-Ini $s.password)
ADMIN_PASSWORD=$(Clean-Ini $s.adminPassword)
UDP_PORT=$($s.udpPort)
TCP_PORT=$($s.tcpPort)
HTTP_PORT=$($s.httpPort)
MAX_BALLAST_KG=150
QUALIFY_MAX_WAIT_PERC=120
RACE_PIT_WINDOW_START=0
RACE_PIT_WINDOW_END=0
REVERSED_GRID_RACE_POSITIONS=0
LOCKED_ENTRY_LIST=0
PICKUP_MODE_ENABLED=1
LOOP_MODE=1
SLEEP_TIME=1
CLIENT_SEND_INTERVAL_HZ=18
SEND_BUFFER_SIZE=0
RECV_BUFFER_SIZE=0
RACE_OVER_TIME=$(60 * [Math]::Max(1, [int]$s.raceOverMinutes))
RACE_EXTRA_LAP=$([int][bool]$s.raceExtraLap)
KICK_QUORUM=85
VOTING_QUORUM=80
VOTE_DURATION=20
BLACKLIST_MODE=1
FUEL_RATE=$([int]$s.fuelRate)
DAMAGE_MULTIPLIER=$([int]$s.damage)
TYRE_WEAR_RATE=$([int]$s.tyreWear)
ALLOWED_TYRES_OUT=2
ABS_ALLOWED=1
TC_ALLOWED=1
STABILITY_ALLOWED=1
AUTOCLUTCH_ALLOWED=1
TYRE_BLANKETS_ALLOWED=1
FORCE_VIRTUAL_MIRROR=0
REGISTER_TO_LOBBY=0
MAX_CLIENTS=$Slots
UDP_PLUGIN_LOCAL_PORT=$($s.pluginServerPort)
UDP_PLUGIN_ADDRESS=127.0.0.1:$($s.pluginPort)
AUTH_PLUGIN_ADDRESS=
LEGAL_TYRES=
WELCOME_MESSAGE=
START_RULE=2
TIME_OF_DAY_MULT=1
RESULT_SCREEN_TIME=30
MAX_CONTACTS_PER_KM=5

"@

    # Always Practice -> Qualify -> Race (in that order; the chat plugin relies on it) so
    # admins can switch with !practice / !hotlap / !qual / !race. The plugin
    # keeps the server in the chosen mode; in Race mode it also runs the warm-up countdown.
    $practiceMin = if ($s.mode -in 'Free roam', 'Race') { 600 } else { [Math]::Max(1, [int]$s.practiceMinutes) }
    $practiceName = if ($s.mode -eq 'Free roam') { 'Free Roam' } else { 'Practice' }
    $qualifyMin = [Math]::Max(1, [int]$s.qualifyMinutes)
    $raceMin = [Math]::Max(0, [int]$s.raceMinutes)
    $raceLaps = if ($raceMin -gt 0) { 0 } else { [int]$s.raceLaps }
    $cfg += @"
[PRACTICE]
NAME=$practiceName
TIME=$practiceMin
IS_OPEN=1

[QUALIFY]
NAME=Qualify
TIME=$qualifyMin
IS_OPEN=1

[RACE]
NAME=Race
LAPS=$raceLaps
TIME=$raceMin
WAIT_TIME=60
IS_OPEN=$(if ($s.raceOpenJoin) { 1 } else { 2 })

"@

    $cfg += @"
[DYNAMIC_TRACK]
SESSION_START=95
RANDOMNESS=2
SESSION_TRANSFER=90
LAP_GAIN=10

[WEATHER_0]
GRAPHICS=$(Clean-Ini $s.weather)
BASE_TEMPERATURE_AMBIENT=22
BASE_TEMPERATURE_ROAD=7
VARIATION_AMBIENT=1
VARIATION_ROAD=1
"@

    # Entry list: one slot per player, cars handed out round-robin, cycling through skins.
    $skins = @{}; $used = @{}
    foreach ($c in $Cars) { $skins[$c.Id] = @(Get-CarSkins $c); $used[$c.Id] = 0 }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Slots; $i++) {
        $c = $Cars[$i % $Cars.Count]
        $list = $skins[$c.Id]
        $skin = ''
        if ($list.Count -gt 0) { $skin = $list[$used[$c.Id] % $list.Count] }
        $used[$c.Id]++
        [void]$sb.AppendLine("[CAR_$i]")
        [void]$sb.AppendLine("MODEL=$($c.Id)")
        [void]$sb.AppendLine("SKIN=$skin")
        [void]$sb.AppendLine('SPECTATOR_MODE=0')
        [void]$sb.AppendLine('DRIVERNAME=')
        [void]$sb.AppendLine('TEAM=')
        [void]$sb.AppendLine('GUID=')
        [void]$sb.AppendLine('BALLAST=0')
        [void]$sb.AppendLine('RESTRICTOR=0')
        [void]$sb.AppendLine('')
    }

    $cfgDir = Join-Path $ServerDir 'cfg'
    New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $cfgDir 'server_cfg.ini'), ($cfg -replace "`r?`n", "`r`n"), $Utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $cfgDir 'entry_list.ini'), ($sb.ToString() -replace "`r?`n", "`r`n"), $Utf8NoBom)
}

function Invoke-ApplySettings($s) {
    $track = Get-TrackInfo $s.acPath $s.track $s.layout
    if (-not $track) { throw "Track '$($s.track)' (layout '$($s.layout)') was not found in $($s.acPath), or it is DLC you don't own." }
    $cars = @()
    foreach ($id in $s.cars) {
        $c = Get-CarInfo $s.acPath $id
        if (-not $c) { throw "Car '$id' was not found in $($s.acPath), or it is DLC you don't own." }
        $cars += $c
    }
    if ($cars.Count -eq 0) { throw 'Pick at least one car.' }
    if ($s.penaltyLaps -and [int]$s.breakMinutes -gt 0) {
        $need = [int]$s.breakFirst + [int]$s.breakMinutes + [int]$s.breakLast
        if ([int]$s.raceMinutes -lt $need) { throw "The forced break needs a race set in minutes, at least $need long. Change the race length, or turn the break off in Endurance / Lemons." }
    }

    $slots = [int]$s.maxClients
    $capped = $false
    if ($track.Pitboxes -gt 0 -and $slots -gt $track.Pitboxes) { $slots = $track.Pitboxes; $capped = $true }
    if ($slots -lt 1) { $slots = 1 }
    $dropped = @()
    if ($cars.Count -gt $slots) { $dropped = $cars[$slots..($cars.Count - 1)]; $cars = $cars[0..($slots - 1)] }

    Sync-ServerContent $track $cars
    Write-ServerFiles $s $track $cars $slots
    Write-FriendsFile $s $track $cars

    [pscustomobject]@{ Track = $track; Cars = $cars; Slots = $slots; Capped = $capped; Dropped = $dropped }
}

# ---------------------------------------------------------------- Linux pack export

function Export-LinuxPack($s, [string]$OutFile) {
    # Builds gridkeeper-linux-pack.tar.gz for linux/install.sh: the Linux acServer that ships with
    # Assetto Corsa, the server-side data of every usable car/track, an index and your settings.
    $linuxExe = Join-Path $s.acPath 'server\acServer'
    if (-not (Test-Path -LiteralPath $linuxExe)) { throw "The Linux server program was not found at $linuxExe" }
    $stage = Join-Path $env:TEMP ('gk-pack-' + [guid]::NewGuid().ToString('N'))
    $p = Join-Path $stage 'gridkeeper-pack'
    try {
        foreach ($d in 'server', 'content\cars', 'content\tracks') { New-Item -ItemType Directory -Force -Path (Join-Path $p $d) | Out-Null }
        Copy-Item -LiteralPath $linuxExe -Destination (Join-Path $p 'server\acServer')
        Copy-Item -LiteralPath (Join-Path $s.acPath 'server\system') -Destination (Join-Path $p 'server') -Recurse
        $kunos = Get-KunosIds $s.acPath

        $tracks = New-Object System.Collections.ArrayList
        foreach ($t in Get-AcTracks $s.acPath) {
            $dst = Join-Path $p "content\tracks\$($t.Id)"
            if (-not (Test-Path -LiteralPath $dst)) {
                New-Item -ItemType Directory -Force -Path $dst | Out-Null
                Get-ChildItem -LiteralPath $t.Dir -Filter 'models*.ini' -File | Copy-Item -Destination $dst
            }
            $ddst = if ($t.Layout) { Join-Path $dst "$($t.Layout)\data" } else { Join-Path $dst 'data' }
            New-Item -ItemType Directory -Force -Path $ddst | Out-Null
            foreach ($f in 'surfaces.ini', 'drs_zones.ini') {
                $fp = Join-Path $t.DataDir $f
                if (Test-Path -LiteralPath $fp) { Copy-Item -LiteralPath $fp -Destination $ddst }
            }
            [void]$tracks.Add([ordered]@{
                id = $t.Id; layout = $t.Layout; name = $t.Name; pitboxes = $t.Pitboxes; country = $t.Country
                tags = @($t.Tags); lengthKm = $t.LengthKm; kunos = $kunos.Contains($t.Id)
            })
        }

        $cars = New-Object System.Collections.ArrayList
        foreach ($c in Get-AcCars $s.acPath) {
            $dst = Join-Path $p "content\cars\$($c.Id)"
            New-Item -ItemType Directory -Force -Path $dst | Out-Null
            if ($c.HasAcd) { Copy-Item -LiteralPath (Join-Path $c.Dir 'data.acd') -Destination $dst }
            else { Copy-Item -LiteralPath (Join-Path $c.Dir 'data') -Destination $dst -Recurse }
            [void]$cars.Add([ordered]@{
                id = $c.Id; name = $c.Name; brand = $c.Brand; class = $c.Class; bhp = $c.Bhp; weight = $c.Weight
                year = $c.Year; tags = @($c.Tags); skins = @(Get-CarSkins $c); kunos = $kunos.Contains($c.Id)
            })
        }

        $index = [ordered]@{
            format = 1; created = (Get-Date).ToString('o')
            tracks = @($tracks); cars = @($cars); weather = @(Get-WeatherList $s.acPath)
        }
        [IO.File]::WriteAllText((Join-Path $p 'index.json'), (ConvertTo-Json $index -Depth 6 -Compress), $Utf8NoBom)

        $copy = [ordered]@{}
        foreach ($k in $s.Keys) { if ($k -notin 'acPath', 'publicAddress') { $copy[$k] = $s[$k] } }
        [IO.File]::WriteAllText((Join-Path $p 'settings.json'), (ConvertTo-Json $copy -Depth 5), $Utf8NoBom)

        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutFile) | Out-Null
        if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        & $tar -czf $OutFile -C $stage 'gridkeeper-pack'
        if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE" }
        [pscustomobject]@{ File = $OutFile; Tracks = $tracks.Count; Cars = $cars.Count; SizeMB = [Math]::Round((Get-Item -LiteralPath $OutFile).Length / 1MB, 1) }
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- tailscale + friends info

function Get-TailscaleExe {
    $c = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Get-TailscaleIp {
    $exe = Get-TailscaleExe
    if (-not $exe) { return $null }
    try {
        $ip = & $exe ip -4 2>$null | Select-Object -First 1
        if ($ip -match '^\d+\.\d+\.\d+\.\d+$') { return $ip.Trim() }
    } catch { }
    return $null
}

function Get-JoinAddress($s) {
    if ($s.publicAddress) { return [string]$s.publicAddress }
    return Get-TailscaleIp
}

function Get-JoinText($s, $Track, $Cars) {
    $ip = Get-JoinAddress $s
    $viaPlayit = [bool]$s.publicAddress
    if (-not $ip) { $ip = '<Tailscale is not connected on the host PC>' }
    $carLines = ($Cars | ForEach-Object { "    - $($_.Name)  ($($_.Id))" }) -join "`r`n"
    $trackLine = $Track.Name
    if ($Track.Layout) { $trackLine += "  ($($Track.Id) / $($Track.Layout))" } else { $trackLine += "  ($($Track.Id))" }
    $pw = if ($s.password) { "Password: $($s.password)" } else { 'Password: none' }
    $step1 = if ($viaPlayit) {
        "1. Nothing extra to install for the connection - it goes through playit.gg."
    } else {
        "1. Install Tailscale (https://tailscale.com/download) and accept the share`r`n   invite from the host, so this server's 100.x address works for you."
    }
@"
=== $($s.serverName) ===

Server address:  $($ip):$($s.httpPort)
$pw

Track:  $trackLine
Cars:
$carLines

HOW TO JOIN
$step1
2. Install Content Manager for Assetto Corsa (https://acstuff.club/app/).
   The stock AC launcher can't join servers by IP; Content Manager can.
3. Make sure you have the track and car(s) listed above installed.
4. In Content Manager: Drive -> Online -> click the "+" (Add server) icon
   at the bottom and enter:   $($ip):$($s.httpPort)
5. Pick a car slot and hit Join.

Shortcut: paste this into your browser while Content Manager is installed:
   acmanager://race/online/join?ip=$ip&httpPort=$($s.httpPort)
"@
}

function Get-InviteText($s) {
    # Short, chat-friendly invite (Discord / text) built from the current IP, track and cars.
    $ip = Get-JoinAddress $s
    $addr = if ($ip) { "$($ip):$($s.httpPort)" } else { '<host: connect Tailscale first>' }
    $kunos = Get-KunosIds $s.acPath
    $t = Get-TrackInfo $s.acPath $s.track $s.layout
    $trackLine = if ($t) { $t.Name } else { $s.track }
    if ($t -and -not $kunos.Contains($t.Id)) { $trackLine += '   [mod - you need to download it]' }
    $carNames = foreach ($id in $s.cars) {
        $c = Get-CarInfo $s.acPath $id
        $n = if ($c) { $c.Name } else { $id }
        if (-not $kunos.Contains($id)) { $n += ' [mod]' }
        $n
    }
    $pw = if ($s.password) { $s.password } else { 'none' }
    $link = if ($ip) { "acmanager://race/online/join?ip=$ip&httpPort=$($s.httpPort)" } else { '' }
    $board = if ($s.penaltyLaps) { "`n4. Live race score in the game: drag the `"GridKeeper Leaderboard.zip`" I send you onto Content Manager,`n   install it, then open GridKeeper Leaderboard from the app bar in the game. Needs Custom Shaders Patch." } else { '' }
@"
Join my Assetto Corsa server "$($s.serverName)"!

Address:  $addr
Password: $pw
Track:    $trackLine
Cars:     $($carNames -join ', ')

FIRST TIME? One-time setup (about 5 minutes):
1. Install Tailscale: https://tailscale.com/download
   Sign in, then open the share-invite link I send you and accept it.
2. Install Content Manager: https://acstuff.club/app/
   (point it at your Assetto Corsa folder when it asks)
3. Install anything marked [mod] above.$board

TO JOIN:
- Content Manager > Drive > Online > "+" (Add server) at the bottom
  > paste  $addr  > pick a car > Join
- Or one-click: paste this into your browser address bar:
  $link
"@
}

# ---------------------------------------------------------------- in-game leaderboard app
$LeaderboardZip = Join-Path $Root 'GridKeeper Leaderboard.zip'

function Export-LeaderboardApp([string]$OutFile = $LeaderboardZip) {
    # Zip laid out from the game folder, so Content Manager installs it when dropped on its window.
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $src = Join-Path $Root 'leaderboard\GridKeeper'
    if (-not (Test-Path -LiteralPath $src)) { throw "The leaderboard app is missing: $src" }
    if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile }
    $zip = [System.IO.Compression.ZipFile]::Open($OutFile, 'Create')
    try {
        foreach ($f in Get-ChildItem -LiteralPath $src -File) {
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, "apps/lua/GridKeeper/$($f.Name)")
        }
    } finally { $zip.Dispose() }
    return $OutFile
}

function Install-LeaderboardApp([string]$AcPath) {
    # Puts the app in this PC's own game.
    $dst = Join-Path $AcPath 'apps\lua\GridKeeper'
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Copy-Item -Path (Join-Path $Root 'leaderboard\GridKeeper\*') -Destination $dst -Force
    return $dst
}

function Get-HostChecks($s) {
    $exe = Get-TailscaleExe
    $ip = if ($exe) { Get-TailscaleIp } else { $null }
    # Rules must exist AND point at this folder's acServer.exe (they go stale if the folder moves).
    $serverExe = Join-Path $ServerDir 'acServer.exe'
    $fw = @(Get-NetFirewallRule -Group 'AC Server (Tailscale)' -ErrorAction SilentlyContinue | Where-Object {
        $_.Enabled -eq 'True' -and (($_ | Get-NetFirewallApplicationFilter).Program -ieq $serverExe)
    })
    [pscustomobject]@{
        TailscaleInstalled = [bool]$exe
        TailscaleIp        = $ip
        FirewallReady      = ($fw.Count -ge 2)
        HostName           = $env:COMPUTERNAME.ToLower()
    }
}

function Write-FriendsFile($s, $Track, $Cars) {
    $text = Get-JoinText $s $Track $Cars
    [IO.File]::WriteAllText($FriendsFile, ($text -replace "`r?`n", "`r`n"), $Utf8NoBom)
}

# ---------------------------------------------------------------- process control

function Get-ServerProcess {
    $exe = Join-Path $ServerDir 'acServer.exe'
    @(Get-Process acServer -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and ($_.Path -ieq $exe) } catch { $false }
    })
}

function Get-ServerInfo($s) {
    try { return Invoke-RestMethod -Uri "http://127.0.0.1:$($s.httpPort)/INFO" -TimeoutSec 2 } catch { return $null }
}

function Get-ServerPlayers($s) {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($s.httpPort)/JSON|0" -TimeoutSec 2
        return @($r.Cars | Where-Object { $_.IsConnected })
    } catch { return $null }
}

function Start-AcServer($s) {
    if ((Get-ServerProcess).Count -gt 0) {
        return [pscustomobject]@{ Ok = $true; Message = 'Server is already running.'; Log = $null }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $ServerDir 'cfg\server_cfg.ini'))) { [void](Invoke-ApplySettings $s) }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $out = Join-Path $ServerDir "logs\session\output_$stamp.log"
    $err = Join-Path $ServerDir "logs\error\error_$stamp.log"
    New-Item -ItemType Directory -Force -Path (Split-Path $out), (Split-Path $err) | Out-Null

    $p = Start-Process -FilePath (Join-Path $ServerDir 'acServer.exe') -WorkingDirectory $ServerDir `
        -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err -PassThru
    [IO.File]::WriteAllText((Join-Path $ServerDir 'logs\current.txt'), $out, $Utf8NoBom)

    # Wait for the HTTP endpoint to answer (or the process to die).
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 500
        if ($p.HasExited) { break }
        if (Get-ServerInfo $s) {
            Start-AcPlugin $p.Id
            return [pscustomobject]@{ Ok = $true; Message = "Server started (PID $($p.Id)), chat commands on."; Log = $out }
        }
    }
    $tail = ''
    if (Test-Path -LiteralPath $out) { $tail = (Get-Content -LiteralPath $out -Tail 25) -join "`r`n" }
    if ($p.HasExited) {
        return [pscustomobject]@{ Ok = $false; Message = "Server exited right after starting. Last log lines:`r`n$tail"; Log = $out }
    }
    return [pscustomobject]@{ Ok = $true; Message = "Server process is running (PID $($p.Id)) but its web port hasn't answered yet. Check the log if friends can't see it."; Log = $out }
}

function Get-PluginProcess {
    $script = Join-Path $PSScriptRoot 'plugin.ps1'
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($script) })
}

function Start-AcPlugin([int]$ServerPid) {
    Get-PluginProcess | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $script = Join-Path $PSScriptRoot 'plugin.ps1'
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-ServerPid', $ServerPid) | Out-Null
}

function Send-PluginCommand($s, [string]$Text) {
    # Sends a "!command" (or a plain message to broadcast) to the chat plugin as the host.
    $b = [Text.Encoding]::UTF32.GetBytes($Text)
    $l = New-Object 'System.Collections.Generic.List[byte]'
    $l.Add(250); $l.Add([byte][Math]::Min(255, $b.Length / 4)); $l.AddRange([byte[]]$b[0..([Math]::Min($b.Length, 1020) - 1)])
    $u = New-Object System.Net.Sockets.UdpClient
    try { $a = $l.ToArray(); [void]$u.Send($a, $a.Length, '127.0.0.1', [int]$s.pluginPort) } finally { $u.Close() }
}

function Get-PluginState {
    $p = Join-Path $ServerDir 'logs\plugin_state.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { $st = [IO.File]::ReadAllText($p) | ConvertFrom-Json } catch { return $null }
    if (((Get-Date) - [datetime]$st.updated).TotalSeconds -gt 10) { return $null }
    return $st
}

function Stop-AcServer {
    $procs = Get-ServerProcess
    Get-PluginProcess | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    if ($procs.Count -eq 0) { return 'Server was not running.' }
    $procs | Stop-Process -Force
    foreach ($p in $procs) { try { $p.WaitForExit(5000) | Out-Null } catch { } }
    return "Server stopped."
}
