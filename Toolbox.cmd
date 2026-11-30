@echo off
rem Double-click launcher for the file-share copy. Execution policy bypass applies to this process only.
powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0Launch.ps1" %*
