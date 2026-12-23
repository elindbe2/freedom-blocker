@echo off
rem Removes Freedom Blocker completely, ENDING ANY RUNNING SESSION.
rem Deliberately a bit tedious, so it isn't an easy escape hatch.
net session >nul 2>&1
if errorlevel 1 (
  echo Right-click this file and choose "Run as administrator".
  pause
  exit /b 1
)
echo This ends any blocking session early and removes Freedom Blocker.
set /p CONFIRM=Type "I give up on focus" to continue: 
if /i not "%CONFIRM%"=="I give up on focus" (
  echo Cancelled. Good choice.
  pause
  exit /b 0
)
schtasks /delete /tn FreedomBlockerEnforcer /f >nul 2>&1
reg delete "HKLM\SOFTWARE\Classes\freedomblocker" /f >nul 2>&1
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
  "$h=\"$env:SystemRoot\System32\drivers\etc\hosts\"; $out=@(); $in=$false;" ^
  "foreach($l in [IO.File]::ReadAllLines($h)){ if($l.StartsWith('# >>> FreedomBlocker BEGIN')){$in=$true;continue}; if($l.StartsWith('# <<< FreedomBlocker END')){$in=$false;continue}; if(-not $in){$out+=$l} };" ^
  "[IO.File]::WriteAllLines($h,$out); Remove-Item \"$env:ProgramData\FreedomBlocker\" -Recurse -Force -ErrorAction SilentlyContinue"
ipconfig /flushdns >nul
echo Done. All blocks removed.
pause
