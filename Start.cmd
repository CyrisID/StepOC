@echo off
rem ZenStep starten (fordert Administratorrechte an)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ZenStep.ps1"
