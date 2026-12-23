@echo off
rem Opens Freedom Blocker in a visible PowerShell window (as administrator) that stays
rem open, so any error message can be read. Use this if the normal launcher shows nothing.
powershell.exe -NoProfile -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoExit','-NoProfile','-STA','-ExecutionPolicy','Bypass','-File','\"%~dp0FreedomBlocker.ps1\"'"
