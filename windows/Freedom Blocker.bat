@echo off
rem Double-click this to open Freedom Blocker. It asks for admin rights
rem because it edits the hosts file and creates a scheduled task.
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0FreedomBlocker.ps1"
