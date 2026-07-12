@echo off
rem Launch napafter with a system-tray icon (no console window to keep open).
rem Right-click the tray icon to disarm. Pass-through args: tray.cmd -IdleMinutes 15 ...
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0napafter.ps1" -Tray %*
