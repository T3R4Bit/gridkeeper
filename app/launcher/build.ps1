# Builds ..\GridKeeper.exe (with the logo) using the C# compiler that ships with Windows.
$root = Split-Path -Parent $PSScriptRoot
$csc = @('Framework64', 'Framework') | ForEach-Object { Join-Path $env:SystemRoot "Microsoft.NET\$_\v4.0.30319\csc.exe" } |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $csc) { throw 'the Windows C# compiler (csc.exe) was not found' }
$new = Join-Path $PSScriptRoot 'GridKeeper.new.exe'      # swapped in only if the build works
$result = & $csc /nologo /target:winexe /optimize+ /reference:System.Windows.Forms.dll /reference:System.Drawing.dll `
    "/win32icon:$root\branding\gridkeeper.ico" "/out:$new" "$PSScriptRoot\GridKeeper.cs"
if ($LASTEXITCODE -ne 0) { throw "csc failed: $result" }
Move-Item -LiteralPath $new -Destination "$root\GridKeeper.exe" -Force -ErrorAction Stop
