# GridKeeper - Assetto Corsa server control panel: Setup (track/cars/settings), Server (start/stop, players, session
# controls, chat) and Logs. Launched by GridKeeper.exe or GridKeeper.bat.

# Startup log, so a launch that fails silently (hidden window) leaves a trace.
$PanelLog = Join-Path (Split-Path -Parent $PSScriptRoot) 'server\logs\panel.log'
function Write-PanelLog([string]$m) {
    try { Add-Content -LiteralPath $PanelLog -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $m) } catch { }
}
trap {
    Write-PanelLog "FATAL: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    if ($script:readyEvent) { [void]$script:readyEvent.Set() }
    try { [void][System.Windows.Forms.MessageBox]::Show("GridKeeper could not start:`n`n$($_.Exception.Message)`n`nDetails: $PanelLog", 'GridKeeper') } catch { }
    break
}
Write-PanelLog "panel starting (pid $PID)"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. "$PSScriptRoot\common.ps1"
[System.Windows.Forms.Application]::EnableVisualStyles()

function Show-Msg([string]$Text, [string]$Icon = 'Information', [string]$Buttons = 'OK') {
    return [System.Windows.Forms.MessageBox]::Show($Text, 'GridKeeper', $Buttons, $Icon)
}

# ---- Content Manager-style search:  words  key:value  key>number  -negated  "quoted value"
$script:QueryKeys = @{
    name = 'name'; n = 'name'; id = 'id'; layout = 'layout'
    brand = 'brand'; b = 'brand'; class = 'class'; c = 'class'
    tag = 'tag'; tags = 'tag'; t = 'tag'; country = 'country'; city = 'city'; author = 'author'; by = 'author'
    mod = 'mod'; kunos = 'kunos'
    year = 'year'; y = 'year'; bhp = 'bhp'; hp = 'bhp'; power = 'bhp'; weight = 'weight'; kg = 'weight'; w = 'weight'
    speed = 'speed'; topspeed = 'speed'; pits = 'pits'; pitboxes = 'pits'; length = 'length'; len = 'length'; km = 'length'
}

function ConvertFrom-Query([string]$Text) {
    $out = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($Text, '(-?)(?:([A-Za-z]+)\s*(>=|<=|:|>|<|=)\s*)?("[^"]*"|\S+)')) {
        $val = $m.Groups[4].Value.Trim('"').ToLower()
        if (-not $val) { continue }
        [void]$out.Add(@{ Neg = ($m.Groups[1].Value -eq '-'); Key = $m.Groups[2].Value.ToLower(); Op = $m.Groups[3].Value; Val = $val })
    }
    return , $out
}

function Test-QueryPart($Item, $Q) {
    if (-not $Q.Key) { return $Item.Search.Contains($Q.Val) }
    $k = $script:QueryKeys[$Q.Key]
    if (-not $k) { return $Item.Search.Contains("$($Q.Key)$($Q.Op)$($Q.Val)") }   # unknown key: treat as a word
    if ($k -eq 'mod' -or $k -eq 'kunos') {
        $yes = $Q.Val -in 'yes', 'y', 'true', '1', 'on'
        $isMod = [bool]$Item.IsMod
        if ($k -eq 'kunos') { $isMod = -not $isMod }
        return ($isMod -eq $yes)
    }
    if ($Item.Num.ContainsKey($k)) {
        $n = $Item.Num[$k]
        $v = ConvertTo-Number $Q.Val
        if ($null -eq $n -or $null -eq $v) { return $false }
        switch ($Q.Op) {
            '>'  { return $n -gt $v }
            '<'  { return $n -lt $v }
            '>=' { return $n -ge $v }
            '<=' { return $n -le $v }
            default { return [Math]::Abs($n - $v) -lt 0.001 }
        }
    }
    if ($Item.Text.ContainsKey($k)) {
        $t = $Item.Text[$k]
        if ($Q.Op -eq '=') { if ($k -eq 'tag') { return ("|$t|").Contains("|$($Q.Val)|") }; return $t -eq $Q.Val }
        return $t.Contains($Q.Val)
    }
    return $false
}

function Test-Query($Item, $Query) {
    foreach ($q in $Query) {
        $ok = Test-QueryPart $Item $q
        if ($q.Neg) { $ok = -not $ok }
        if (-not $ok) { return $false }
    }
    return $true
}

function New-Choice([string]$Label, $Values) {
    # Dropdown entries "Value (count)" sorted by name, first entry = no filter.
    $list = New-Object System.Collections.ArrayList
    [void]$list.Add(@{ Text = $Label; Val = $null })
    foreach ($g in ($Values | Where-Object { $_ } | Group-Object { $_.ToLower() } | Sort-Object Name)) {
        [void]$list.Add(@{ Text = "$($g.Group[0])  ($($g.Count))"; Val = $g.Name })
    }
    return , $list
}

$SearchHelp = @"
Search works like Content Manager's filters. Combine as many as you like:

  bmw e30            words: match name, id, brand, class, tags, country, author
  brand:bmw          brand contains "bmw"   (also b:)
  class:drift        class                  (also c:)
  tag:rwd            any tag contains       (tag=rwd for an exact tag)
  country:japan      country / city / author / layout / id / name
  bhp>300  bhp<200   power        weight<1100   speed>250   year>=1990
  pits>=20           track pit boxes (max players)
  length>5           track length in km
  mod:no             only stock Kunos content   (mod:yes for mods only)
  -tag:traffic       a minus in front excludes matches
  "street drift"     quotes keep spaces together

Examples:
  class:street bhp<250 -tag:traffic
  tag:touge country:japan
"@

function Read-Tail([string]$Path, [int]$MaxBytes = 400000) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $len = $fs.Length
        $start = [Math]::Max(0, $len - $MaxBytes)
        [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
        $buf = New-Object byte[] ([int]($len - $start))
        $n = $fs.Read($buf, 0, $buf.Length)
        $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
    } finally { $fs.Close() }
    if ($start -gt 0) { $i = $txt.IndexOf("`n"); if ($i -ge 0) { $txt = $txt.Substring($i + 1) } }
    return $txt
}

try {
    $s = Get-Settings

    # ---- started by GridKeeper.exe: it shows the logo until we signal that the window is up
    $script:readyEvent = $null
    if ($env:GRIDKEEPER_READY) {
        try { $script:readyEvent = [System.Threading.EventWaitHandle]::OpenExisting($env:GRIDKEEPER_READY) } catch { }
        Remove-Item Env:GRIDKEEPER_READY      # not for the server and plugin we start later
    }
    # Own taskbar button with the logo instead of PowerShell's. Read as bytes, so the exe stays replaceable.
    [string]$exePath = Join-Path $Root 'GridKeeper.exe'
    $script:identity = $null
    try {
        $script:identity = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exePath)).GetType('TaskbarIdentity')
        if ($script:identity) { [void]$script:identity.GetMethod('SetProcess').Invoke($null, @()) }
    } catch { Write-PanelLog "taskbar identity: $($_.Exception.Message)" }

    # ---- plain loading window when there is no logo screen (reading ~500 cars takes a couple of seconds)
    $splash = New-Object System.Windows.Forms.Form
    $splash.Text = 'GridKeeper'
    $splash.ClientSize = New-Object System.Drawing.Size(300, 60)
    $splash.StartPosition = 'CenterScreen'
    $splash.FormBorderStyle = 'FixedToolWindow'
    $splash.ControlBox = $false
    $sl = New-Object System.Windows.Forms.Label
    $sl.Text = 'GridKeeper - loading your cars and tracks...'
    $sl.AutoSize = $true
    $sl.Location = New-Object System.Drawing.Point(20, 20)
    $splash.Controls.Add($sl)
    if (-not $script:readyEvent) { $splash.Show(); $splash.Refresh() }

    $kunos = Get-KunosIds $s.acPath

    $rawTracks = @(Get-AcTracks $s.acPath)
    $nameCount = @{}
    foreach ($t in $rawTracks) { $nameCount[$t.Name] = 1 + [int]$nameCount[$t.Name] }
    $script:allTracks = @(@(foreach ($t in $rawTracks) {
        $isMod = -not $kunos.Contains($t.Id)
        $disp = $t.Name
        # Only add the folder/layout id when two entries would otherwise look identical.
        if ($nameCount[$t.Name] -gt 1) { $disp += "  ($($t.Id)$(if ($t.Layout) { '/' + $t.Layout }))" }
        if ($t.Pitboxes -gt 0) { $disp += "  - $($t.Pitboxes) pits" }
        if ($isMod) { $disp += '   [mod]' }
        $text = @{
            name = $t.Name.ToLower(); id = $t.Id.ToLower(); layout = "$($t.Layout)".ToLower()
            country = "$($t.Country)".ToLower(); city = "$($t.City)".ToLower(); author = "$($t.Author)".ToLower()
            tag = (@($t.Tags) -join '|').ToLower()
        }
        [pscustomobject]@{
            Info = $t; Key = "$($t.Id)|$($t.Layout)"; Display = $disp; IsMod = $isMod
            Text = $text; Num = @{ pits = $(if ($t.Pitboxes -gt 0) { [double]$t.Pitboxes }); length = $t.LengthKm; year = $t.Year }
            Search = (@($text.Values) -join ' ')
        }
    }) | Sort-Object Display)

    $script:allCars = @(@(foreach ($c in Get-AcCars $s.acPath) {
        $isMod = -not $kunos.Contains($c.Id)
        $disp = $c.Name
        if ($isMod) { $disp += '   [mod]' }
        $text = @{
            name = $c.Name.ToLower(); id = $c.Id.ToLower(); brand = "$($c.Brand)".ToLower(); class = "$($c.Class)".ToLower()
            country = "$($c.Country)".ToLower(); author = "$($c.Author)".ToLower(); tag = (@($c.Tags) -join '|').ToLower()
        }
        [pscustomobject]@{
            Id = $c.Id; Name = $c.Name; Display = $disp; IsMod = $isMod; Info = $c
            Text = $text; Num = @{ year = $c.Year; bhp = $c.Bhp; weight = $c.Weight; speed = $c.TopSpeed }
            Search = (@($text.Values) -join ' ')
        }
    }) | Sort-Object Display)

    $script:carsById = @{}
    foreach ($c in $script:allCars) { $script:carsById[$c.Id] = $c }
    $script:tracksByKey = @{}
    foreach ($t in $script:allTracks) { $script:tracksByKey[$t.Key] = $t }

    $script:selTrackKey = "$($s.track)|$($s.layout)"
    if (-not $script:tracksByKey.ContainsKey($script:selTrackKey)) { $script:selTrackKey = $null }
    $script:checked = New-Object 'System.Collections.Generic.List[string]'
    foreach ($id in $s.cars) { if ($script:carsById.ContainsKey($id) -and -not $script:checked.Contains($id)) { $script:checked.Add($id) } }

    $ip = Get-JoinAddress $s
    $joinAddr = if ($ip) { "$($ip):$($s.httpPort)" } else { '' }
    $splash.Close()

    # ---- main window + tabs
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'GridKeeper  -  Assetto Corsa server'
    $iconPath = Join-Path $Root 'branding\gridkeeper.ico'
    if (Test-Path -LiteralPath $iconPath) { $form.Icon = New-Object System.Drawing.Icon($iconPath) }
    $form.ClientSize = New-Object System.Drawing.Size(1012, 662)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedSingle'
    $form.MaximizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $bold = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $gray = [System.Drawing.Color]::Gray
    $green = [System.Drawing.Color]::DarkGreen

    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $form.Controls.Add($tabs)
    $pgServer = New-Object System.Windows.Forms.TabPage; $pgServer.Text = '  Server  '
    $pgSetup  = New-Object System.Windows.Forms.TabPage; $pgSetup.Text  = '  Track, cars & settings  '
    $pgLogs   = New-Object System.Windows.Forms.TabPage; $pgLogs.Text   = '  Logs  '
    $pgStart  = New-Object System.Windows.Forms.TabPage; $pgStart.Text  = '  Getting started & invite  '
    $tabs.TabPages.AddRange(@($pgServer, $pgStart, $pgSetup, $pgLogs))
    $btnStartCopyInvite = $null; $btnStartCopyAddr = $null

    $script:parent = $pgSetup
    function Add-Ctl([string]$Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text) {
        $c = New-Object "System.Windows.Forms.$Type"
        $c.Location = New-Object System.Drawing.Point($X, $Y)
        $c.Size = New-Object System.Drawing.Size($W, $H)
        if ($Text) { $c.Text = $Text }
        $script:parent.Controls.Add($c)
        return $c
    }

    # =================================================================== SETUP TAB
    # Track column
    $h1 = Add-Ctl Label 8 10 380 22 '1. Pick a track'; $h1.Font = $bold
    [void](Add-Ctl Label 8 39 56 20 'Search:')
    $trackSearch = Add-Ctl TextBox 66 36 290 24
    $btnTrackHelp = Add-Ctl Button 360 35 28 26 '?'
    $cmbCountry = Add-Ctl ComboBox 8 66 188 24; $cmbCountry.DropDownStyle = 'DropDownList'
    $cmbTrackTag = Add-Ctl ComboBox 200 66 188 24; $cmbTrackTag.DropDownStyle = 'DropDownList'
    $trackList = Add-Ctl ListBox 8 96 380 410
    $trackList.IntegralHeight = $false
    $lblTrack = Add-Ctl Label 8 510 380 38 ''
    $lblTrack.ForeColor = [System.Drawing.Color]::DarkSlateGray

    # Car column
    $h2 = Add-Ctl Label 400 10 340 22 '2. Tick one or more cars'; $h2.Font = $bold
    [void](Add-Ctl Label 400 39 56 20 'Search:')
    $carSearch = Add-Ctl TextBox 458 36 250 24
    $btnCarHelp = Add-Ctl Button 712 35 28 26 '?'
    $cmbBrand = Add-Ctl ComboBox 400 66 168 24; $cmbBrand.DropDownStyle = 'DropDownList'
    $cmbClass = Add-Ctl ComboBox 572 66 168 24; $cmbClass.DropDownStyle = 'DropDownList'
    $carList = Add-Ctl CheckedListBox 400 96 340 370
    $lblCarInfo = Add-Ctl Label 400 469 340 18 ''
    $lblCarInfo.AutoEllipsis = $true
    $lblCarInfo.ForeColor = [System.Drawing.Color]::SteelBlue
    $carList.CheckOnClick = $true
    $carList.IntegralHeight = $false
    $lblSel = Add-Ctl Label 400 490 250 36 ''
    $lblSel.AutoEllipsis = $true
    $lblSel.ForeColor = [System.Drawing.Color]::DarkSlateGray
    $btnUntick = Add-Ctl Button 660 488 80 26 'Untick all'
    $chkOnlyTicked = Add-Ctl CheckBox 400 528 200 22 'Show only ticked cars'

    # Settings column
    $h = Add-Ctl Label 756 10 228 22 '3. Settings'; $h.Font = $bold
    $y = 38
    [void](Add-Ctl Label 756 $y 228 18 'Server name'); $txtName = Add-Ctl TextBox 756 ($y + 18) 228 24 $s.serverName; $y += 50
    [void](Add-Ctl Label 756 $y 136 18 'Password'); $txtPw = Add-Ctl TextBox 756 ($y + 18) 124 24 $s.password
    [void](Add-Ctl Label 892 $y 100 18 'Max players')
    $numMax = Add-Ctl NumericUpDown 892 ($y + 18) 80 24; $numMax.Minimum = 1; $numMax.Maximum = 64; $numMax.Value = [Math]::Min(64, [Math]::Max(1, [int]$s.maxClients)); $y += 50
    # Mode picker: one tile per mode (radio buttons, so Tab and the arrow keys work too).
    [void](Add-Ctl Label 756 $y 228 18 'Mode')
    $pnlMode = Add-Ctl Panel 756 ($y + 18) 228 96
    $ModeIcons = @{ 'Free roam' = 0xE804; 'Practice' = 0xE72C; 'Hotlap' = 0xE916; 'Qualifying' = 0xE8CB; 'Race' = 0xE7C1; 'Race weekend' = 0xE787 }
    $script:modeTiles = [ordered]@{}
    $script:selMode = ''
    $tileIcon = New-Object System.Drawing.Font('Segoe MDL2 Assets', 12)
    $tileText = New-Object System.Drawing.Font('Segoe UI', 8)
    $navy = [System.Drawing.Color]::FromArgb(17, 24, 39)
    $tileBorder = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(200, 204, 211))
    $tileFocus = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(0, 103, 192), 2)
    $tileRed = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(239, 68, 68))
    $paintTile = {
        param($sender, $e)
        $g = $e.Graphics; $w = $sender.Width; $h = $sender.Height
        $on = $sender.Checked
        $hover = $sender.ClientRectangle.Contains($sender.PointToClient([System.Windows.Forms.Cursor]::Position))
        $g.Clear($(if ($on) { $navy } elseif ($hover) { [System.Drawing.Color]::FromArgb(232, 240, 252) } else { [System.Drawing.Color]::White }))
        $ink = if ($on) { [System.Drawing.Color]::White } else { $navy }
        $fmt = [System.Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine, NoPadding'
        [System.Windows.Forms.TextRenderer]::DrawText($g, $sender.Tag.Icon, $tileIcon, (New-Object System.Drawing.Rectangle(0, 5, $w, 20)), $ink, $fmt)
        [System.Windows.Forms.TextRenderer]::DrawText($g, $sender.Tag.Label, $tileText, (New-Object System.Drawing.Rectangle(0, 25, $w, 17)), $ink, $fmt)
        if ($on) { $g.FillRectangle($tileRed, 0, ($h - 3), $w, 3) } else { $g.DrawRectangle($tileBorder, 0, 0, ($w - 1), ($h - 1)) }
        if ($sender.Focused -and $sender.Tag.Keys) { $g.DrawRectangle($tileFocus, 1, 1, ($w - 2), ($h - 2)) }
    }
    $script:parent = $pnlMode
    $i = 0
    foreach ($m in $Modes) {
        $rb = Add-Ctl RadioButton (($i % 3) * 77) ([Math]::Floor($i / 3) * 49) 74 46 $m
        $rb.Appearance = 'Button'; $rb.FlatStyle = 'Flat'; $rb.FlatAppearance.BorderSize = 0
        $rb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $rb.Tag = @{ Mode = $m; Label = ($m -replace '^Race weekend$', 'Weekend'); Icon = [string][char]$ModeIcons[$m]; Keys = $false }
        $rb.add_Paint($paintTile)
        $rb.add_KeyUp({ param($sender, $e) $sender.Tag.Keys = $true; $sender.Invalidate() })
        $rb.add_MouseDown({ param($sender, $e) $sender.Tag.Keys = $false })
        $rb.add_CheckedChanged({ param($sender, $e) if ($sender.Checked) { $script:selMode = $sender.Tag.Mode; Update-ModeInfo }; $sender.Invalidate() })
        $script:modeTiles[$m] = $rb; $i++
    }
    $script:parent = $pgSetup; $y += 116
    $lblModeHelp = Add-Ctl Label 756 $y 232 40 ''
    $lblModeHelp.ForeColor = [System.Drawing.Color]::DimGray; $y += 42
    function Set-Mode([string]$Mode) {
        if (-not $script:modeTiles.Contains($Mode)) { $Mode = $Modes[0] }
        $script:modeTiles[$Mode].Checked = $true
    }
    function Update-ModeInfo {
        # Says what the mode does, and dims the lengths it does not use (they still count if an admin switches session).
        $m = $script:selMode
        $lblModeHelp.Text = $ModeHelp[$m]
        $dark = [System.Drawing.SystemColors]::ControlText
        $lblPrac.Text = if ($m -eq 'Race') { 'Warm-up (min)' } else { 'Practice (min)' }
        $numPrac.Enabled = ($m -ne 'Free roam')
        $lblPrac.ForeColor = if ($m -in 'Free roam', 'Qualifying') { $gray } else { $dark }
        $lblQual.ForeColor = if ($m -in 'Qualifying', 'Race weekend') { $dark } else { $gray }
        $lblRaceLen.ForeColor = if ($m -in 'Race', 'Race weekend') { $dark } else { $gray }
    }
    $lblPrac = Add-Ctl Label 756 $y 112 18 'Practice (min)'
    $numPrac = Add-Ctl NumericUpDown 756 ($y + 18) 80 24; $numPrac.Minimum = 1; $numPrac.Maximum = 600; $numPrac.Value = [Math]::Min(600, [Math]::Max(1, [int]$s.practiceMinutes))
    $lblQual = Add-Ctl Label 872 $y 112 18 'Qualify (min)'
    $numQual = Add-Ctl NumericUpDown 872 ($y + 18) 80 24; $numQual.Minimum = 1; $numQual.Maximum = 600; $numQual.Value = [Math]::Min(600, [Math]::Max(1, [int]$s.qualifyMinutes)); $y += 50
    $cmbRaceBy = Add-Ctl ComboBox 756 ($y + 18) 108 24; $cmbRaceBy.DropDownStyle = 'DropDownList'
    $lblRaceLen = Add-Ctl Label 756 $y 228 18 'Race length'
    [void]$cmbRaceBy.Items.Add('Laps'); [void]$cmbRaceBy.Items.Add('Minutes')
    $numRace = Add-Ctl NumericUpDown 872 ($y + 18) 80 24; $numRace.Minimum = 1; $numRace.Maximum = 600; $y += 50
    if ([int]$s.raceMinutes -gt 0) { $cmbRaceBy.SelectedIndex = 1; $numRace.Value = [Math]::Min(600, [int]$s.raceMinutes) }
    else { $cmbRaceBy.SelectedIndex = 0; $numRace.Value = [Math]::Min(600, [Math]::Max(1, [int]$s.raceLaps)) }
    [void](Add-Ctl Label 756 $y 228 18 'Time of day')
    $cmbTime = Add-Ctl ComboBox 756 ($y + 18) 228 24; $cmbTime.DropDownStyle = 'DropDownList'
    foreach ($k in $TimeOfDayAngles.Keys) { [void]$cmbTime.Items.Add($k) }; $y += 50
    [void](Add-Ctl Label 756 $y 228 18 'Weather')
    $cmbWeather = Add-Ctl ComboBox 756 ($y + 18) 228 24; $cmbWeather.DropDownStyle = 'DropDownList'
    foreach ($w in Get-WeatherList $s.acPath) { [void]$cmbWeather.Items.Add($w) }; $y += 50
    [void](Add-Ctl Label 756 $y 112 18 'Damage %')
    $numDmg = Add-Ctl NumericUpDown 756 ($y + 18) 80 24; $numDmg.Minimum = 0; $numDmg.Maximum = 100; $numDmg.Value = [Math]::Min(100, [Math]::Max(0, [int]$s.damage))
    [void](Add-Ctl Label 872 $y 112 18 'Incident limit')
    $numInc = Add-Ctl NumericUpDown 872 ($y + 18) 80 24; $numInc.Minimum = 0; $numInc.Maximum = 99; $numInc.Value = [Math]::Min(99, [Math]::Max(0, [int]$s.raceIncidentLimit)); $y += 46

    Set-Mode ([string]$s.mode)
    $cmbTime.SelectedItem = $s.timeOfDay; if ($cmbTime.SelectedIndex -lt 0) { $cmbTime.SelectedIndex = 2 }
    $cmbWeather.SelectedItem = $s.weather; if ($cmbWeather.SelectedIndex -lt 0) { $cmbWeather.SelectedIndex = 0 }

    $lblHint = Add-Ctl Label 756 ($y + 3) 228 20 '0 = off'
    $lblHint.ForeColor = $gray

    $chkStock = Add-Ctl CheckBox 8 560 600 22 'Only show stock (Kunos) content, so friends won''t need any mods'
    $lblSetupNote = Add-Ctl Label 8 590 490 22 'If the server is running, Save asks before restarting it.'
    $lblSetupNote.ForeColor = $gray
    # ---- Endurance / Lemons window. Values wait in $script:endu until Save.
    $script:endu = @{}
    foreach ($k in 'penaltyLaps', 'penOffTrack', 'penCarHit', 'penWallHit', 'penMinSpeed', 'penBySpeed', 'breakMinutes', 'breakFirst', 'breakLast', 'breakPenalty', 'fuelRate', 'tyreWear', 'raceOverMinutes', 'raceOpenJoin', 'raceExtraLap') { $script:endu[$k] = $s[$k] }
    $btnEndu = Add-Ctl Button 508 580 172 34 'Endurance / Lemons...'
    function New-EnduranceDialog {
        $d = New-Object System.Windows.Forms.Form
        $d.Text = 'Endurance / Lemons'; $d.Font = $form.Font; $d.Icon = $form.Icon
        $d.FormBorderStyle = 'FixedDialog'; $d.MaximizeBox = $false; $d.MinimizeBox = $false; $d.ShowInTaskbar = $false
        $d.StartPosition = 'CenterParent'; $d.ClientSize = New-Object System.Drawing.Size(440, 634)
        $saved = $script:parent; $script:parent = $d
        $ui = @{}
        $b = Add-Ctl Button 16 12 408 34 'Fill in the Lemons preset (2 hour race)'; $ui.preset = $b
        $c = Add-Ctl CheckBox 16 58 408 24 'Penalty laps: score = laps driven - penalty laps'; $c.Font = $bold; $ui.penaltyLaps = $c
        $y = 90
        foreach ($r in @(
            @('penOffTrack', 'Laps per off-track (track cut)', 0, 20), @('penCarHit', 'Laps per car contact (both drivers)', 0, 20),
            @('penWallHit', 'Laps per wall or barrier hit', 0, 20), @('penMinSpeed', 'Ignore hits slower than (km/h)', 5, 200),
            @('breakMinutes', 'Forced break, minutes (0 = off)', 0, 120), @('breakFirst', 'No break in the first (minutes)', 0, 600),
            @('breakLast', 'No break in the last (minutes)', 0, 600), @('breakPenalty', 'Penalty laps for skipping the break', 0, 200),
            @('fuelRate', 'Fuel use %', 0, 500), @('tyreWear', 'Tyre wear %', 0, 500), @('raceOverMinutes', 'Minutes to finish after the winner', 1, 60))) {
            [void](Add-Ctl Label 34 ($y + 3) 290 22 $r[1])
            $n = Add-Ctl NumericUpDown 334 $y 90 24; $n.Minimum = $r[2]; $n.Maximum = $r[3]; $ui[$r[0]] = $n; $y += 32
        }
        $ui.penBySpeed = Add-Ctl CheckBox 16 $y 408 24 'Harder hits cost more (40+ km/h x2, 80+ x3)'; $y += 28
        $ui.raceOpenJoin = Add-Ctl CheckBox 16 $y 408 24 'Let people join while the race is running'; $y += 28
        $ui.raceExtraLap = Add-Ctl CheckBox 16 $y 408 24 'One extra lap when a timed race runs out'; $y += 34
        $n = Add-Ctl Label 16 $y 408 38 'The game''s leaderboard ignores penalties. The real score is on the Server tab and in chat: !standings'; $n.ForeColor = $gray
        $ok = Add-Ctl Button 222 592 98 32 'OK'; $ok.DialogResult = 'OK'; $d.AcceptButton = $ok; $ui.ok = $ok
        $cancel = Add-Ctl Button 326 592 98 32 'Cancel'; $cancel.DialogResult = 'Cancel'; $d.CancelButton = $cancel
        $script:parent = $saved
        $script:enduUi = $ui; $script:enduPreset = $false
        Set-EnduranceUi $script:endu
        $b.add_Click({
            Set-EnduranceUi @{ penaltyLaps = $true; penOffTrack = 1; penCarHit = 1; penWallHit = 1; penMinSpeed = 15; penBySpeed = $true; breakMinutes = 15; breakFirst = 30; breakLast = 30; breakPenalty = 10; fuelRate = 100; tyreWear = 100; raceOverMinutes = 5; raceOpenJoin = $true; raceExtraLap = $true }
            $script:enduPreset = $true
            $script:enduUi.preset.Text = 'Lemons preset filled in: press OK to use it'
        })
        return $d
    }
    function Set-EnduranceUi($v) {
        foreach ($k in $v.Keys) {
            $c = $script:enduUi[$k]
            if ($c -is [System.Windows.Forms.CheckBox]) { $c.Checked = [bool]$v[$k] }
            else { $c.Value = [Math]::Min($c.Maximum, [Math]::Max($c.Minimum, [int]$v[$k])) }
        }
    }
    function Save-EnduranceUi {
        foreach ($k in @($script:endu.Keys)) {
            $c = $script:enduUi[$k]
            $script:endu[$k] = if ($c -is [System.Windows.Forms.CheckBox]) { [bool]$c.Checked } else { [int]$c.Value }
        }
        if ($script:enduPreset) {
            # The preset also sets the matching fields on this tab.
            Set-Mode 'Race weekend'; $numPrac.Value = 30; $numQual.Value = 15
            $cmbRaceBy.SelectedIndex = 1; $numRace.Value = 120; $numDmg.Value = 20; $numInc.Value = 0
        }
        $lblSetupNote.Text = 'Endurance settings ready. Press Save to apply them.'
    }
    $btnEndu.add_Click({
        $d = New-EnduranceDialog
        if ($d.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { Save-EnduranceUi }
        $d.Dispose()
    })
    $btnExportLinux = Add-Ctl Button 688 580 168 34 'Export Linux pack...'
    $btnExportLinux.add_Click({
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.Title = 'Save the GridKeeper Linux pack'
        $dlg.FileName = 'gridkeeper-linux-pack.tar.gz'
        $dlg.Filter = 'GridKeeper Linux pack (*.tar.gz)|*.tar.gz'
        $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            $r = Export-LinuxPack (Get-Settings) $dlg.FileName
            [void](Show-Msg ("Linux pack saved ({0} MB): {1}`n`n{2} track layouts and {3} cars, plus your current settings.`n`nCopy it to the Linux machine and run:`n  ./install.sh {4}`n`nIt contains your admin password and settings: don't share it publicly." -f $r.SizeMB, $r.File, $r.Tracks, $r.Cars, (Split-Path -Leaf $r.File)))
        } catch { [void](Show-Msg "Export failed: $($_.Exception.Message)" 'Error') }
        finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
    })
    $btnSave = Add-Ctl Button 864 580 120 34 'Save'
    $btnSave.Font = $bold

    function Update-TrackLabel {
        if (-not $script:selTrackKey) { $lblTrack.Text = 'No track selected.'; return }
        $t = $script:tracksByKey[$script:selTrackKey].Info
        $id = $t.Id; if ($t.Layout) { $id += " / $($t.Layout)" }
        $pits = if ($t.Pitboxes -gt 0) { "$($t.Pitboxes) pit boxes (max players)" } else { 'pit boxes unknown' }
        $more = @()
        if ($t.Country) { $more += $t.Country }
        if ($t.LengthKm) { $more += "$($t.LengthKm) km" }
        $lblTrack.Text = "Selected: $($t.Name)`n$id  -  $pits$(if ($more) { '  -  ' + ($more -join ', ') })"
    }

    function Get-CarSummary($c) {
        $i = $c.Info
        $bits = @()
        if ($i.Brand) { $bits += $i.Brand }
        if ($i.Class) { $bits += $i.Class }
        if ($i.Year) { $bits += [string]$i.Year }
        if ($i.Bhp) { $bits += "$($i.Bhp) bhp" }
        if ($i.Weight) { $bits += "$($i.Weight) kg" }
        return ($bits -join '  |  ')
    }

    function Update-SelLabel {
        $names = @($script:checked | ForEach-Object { $script:carsById[$_].Name })
        $line1 = if ($names.Count -eq 0) { 'No cars ticked yet.' } else { "$($names.Count) ticked: " + ($names -join ', ') }
        $lblCarInfo.Text = if ($carList.SelectedIndex -ge 0) { Get-CarSummary $script:visCars[$carList.SelectedIndex] } else { '' }
        $lblSel.Text = $line1
    }

    function Fill-Choice($Combo, $Choices) {
        $Combo.Tag = $Choices
        $Combo.Items.Clear()
        foreach ($ch in $Choices) { [void]$Combo.Items.Add($ch.Text) }
        $Combo.SelectedIndex = 0
    }
    function Get-ChoiceVal($Combo) { if ($Combo.SelectedIndex -le 0) { return $null }; return $Combo.Tag[$Combo.SelectedIndex].Val }

    Fill-Choice $cmbCountry (New-Choice 'All countries' @($script:allTracks | ForEach-Object { $_.Info.Country }))
    Fill-Choice $cmbTrackTag (New-Choice 'All track tags' @($script:allTracks | ForEach-Object { $_.Info.Tags }))
    Fill-Choice $cmbBrand (New-Choice 'All brands' @($script:allCars | ForEach-Object { $_.Info.Brand }))
    Fill-Choice $cmbClass (New-Choice 'All classes' @($script:allCars | ForEach-Object { $_.Info.Class }))

    function Update-TrackList {
        $q = ConvertFrom-Query $trackSearch.Text
        $country = Get-ChoiceVal $cmbCountry
        $tag = Get-ChoiceVal $cmbTrackTag
        $trackList.BeginUpdate()
        $trackList.Items.Clear()
        $script:visTracks = New-Object System.Collections.ArrayList
        $sel = -1
        foreach ($t in $script:allTracks) {
            if ($chkStock.Checked -and $t.IsMod) { continue }
            if ($country -and $t.Text.country -ne $country) { continue }
            if ($tag -and -not ("|$($t.Text.tag)|").Contains("|$tag|")) { continue }
            if (-not (Test-Query $t $q)) { continue }
            $i = $trackList.Items.Add($t.Display)
            [void]$script:visTracks.Add($t)
            if ($t.Key -eq $script:selTrackKey) { $sel = $i }
        }
        $trackList.EndUpdate()
        $trackList.SelectedIndex = $sel
        $h1.Text = "1. Pick a track   ($($trackList.Items.Count) of $($script:allTracks.Count))"
    }

    function Update-CarList {
        $q = ConvertFrom-Query $carSearch.Text
        $brand = Get-ChoiceVal $cmbBrand
        $class = Get-ChoiceVal $cmbClass
        $script:loadingCars = $true
        $carList.BeginUpdate()
        $carList.Items.Clear()
        $script:visCars = New-Object System.Collections.ArrayList
        foreach ($c in $script:allCars) {
            $ticked = $script:checked.Contains($c.Id)
            if ($chkOnlyTicked.Checked -and -not $ticked) { continue }
            if (-not $chkOnlyTicked.Checked) {
                if ($chkStock.Checked -and $c.IsMod) { continue }
                if ($brand -and $c.Text.brand -ne $brand) { continue }
                if ($class -and $c.Text.class -ne $class) { continue }
                if (-not (Test-Query $c $q)) { continue }
            }
            [void]$carList.Items.Add($c.Display, $ticked)
            [void]$script:visCars.Add($c)
        }
        $carList.EndUpdate()
        $script:loadingCars = $false
        $h2.Text = "2. Tick one or more cars   ($($carList.Items.Count) of $($script:allCars.Count))"
        Update-SelLabel
    }

    $trackList.add_SelectedIndexChanged({
        if ($trackList.SelectedIndex -ge 0) {
            $script:selTrackKey = $script:visTracks[$trackList.SelectedIndex].Key
            Update-TrackLabel
        }
    })
    $carList.add_ItemCheck({
        param($sender, $e)
        if ($script:loadingCars) { return }
        $id = $script:visCars[$e.Index].Id
        if ($e.NewValue -eq [System.Windows.Forms.CheckState]::Checked) {
            if (-not $script:checked.Contains($id)) { $script:checked.Add($id) }
        } else {
            [void]$script:checked.Remove($id)
        }
        Update-SelLabel
    })
    $trackSearch.add_TextChanged({ Update-TrackList })
    $carSearch.add_TextChanged({ Update-CarList })
    $chkOnlyTicked.add_CheckedChanged({ Update-CarList })
    $chkStock.add_CheckedChanged({ Update-TrackList; Update-CarList })
    $btnUntick.add_Click({ $script:checked.Clear(); Update-CarList })
    $cmbCountry.add_SelectedIndexChanged({ Update-TrackList })
    $cmbTrackTag.add_SelectedIndexChanged({ Update-TrackList })
    $cmbBrand.add_SelectedIndexChanged({ Update-CarList })
    $cmbClass.add_SelectedIndexChanged({ Update-CarList })
    $carList.add_SelectedIndexChanged({ Update-SelLabel })
    $btnTrackHelp.add_Click({ [void](Show-Msg $SearchHelp) })
    $btnCarHelp.add_Click({ [void](Show-Msg $SearchHelp) })
    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.SetToolTip($trackSearch, 'Try: tag:drift   country:japan   pits>=20   length>5   mod:no   (click ? for more)')
    $tip.SetToolTip($txtPw, 'Leave blank for no password')
    $tip.SetToolTip($cmbWeather, 'Weathers named sol_... need the Sol mod on every PC')
    foreach ($m in $Modes) { $tip.SetToolTip($script:modeTiles[$m], "$($m): $($ModeHelp[$m])") }
    $tip.SetToolTip($carSearch, 'Try: brand:bmw   class:drift   bhp>300   weight<1100   tag:rwd   -tag:traffic   (click ? for more)')

    # =================================================================== SERVER TAB
    $script:parent = $pgServer
    $lblBig = Add-Ctl Label 12 12 400 34 'STOPPED'
    $lblBig.Font = New-Object System.Drawing.Font('Segoe UI', 18, [System.Drawing.FontStyle]::Bold)
    $lblInfo = Add-Ctl Label 12 52 600 60 ''
    $btnPower = Add-Ctl Button 640 14 228 36 'Start server'
    $btnRestart = Add-Ctl Button 876 14 110 36 'Restart'
    foreach ($b in $btnPower, $btnRestart) { $b.Font = $bold }

    # ---- Join address bar (the main IP, always visible, one click to copy)
    $pnlAddr = Add-Ctl Panel 12 104 974 48
    $pnlAddr.BorderStyle = 'FixedSingle'
    $pnlAddr.BackColor = [System.Drawing.Color]::FromArgb(236, 244, 255)
    $script:parent = $pnlAddr
    $lblAddrCap = Add-Ctl Label 10 15 118 20 'Friends join at:'
    $lblAddr = Add-Ctl Label 128 7 330 32 ''
    $lblAddr.Font = New-Object System.Drawing.Font('Consolas', 16, [System.Drawing.FontStyle]::Bold)
    $btnCopyAddr = Add-Ctl Button 462 8 126 30 'Copy address'
    $btnCopyAddr.Font = $bold
    $btnCopyInvite = Add-Ctl Button 594 8 170 30 'Copy invite message'
    $btnGuide = Add-Ctl Button 770 8 192 30 'Setup && invite guide  >'
    foreach ($b in $btnCopyAddr, $btnCopyInvite, $btnGuide) { $b.BackColor = [System.Drawing.SystemColors]::Control }
    $script:parent = $pgServer
    $tip.SetToolTip($btnCopyAddr, 'Copies the address friends paste into Content Manager (Drive > Online > +)')
    $tip.SetToolTip($btnCopyInvite, 'Copies a ready-to-send message: address, track, cars, setup steps and links')

    $script:joinAddr = $joinAddr
    $script:addrCheckedAt = Get-Date
    $script:copiedAt = $null

    function Update-JoinAddress([switch]$Force) {
        if ($Force -or ((Get-Date) - $script:addrCheckedAt).TotalSeconds -ge 15) {
            $script:addrCheckedAt = Get-Date
            $cur = Get-Settings
            $a = Get-JoinAddress $cur
            $script:joinAddr = if ($a) { "$($a):$($cur.httpPort)" } else { '' }
        }
        if ($script:joinAddr) {
            $lblAddr.Text = $script:joinAddr; $lblAddr.ForeColor = $green
            $btnCopyAddr.Enabled = $true
        } else {
            $lblAddr.Text = 'Tailscale not connected'; $lblAddr.ForeColor = [System.Drawing.Color]::DarkRed
            $btnCopyAddr.Enabled = $false
        }
        if ($script:copiedAt -and ((Get-Date) - $script:copiedAt).TotalSeconds -ge 2) {
            $script:copiedAt = $null
            $btnCopyAddr.Text = 'Copy address'; $btnCopyInvite.Text = 'Copy invite message'
            if ($btnStartCopyInvite) { $btnStartCopyInvite.Text = 'Copy invite message'; $btnStartCopyAddr.Text = 'Copy address only'; $btnCopyRules.Text = 'Copy access rules' }
        }
    }

    function Copy-Text([string]$Text, $Button) {
        if (-not $Text) { return }
        [System.Windows.Forms.Clipboard]::SetText($Text)
        $Button.Text = 'Copied!'
        $script:copiedAt = Get-Date
    }

    $h = Add-Ctl Label 12 158 300 22 'Players online'; $h.Font = $bold
    $lvPlayers = Add-Ctl ListView 12 182 600 380
    $lvPlayers.View = 'Details'; $lvPlayers.FullRowSelect = $true; $lvPlayers.MultiSelect = $false; $lvPlayers.HideSelection = $false
    [void]$lvPlayers.Columns.Add('Driver', 125)
    [void]$lvPlayers.Columns.Add('Car', 122)
    [void]$lvPlayers.Columns.Add('Incidents', 76)
    [void]$lvPlayers.Columns.Add('Best lap', 68)
    [void]$lvPlayers.Columns.Add('Race score', 100)
    [void]$lvPlayers.Columns.Add('Break', 80)
    $btnKick = Add-Ctl Button 12 568 160 30 'Kick selected player'
    $btnPenAdd = Add-Ctl Button 178 568 108 30 '+1 penalty'
    $btnPenSub = Add-Ctl Button 292 568 108 30 '-1 penalty'
    $lblPlayersNote = Add-Ctl Label 408 574 206 22 ''
    $lblPlayersNote.ForeColor = $gray

    # ---- Session selector: pick one, then Confirm. Nothing changes until Confirm.
    $h = Add-Ctl Label 640 158 120 22 'Session'; $h.Font = $bold
    $lblLive = Add-Ctl Label 760 160 226 20 ''
    $lblLive.TextAlign = 'MiddleRight'
    $lblLive.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)

    $pnlSess = Add-Ctl Panel 640 184 346 108
    $script:parent = $pnlSess
    $script:sessOptions = [ordered]@{
        practice = @{ Label = 'Practice';   Cmd = '!practice'; X = 0;   Y = 0;  W = 170 }
        hotlap   = @{ Label = 'Hotlap';     Cmd = '!hotlap';   X = 176; Y = 0;  W = 170 }
        qual     = @{ Label = 'Qualifying'; Cmd = '!qual';     X = 0;   Y = 38; W = 170 }
        race     = @{ Label = 'Race';       Cmd = '!race';     X = 176; Y = 38; W = 170 }
        restart  = @{ Label = 'Restart current session'; Cmd = '!restart'; X = 0; Y = 76; W = 346 }
    }
    $script:sessRadios = @{}
    foreach ($k in $script:sessOptions.Keys) {
        $o = $script:sessOptions[$k]
        $rb = Add-Ctl RadioButton $o.X $o.Y $o.W ($(if ($k -eq 'restart') { 30 } else { 32 })) $o.Label
        $rb.Appearance = 'Button'; $rb.TextAlign = 'MiddleCenter'; $rb.FlatStyle = 'Flat'
        $rb.FlatAppearance.BorderColor = [System.Drawing.Color]::Silver
        $rb.FlatAppearance.CheckedBackColor = [System.Drawing.Color]::FromArgb(255, 214, 153)
        $rb.Tag = $k
        $script:sessRadios[$k] = $rb
    }
    $script:parent = $pgServer
    $lblPending = Add-Ctl Label 640 296 346 20 ''
    $btnConfirmSess = Add-Ctl Button 640 318 250 38 'Confirm'
    $btnConfirmSess.Font = $bold; $btnConfirmSess.FlatStyle = 'Flat'
    $btnCancelSess = Add-Ctl Button 896 318 90 38 'Cancel'
    $script:pendingSess = $null
    $script:switching = $null      # @{ Key; Until } while a confirmed change is going through

    [void](Add-Ctl Label 640 372 220 22 'Incident limit now (0 = off):')
    $numLiveLimit = Add-Ctl NumericUpDown 862 370 54 24; $numLiveLimit.Minimum = 0; $numLiveLimit.Maximum = 99; $numLiveLimit.Value = [Math]::Min(99, [int]$s.raceIncidentLimit)
    $btnSetLimit = Add-Ctl Button 924 368 62 28 'Set'

    $h = Add-Ctl Label 640 410 346 22 'Message everyone in chat'; $h.Font = $bold
    $txtSay = Add-Ctl TextBox 640 436 276 24
    $btnSay = Add-Ctl Button 924 434 62 28 'Send'
    $lblSessNote = Add-Ctl Label 640 470 346 60 'Pick a session, then Confirm. Players stay connected and are moved to the new session. Replies show in Logs > Chat plugin.'
    $lblSessNote.ForeColor = $gray

    $sessionButtons = @($btnSetLimit, $btnSay, $btnKick)

    function Get-LiveSessionKey($st) {
        if (-not $st) { return $null }
        switch ([int]$st.sessionType) { 1 { if ($st.hotlap) { 'hotlap' } else { 'practice' } } 2 { 'qual' } 3 { 'race' } default { $null } }
    }

    function Clear-SessionPick {
        $script:pendingSess = $null
        $script:suppressSess = $true
        foreach ($rb in $script:sessRadios.Values) { $rb.Checked = $false }
        $script:suppressSess = $false
    }

    function Update-SessionUI($st) {
        $live = Get-LiveSessionKey $st
        $ok = [bool]$st
        if ($script:switching) {
            $arrived = ($script:switching.Key -ne 'restart') -and ($live -eq $script:switching.Key)
            if ($arrived -or (Get-Date) -gt $script:switching.Until) { $script:switching = $null }
        }
        if ($script:pendingSess -and $script:pendingSess -eq $live) { Clear-SessionPick }

        $liveColor = [System.Drawing.Color]::FromArgb(198, 239, 206)
        foreach ($k in $script:sessRadios.Keys) {
            $rb = $script:sessRadios[$k]
            $rb.Enabled = $ok -and -not $script:switching
            $txt = $script:sessOptions[$k].Label
            if ($k -eq $live) { $txt = "$txt   [ LIVE ]"; $rb.BackColor = $liveColor; $rb.Font = $bold }
            else { $rb.BackColor = [System.Drawing.SystemColors]::Control; $rb.Font = $form.Font }
            if ($rb.Text -ne $txt) { $rb.Text = $txt }
        }

        if (-not $ok) {
            $lblLive.Text = ''; $lblLive.ForeColor = $gray
            $lblPending.Text = 'Session controls need the server running.'; $lblPending.ForeColor = $gray
        } else {
            $lblLive.Text = "LIVE: $($script:sessOptions[$live].Label)"; $lblLive.ForeColor = $green
            if ($script:switching) {
                $lblPending.Text = "Switching to $($script:sessOptions[$script:switching.Key].Label)... (a few seconds)"
                $lblPending.ForeColor = [System.Drawing.Color]::DarkOrange
            } elseif ($script:pendingSess) {
                $lblPending.Text = "Selected: $($script:sessOptions[$script:pendingSess].Label)  -  press Confirm to apply"
                $lblPending.ForeColor = [System.Drawing.Color]::DarkOrange
            } else {
                $lblPending.Text = 'Pick a session above, then Confirm.'; $lblPending.ForeColor = $gray
            }
        }

        $armed = $ok -and $script:pendingSess -and -not $script:switching
        $btnConfirmSess.Enabled = $armed
        $btnCancelSess.Enabled = [bool]$script:pendingSess
        if ($armed) {
            $verb = if ($script:pendingSess -eq 'restart') { "Confirm: restart $($script:sessOptions[$live].Label)" } else { "Confirm: switch to $($script:sessOptions[$script:pendingSess].Label)" }
            $btnConfirmSess.Text = $verb
            $btnConfirmSess.BackColor = [System.Drawing.Color]::FromArgb(255, 160, 60); $btnConfirmSess.ForeColor = [System.Drawing.Color]::Black
        } else {
            $btnConfirmSess.Text = 'Confirm'
            $btnConfirmSess.BackColor = [System.Drawing.SystemColors]::Control; $btnConfirmSess.ForeColor = $gray
        }
    }

    function Update-ServerTab {
        Update-JoinAddress
        $procs = Get-ServerProcess
        $running = @($procs).Count -gt 0
        $st = if ($running) { Get-PluginState } else { $null }
        $cur = Get-Settings
        $trackName = $cur.track; if ($script:tracksByKey.ContainsKey("$($cur.track)|$($cur.layout)")) { $trackName = $script:tracksByKey["$($cur.track)|$($cur.layout)"].Info.Name }
        if ($running) {
            $p = @($procs)[0]
            $up = (Get-Date) - $p.StartTime
            $lblBig.Text = 'RUNNING'; $lblBig.ForeColor = $green
            $sess = if ($st) { $st.sessionName + $(if ($st.hotlap -and $st.sessionType -eq 1) { '  (hotlap mode)' }) } else { 'chat plugin not responding' }
            $nPlayers = if ($st) { @($st.players).Count } else { '?' }
            $lblInfo.Text = ("Track: {0}    Session: {1}`nPlayers: {2} / {3}    Up: {4:%d}d {4:hh}h {4:mm}m    Incident limit: {5}" -f $trackName, $sess, $nPlayers, $cur.maxClients, $up, $(if ($st) { if ($st.limit -gt 0) { $st.limit } else { 'off' } } else { '?' }))
        } else {
            $lblBig.Text = 'STOPPED'; $lblBig.ForeColor = $gray
            $lblInfo.Text = "Track: $trackName`nPress Start to run the server."
        }
        $script:serverRunning = $running
        if ($running) { $btnPower.Text = 'Stop server'; $btnPower.ForeColor = [System.Drawing.Color]::DarkRed }
        else { $btnPower.Text = 'Start server'; $btnPower.ForeColor = $green }
        $btnRestart.Enabled = $running
        foreach ($b in $sessionButtons) { $b.Enabled = [bool]$st }
        $script:lastState = $st
        Update-SessionUI $st

        # Refresh the player list, keeping the selection.
        $selCar = if ($lvPlayers.SelectedItems.Count -gt 0) { $lvPlayers.SelectedItems[0].Tag } else { $null }
        $lvPlayers.BeginUpdate()
        $lvPlayers.Items.Clear()
        if ($st) {
            foreach ($pl in @($st.players)) {
                if (-not $pl) { continue }
                $carName = $pl.model; if ($script:carsById.ContainsKey($pl.model)) { $carName = $script:carsById[$pl.model].Name }
                $inc = if ($st.limit -gt 0) { "$($pl.incidents) / $($st.limit)" } else { "$($pl.incidents)" }
                $it = New-Object System.Windows.Forms.ListViewItem([string]$pl.name)
                [void]$it.SubItems.Add([string]$carName); [void]$it.SubItems.Add($inc); [void]$it.SubItems.Add([string]$pl.best)
                $score = if ($st.sessionType -ne 3) { '' } elseif ($st.penalties -or $pl.penalty) { "$($pl.laps - $pl.penalty)  ($($pl.laps) - $($pl.penalty))" } else { "$([int]$pl.laps)" }
                [void]$it.SubItems.Add($score); [void]$it.SubItems.Add([string]$pl.break)
                $it.Tag = [int]$pl.car
                [void]$lvPlayers.Items.Add($it)
                if ($null -ne $selCar -and $selCar -eq $it.Tag) { $it.Selected = $true }
            }
        }
        $lvPlayers.EndUpdate()
        $lblPlayersNote.Text = if (-not $running) { '' } elseif ($lvPlayers.Items.Count -eq 0) { 'Nobody connected yet.' } else { 'Updates every 2 seconds.' }
    }

    function Invoke-Busy([scriptblock]$Work) {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try { & $Work } catch { [void](Show-Msg "Error: $($_.Exception.Message)" 'Error') }
        finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default; Update-ServerTab }
    }

    function Start-FromPanel {
        $cur = Get-Settings
        [void](Invoke-ApplySettings $cur)
        $res = Start-AcServer $cur
        if (-not $res.Ok) { [void](Show-Msg $res.Message 'Error') }
    }

    function Send-Panel([string]$Text) {
        try { Send-PluginCommand (Get-Settings) $Text } catch { [void](Show-Msg "Could not reach the chat plugin: $($_.Exception.Message)" 'Error') }
    }

    $btnPower.add_Click({
        if (-not $script:serverRunning) { Invoke-Busy { Start-FromPanel }; return }
        if ($lvPlayers.Items.Count -gt 0) {
            if ((Show-Msg "$($lvPlayers.Items.Count) player(s) are connected. Stop the server anyway?" 'Question' 'YesNo') -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
        Invoke-Busy { [void](Stop-AcServer) }
    })
    $btnRestart.add_Click({
        if ($lvPlayers.Items.Count -gt 0) {
            if ((Show-Msg "$($lvPlayers.Items.Count) player(s) are connected and will be dropped. Restart anyway?" 'Question' 'YesNo') -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
        Invoke-Busy { [void](Stop-AcServer); Start-FromPanel }
    })
    $btnCopyAddr.add_Click({ Update-JoinAddress -Force; Copy-Text $script:joinAddr $btnCopyAddr })
    $btnCopyInvite.add_Click({ Copy-Text (Get-InviteText (Get-Settings)) $btnCopyInvite })
    $btnGuide.add_Click({ $tabs.SelectedTab = $pgStart })
    foreach ($rb in $script:sessRadios.Values) {
        $rb.add_CheckedChanged({
            param($sender, $e)
            if ($script:suppressSess -or -not $sender.Checked) { return }
            $script:pendingSess = [string]$sender.Tag
            Update-SessionUI $script:lastState
        })
    }
    $btnCancelSess.add_Click({ Clear-SessionPick; Update-SessionUI $script:lastState })
    $btnConfirmSess.add_Click({
        $k = $script:pendingSess
        if (-not $k) { return }
        $st = $script:lastState
        $live = $script:sessOptions[(Get-LiveSessionKey $st)].Label
        $n = @($st.players | Where-Object { $_ }).Count
        $what = if ($k -eq 'restart') { "Restart the current session ($live) from the beginning?" } else { "Switch the server from $live to $($script:sessOptions[$k].Label) now?" }
        $who = if ($n -gt 0) { "`n`n$n player(s) connected. They stay connected and are moved over; the current session ends for everyone." } else { "`n`nNobody is connected right now." }
        if ((Show-Msg "$what$who" 'Question' 'YesNo') -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        Send-Panel $script:sessOptions[$k].Cmd
        $wait = if ($k -eq 'restart') { 4 } else { 25 }
        $script:switching = @{ Key = $k; Until = (Get-Date).AddSeconds($wait) }
        Clear-SessionPick
        Update-SessionUI $st
    })
    $btnSetLimit.add_Click({ Send-Panel "!limit $([int]$numLiveLimit.Value)"; $numInc.Value = $numLiveLimit.Value })
    $sayAction = { $t = $txtSay.Text.Trim(); if ($t) { Send-Panel ($t.TrimStart('!')); $txtSay.Clear() } }
    $btnSay.add_Click($sayAction)
    $txtSay.add_KeyDown({ param($sender, $e) if ($e.KeyCode -eq 'Enter') { $e.SuppressKeyPress = $true; & $sayAction } })
    $btnKick.add_Click({
        if ($lvPlayers.SelectedItems.Count -eq 0) { [void](Show-Msg 'Select a player in the list first.' 'Warning'); return }
        $it = $lvPlayers.SelectedItems[0]
        if ((Show-Msg "Kick $($it.Text)?" 'Question' 'YesNo') -eq [System.Windows.Forms.DialogResult]::Yes) { Send-Panel "!kick #$($it.Tag)" }
    })

    $penAction = {
        param($sender, $e)
        if ($lvPlayers.SelectedItems.Count -eq 0) { [void](Show-Msg 'Select a player in the list first.' 'Warning'); return }
        if (-not $script:lastState -or $script:lastState.sessionType -ne 3) { [void](Show-Msg 'Penalty laps only work during a race.' 'Warning'); return }
        Send-Panel "!penalty #$($lvPlayers.SelectedItems[0].Tag) $(if ($sender -eq $btnPenAdd) { 1 } else { -1 })"
    }
    $btnPenAdd.add_Click($penAction); $btnPenSub.add_Click($penAction)

    # =================================================================== GETTING STARTED TAB
    $script:parent = $pgStart
    $okColor = $green
    $badColor = [System.Drawing.Color]::DarkRed
    $small = New-Object System.Drawing.Font('Segoe UI', 9)

    $h = Add-Ctl Label 12 10 360 22 '1. Set up this PC  (one time)'; $h.Font = $bold
    $btnRecheck = Add-Ctl Button 386 6 96 28 'Re-check'

    function Add-Step([int]$Y, [string]$Title, [string]$Body, [switch]$WithStatus) {
        $t = Add-Ctl Label 12 $Y 470 22 $Title; $t.Font = $bold
        $st = $null
        $by = $Y + 22
        if ($WithStatus) { $st = Add-Ctl Label 12 $by 470 22 ''; $by += 22 }
        $b = Add-Ctl Label 12 $by 470 40 $Body; $b.ForeColor = $gray
        return @{ Status = $st; Body = $b; Next = $by + 42 }
    }

    $s1 = Add-Step 40 'Step 1  -  Tailscale on this PC' 'Install Tailscale and sign in. Your PC gets a 100.x address that friends connect to.' -WithStatus
    $stTs = $s1.Status
    $btnGetTs = Add-Ctl Button 12 $s1.Next 170 28 'Download Tailscale'

    $s2 = Add-Step 162 'Step 2  -  Windows Firewall' 'Lets friends in on the server ports, only from Tailscale (100.x) addresses. Windows asks for admin once.' -WithStatus
    $stFw = $s2.Status
    $btnFw = Add-Ctl Button 12 $s2.Next 170 28 'Run firewall setup'

    $s3 = Add-Step 284 'Step 3  -  Share this PC with each friend' ''
    $stShare = $s3.Body
    $btnShare = Add-Ctl Button 12 $s3.Next 230 28 'Open Tailscale machines page'

    $s4 = Add-Step 384 'Step 4  -  Limit friends to the AC ports (recommended)' 'Access controls: friends (autogroup:shared) only get ports 9600 + 8081 on this PC. Copy the rules and paste them in.'
    $btnCopyRules = Add-Ctl Button 12 $s4.Next 170 28 'Copy access rules'
    $btnOpenAcl = Add-Ctl Button 188 $s4.Next 200 28 'Open access controls page'

    $s5 = Add-Step 484 'Step 5  -  Start the server and send the invite' 'Start it on the Server tab, then send the invite on the right, plus the share link from step 3.'
    $btnGoServer = Add-Ctl Button 12 $s5.Next 170 28 'Go to Server tab'
    $h = Add-Ctl Label 500 10 486 22 '2. Invite friends'; $h.Font = $bold
    $lblInvNote = Add-Ctl Label 500 34 486 40 'Copy this and send it to anyone new. It updates automatically with your current address, track and cars.'
    $lblInvNote.ForeColor = $gray
    $txtInvite = Add-Ctl TextBox 500 76 486 434
    $txtInvite.Multiline = $true; $txtInvite.ReadOnly = $true; $txtInvite.ScrollBars = 'Vertical'; $txtInvite.WordWrap = $true
    $txtInvite.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $txtInvite.BackColor = [System.Drawing.Color]::White
    $btnStartCopyInvite = Add-Ctl Button 500 518 190 34 'Copy invite message'
    $btnStartCopyInvite.Font = $bold
    $btnStartCopyAddr = Add-Ctl Button 696 518 140 34 'Copy address only'
    $btnOpenFriends = Add-Ctl Button 842 518 144 34 'Open friends file'
    $btnBoardZip = Add-Ctl Button 500 556 190 30 'Leaderboard app...'
    $lblBoard = Add-Ctl Label 698 562 288 22 'Live race score, shown inside the game.'
    $lblBoard.ForeColor = $gray
    $lblInvFoot = Add-Ctl Label 500 592 486 34 'New friends also need your Tailscale share link (step 3). Send both.'
    $lblInvFoot.ForeColor = [System.Drawing.Color]::DarkOrange

    function Get-AccessRulesText {
        $cur = Get-Settings
        $a = Get-TailscaleIp
        if (-not $a) { $a = '<this PC''s 100.x address>' }
        $tcp = (@([string]$cur.tcpPort, [string]$cur.httpPort) | Select-Object -Unique | ForEach-Object { "`"tcp:$_`"" }) -join ', '
@"
"grants": [
  // Me and my own devices: full access
  { "src": ["autogroup:member"], "dst": ["*"], "ip": ["*"] },

  // Friends I shared this PC with: only the Assetto Corsa server ports
  { "src": ["autogroup:shared"], "dst": ["$a"], "ip": [$tcp, "udp:$($cur.udpPort)"] }
],
"@
    }

    function Update-StartTab {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            $cur = Get-Settings
            $chk = Get-HostChecks $cur
            $script:hostChecks = $chk
            if ($chk.TailscaleIp) {
                $stTs.Text = "[OK]  Connected  -  this PC is $($chk.TailscaleIp)  ($($chk.HostName))"; $stTs.ForeColor = $okColor
            } elseif ($chk.TailscaleInstalled) {
                $stTs.Text = '[!]  Installed but not connected - open Tailscale from the tray and sign in'; $stTs.ForeColor = $badColor
            } else {
                $stTs.Text = '[!]  Not installed'; $stTs.ForeColor = $badColor
            }
            $btnGetTs.Visible = -not $chk.TailscaleIp
            if ($chk.FirewallReady) { $stFw.Text = '[OK]  Firewall rules are in place'; $stFw.ForeColor = $okColor; $btnFw.Text = 'Run again' }
            else { $stFw.Text = '[!]  Not set up yet - friends will be blocked'; $stFw.ForeColor = $badColor; $btnFw.Text = 'Run firewall setup' }
            $stShare.Text = "Machines > '...' next to $($chk.HostName) > Share... > send the link. They accept with their own free Tailscale account."
            $txtInvite.Text = (Get-InviteText $cur) -replace "`r?`n", "`r`n"
            Update-JoinAddress -Force
            $btnStartCopyAddr.Enabled = [bool]$script:joinAddr
        } catch {
            $txtInvite.Text = "Could not build the invite: $($_.Exception.Message)"
        } finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
    }

    $btnRecheck.add_Click({ Update-StartTab })
    $btnGetTs.add_Click({ Start-Process 'https://tailscale.com/download' })
    $btnFw.add_Click({
        $bat = Join-Path $Root 'Setup Firewall (run once).bat'
        if (Test-Path -LiteralPath $bat) { Start-Process -FilePath $bat; [void](Show-Msg 'Approve the Windows admin prompt, wait for "Firewall rules added", then click Re-check here.') }
    })
    $btnShare.add_Click({ Start-Process 'https://login.tailscale.com/admin/machines' })
    $btnCopyRules.add_Click({ Copy-Text (Get-AccessRulesText) $btnCopyRules; $script:rulesCopied = $true })
    $btnOpenAcl.add_Click({ Start-Process 'https://login.tailscale.com/admin/acls' })
    $btnBoardZip.add_Click({
        try {
            $zip = Export-LeaderboardApp
            $dst = Install-LeaderboardApp (Get-Settings).acPath
            Start-Process explorer.exe -ArgumentList "/select,`"$zip`""
            [void](Show-Msg "Send `"$(Split-Path $zip -Leaf)`" to your friends. They drag it onto Content Manager and install it.`n`nIt is also installed in your own game. In the race, open GridKeeper Leaderboard from the app bar on the right. Needs Custom Shaders Patch.")
        } catch { [void](Show-Msg "Could not prepare the leaderboard app: $($_.Exception.Message)" 'Error') }
    })
    $btnGoServer.add_Click({ $tabs.SelectedTab = $pgServer })
    $btnStartCopyInvite.add_Click({ $cur = Get-Settings; $txtInvite.Text = (Get-InviteText $cur) -replace "`r?`n", "`r`n"; Copy-Text $txtInvite.Text $btnStartCopyInvite })
    $btnStartCopyAddr.add_Click({ Update-JoinAddress -Force; Copy-Text $script:joinAddr $btnStartCopyAddr })
    $btnOpenFriends.add_Click({ if (Test-Path -LiteralPath $FriendsFile) { Start-Process notepad.exe -ArgumentList "`"$FriendsFile`"" } })

    # =================================================================== LOGS TAB
    $script:parent = $pgLogs
    [void](Add-Ctl Label 8 13 34 20 'Log:')
    $cmbLog = Add-Ctl ComboBox 44 10 190 24; $cmbLog.DropDownStyle = 'DropDownList'
    [void]$cmbLog.Items.AddRange(@('Server output', 'Chat plugin', 'Server errors'))
    $cmbLog.SelectedIndex = 0
    [void](Add-Ctl Label 248 13 40 20 'Filter:')
    $txtFilter = Add-Ctl TextBox 290 10 160 24
    $chkAuto = Add-Ctl CheckBox 464 11 120 24 'Auto-refresh'; $chkAuto.Checked = $true
    $chkFollow = Add-Ctl CheckBox 590 11 140 24 'Follow newest'; $chkFollow.Checked = $true
    $btnLogRefresh = Add-Ctl Button 746 8 76 28 'Refresh'
    $btnLogFolder = Add-Ctl Button 830 8 156 28 'Open logs folder'
    $txtLog = Add-Ctl TextBox 8 42 978 554
    $txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Both'; $txtLog.WordWrap = $false
    $txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
    $txtLog.BackColor = [System.Drawing.Color]::White
    $lblLogPath = Add-Ctl Label 8 600 978 20 ''
    $lblLogPath.ForeColor = $gray
    $script:logSig = ''

    function Get-LogPath {
        switch ($cmbLog.SelectedIndex) {
            0 {
                $cur = Join-Path $ServerDir 'logs\current.txt'
                if (Test-Path -LiteralPath $cur) { return ([IO.File]::ReadAllText($cur)).Trim() }
                return $null
            }
            1 { return (Join-Path $ServerDir 'logs\plugin.log') }
            2 {
                $f = Get-ChildItem -LiteralPath (Join-Path $ServerDir 'logs\error') -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if ($f) { return $f.FullName }
                return $null
            }
        }
    }

    function Update-Logs([switch]$Force) {
        $path = Get-LogPath
        if (-not $path -or -not (Test-Path -LiteralPath $path)) {
            $txtLog.Text = '(no log yet - start the server first)'; $lblLogPath.Text = ''; $script:logSig = ''; return
        }
        $fi = Get-Item -LiteralPath $path
        $sig = "$path|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)|$($txtFilter.Text)"
        if (-not $Force -and $sig -eq $script:logSig) { return }
        $script:logSig = $sig
        $text = Read-Tail $path
        $lines = $text -split "\r?\n"
        $f = $txtFilter.Text.Trim()
        if ($f) { $lines = @($lines | Where-Object { $_.IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
        if ($lines.Count -gt 3000) { $lines = $lines[($lines.Count - 3000)..($lines.Count - 1)] }
        if ($lines.Count -eq 0 -or ($lines.Count -eq 1 -and -not $lines[0])) { $lines = @(if ($f) { "(no lines containing '$f')" } else { '(log is empty)' }) }
        $txtLog.Text = $lines -join "`r`n"
        if ($chkFollow.Checked) { $txtLog.SelectionStart = $txtLog.TextLength; $txtLog.ScrollToCaret() }
        $lblLogPath.Text = "$path   ($([Math]::Round($fi.Length / 1KB)) KB, updated $($fi.LastWriteTime.ToString('HH:mm:ss')))"
    }

    $cmbLog.add_SelectedIndexChanged({ Update-Logs -Force })
    $txtFilter.add_TextChanged({ Update-Logs -Force })
    $btnLogRefresh.add_Click({ Update-Logs -Force })
    $btnLogFolder.add_Click({ Start-Process explorer.exe -ArgumentList "`"$(Join-Path $ServerDir 'logs')`"" })

    # =================================================================== SAVE (setup tab)
    $btnSave.add_Click({
        try {
            if (-not $script:selTrackKey) { [void](Show-Msg 'Pick a track first.' 'Warning'); return }
            if ($script:checked.Count -eq 0) { [void](Show-Msg 'Tick at least one car.' 'Warning'); return }

            $cur = Get-Settings
            $parts = $script:selTrackKey.Split('|')
            $cur.track = $parts[0]
            $cur.layout = $parts[1]
            $cur.cars = @($script:checked.ToArray())
            $name = $txtName.Text.Trim(); if (-not $name) { $name = 'GridKeeper Server' }
            $cur.serverName = $name
            $cur.password = $txtPw.Text.Trim()
            $cur.maxClients = [int]$numMax.Value
            $cur.mode = $script:selMode
            $cur.practiceMinutes = [int]$numPrac.Value
            $cur.qualifyMinutes = [int]$numQual.Value
            if ($cmbRaceBy.SelectedIndex -eq 1) { $cur.raceMinutes = [int]$numRace.Value }
            else { $cur.raceMinutes = 0; $cur.raceLaps = [int]$numRace.Value }
            $cur.timeOfDay = [string]$cmbTime.SelectedItem
            $cur.weather = [string]$cmbWeather.SelectedItem
            $cur.damage = [int]$numDmg.Value
            $cur.raceIncidentLimit = [int]$numInc.Value
            foreach ($k in @($script:endu.Keys)) { $cur[$k] = $script:endu[$k] }

            $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            $r = Invoke-ApplySettings $cur
            Save-Settings $cur
            $lblSetupNote.Text = 'If the server is running, Save asks before restarting it.'
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $numLiveLimit.Value = [Math]::Min(99, [int]$cur.raceIncidentLimit)

            $msg = "Saved.`n`nTrack: $($r.Track.Name)`nCars: $(($r.Cars | ForEach-Object { $_.Name }) -join ', ')`nPlayer slots: $($r.Slots)"
            if ($r.Capped) { $msg += "  (this track only has $($r.Track.Pitboxes) pit boxes)" }
            if ($r.Dropped.Count -gt 0) { $msg += "`n`nNot enough slots for: $(($r.Dropped | ForEach-Object { $_.Name }) -join ', ')" }

            $running = @(Get-ServerProcess).Count -gt 0
            if ($running) {
                $ans = Show-Msg "$msg`n`nThe server is running. Restart it now to switch?`n(Anyone connected will be dropped and can rejoin.)" 'Question' 'YesNo'
            } else {
                $ans = Show-Msg "$msg`n`nStart the server now?" 'Question' 'YesNo'
            }
            if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
                Invoke-Busy { if ($running) { [void](Stop-AcServer) }; Start-FromPanel }
                $tabs.SelectedTab = $pgServer
            }
        } catch {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            [void](Show-Msg "Could not save: $($_.Exception.Message)" 'Error')
        }
    })

    # =================================================================== timer + start
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.add_Tick({
        try {
            if ($tabs.SelectedTab -eq $pgServer) { Update-ServerTab }
            elseif ($tabs.SelectedTab -eq $pgLogs -and $chkAuto.Checked) { Update-Logs }
            elseif ($tabs.SelectedTab -eq $pgStart) { Update-JoinAddress }
        } catch { }
    })
    $tabs.add_SelectedIndexChanged({
        if ($tabs.SelectedTab -eq $pgServer) { Update-ServerTab }
        elseif ($tabs.SelectedTab -eq $pgLogs) { Update-Logs -Force }
        elseif ($tabs.SelectedTab -eq $pgStart) { Update-StartTab }
    })

    Update-TrackList
    Update-CarList
    Update-TrackLabel
    Update-ServerTab
    $form.Add_Shown({
        # Launched from a hidden PowerShell, Windows may not give us focus: pop to the front once.
        $form.TopMost = $true; $form.Activate(); $form.BringToFront(); $form.TopMost = $false
        Write-PanelLog 'window shown'
        if ($script:readyEvent) { [void]$script:readyEvent.Set() }
        if ($trackList.SelectedIndex -ge 0) { $trackList.TopIndex = [Math]::Max(0, $trackList.SelectedIndex - 5) }
        # First run / something missing: open on the setup guide instead of the Server tab.
        $fwOk = (Get-HostChecks (Get-Settings)).FirewallReady
        if (-not $script:joinAddr -or -not $fwOk) { $tabs.SelectedTab = $pgStart }
        $timer.Start()
    })
    $form.Add_FormClosed({ $timer.Stop() })
    if ($script:identity) {
        try { [void]$script:identity.GetMethod('SetWindow').Invoke($null, @($form.Handle, [string]$exePath)) } catch { Write-PanelLog "taskbar identity: $($_.Exception.Message)" }
    }
    [void]$form.ShowDialog()
} catch {
    Write-PanelLog "ERROR: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    if ($script:readyEvent) { [void]$script:readyEvent.Set() }
    [void](Show-Msg "Something went wrong:`n`n$($_.Exception.Message)" 'Error')
}
