# Opens the AC server ports in Windows Firewall, but ONLY for Tailscale addresses.
# Needs admin: re-launches itself elevated (Windows will show a UAC prompt).
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

. "$PSScriptRoot\common.ps1"
try {
    $s = Get-Settings
    $exe = Join-Path $ServerDir 'acServer.exe'
    $group = 'AC Server (Tailscale)'
    $tailnet = @('100.64.0.0/10', 'fd7a:115c:a1e0::/48')   # Tailscale's IPv4 and IPv6 ranges

    # Remove our old rules plus any allow/block rules Windows auto-created for this exe
    # (e.g. if someone clicked Cancel on the "allow access" popup).
    Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue |
        Where-Object { $_.Program -ieq $exe } |
        Get-NetFirewallRule | Remove-NetFirewallRule

    $tcpPorts = @([string]$s.tcpPort, [string]$s.httpPort) | Select-Object -Unique
    New-NetFirewallRule -DisplayName 'AC Server TCP (Tailscale only)' -Group $group -Direction Inbound -Action Allow `
        -Program $exe -Protocol TCP -LocalPort $tcpPorts -RemoteAddress $tailnet -Profile Any | Out-Null
    New-NetFirewallRule -DisplayName 'AC Server UDP (Tailscale only)' -Group $group -Direction Inbound -Action Allow `
        -Program $exe -Protocol UDP -LocalPort ([string]$s.udpPort) -RemoteAddress $tailnet -Profile Any | Out-Null

    Write-Host ''
    Write-Host 'Firewall rules added:' -ForegroundColor Green
    Get-NetFirewallRule -Group $group | ForEach-Object {
        $pf = $_ | Get-NetFirewallPortFilter
        Write-Host ("  {0}  ->  {1} port(s) {2}" -f $_.DisplayName, $pf.Protocol, ($pf.LocalPort -join ','))
    }
    Write-Host ''
    Write-Host 'Only devices on your Tailscale network (100.x.x.x) can reach the server.'
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
Write-Host ''
Read-Host 'Press Enter to close'
