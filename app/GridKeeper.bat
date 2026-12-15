@echo off
rem  GridKeeper - one launcher for your Assetto Corsa server.
rem    Double-click              = rebuild GridKeeper.exe, then open it
rem    GridKeeper.bat start      = start the server   (also: stop, restart, status, copy, invite)
rem    GridKeeper.bat console    = text menu in this window
if not "%~1"=="" goto command

title GridKeeper
echo Building GridKeeper.exe...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\build.ps1"
if errorlevel 1 goto nobuild
start "" "%~dp0GridKeeper.exe"
exit /b 0

:nobuild
rem  The panel does not need the exe. Keep using launch.ps1 here, not "start powershell": that fails
rem  when Windows Terminal is the default terminal (see launch.ps1).
echo.
echo GridKeeper.exe could not be rebuilt (see above). Opening the panel without it...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\launch.ps1"
timeout /t 8 >nul
exit /b 1

:command
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\control.ps1" %*
