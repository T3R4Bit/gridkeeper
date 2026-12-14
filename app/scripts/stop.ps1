. "$PSScriptRoot\common.ps1"

try {
    $msg = Stop-AcServer
    Write-Host ''
    Write-Host $msg -ForegroundColor Green
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
