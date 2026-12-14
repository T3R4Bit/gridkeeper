@echo off
rem  GridKeeper - one launcher for your Assetto Corsa server.
rem    Double-click              = open the GridKeeper panel
rem    GridKeeper.bat start      = start the server   (also: stop, restart, status, copy, invite)
rem    GridKeeper.bat console    = text menu in this window
if "%~1"=="" start "GridKeeper" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0scripts\panel.ps1"
if not "%~1"=="" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\control.ps1" %*
