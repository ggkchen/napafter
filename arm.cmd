@echo off
rem Launcher for napafter.ps1 - handles execution policy and paths with
rem spaces. Pass-through args: arm.cmd -DryRun -IdleMinutes 15 ...
title NAPAFTER
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0napafter.ps1" %*
echo.
echo napafter exited (code %ERRORLEVEL%). If this was unexpected, read the
echo message above (or run: napafter.ps1 -Status) before assuming the PC
echo will sleep itself.
pause
