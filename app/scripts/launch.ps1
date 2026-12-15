# GridKeeper - opens the GridKeeper panel (scripts\panel.ps1) with no console window.
# Run by "GridKeeper.bat" when GridKeeper.exe cannot be built. Keep this file ASCII-only.
#
# Why not just "start powershell ... -WindowStyle Hidden" in the .bat?  When Windows Terminal is the
# default terminal, a double-clicked .bat is handed over to Terminal, and a console program started
# with "start" during that hand-over often dies before it runs - so the panel sometimes never appeared.
# Starting PowerShell with CreateNoWindow gives it no console window at all, so Terminal is never involved.

$root  = Split-Path -Parent $PSScriptRoot
$panel = Join-Path $PSScriptRoot 'panel.ps1'
$log   = Join-Path $root 'server\logs\panel.log'

try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName         = Join-Path $PSHOME 'powershell.exe'
    $psi.Arguments        = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}"' -f $panel
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute  = $false
    $psi.CreateNoWindow   = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    try { Add-Content -LiteralPath $log -Value ('{0:yyyy-MM-dd HH:mm:ss} launcher started the panel (pid {1})' -f (Get-Date), $p.Id) } catch { }
} catch {
    $msg = $_.Exception.Message
    try { Add-Content -LiteralPath $log -Value ('{0:yyyy-MM-dd HH:mm:ss} launcher FAILED: {1}' -f (Get-Date), $msg) } catch { }
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show("GridKeeper could not open its panel:`n`n$msg`n`nDetails: $log", 'GridKeeper', 'OK', 'Error')
    exit 1
}
