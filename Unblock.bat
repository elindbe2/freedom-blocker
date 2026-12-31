<# :
@echo off
rem Ends any block from any version of Freedom Blocker, then says what it found.
rem This first part only starts the PowerShell below it.
title Unblock
set "FB_SELF=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ". ([scriptblock]::Create([IO.File]::ReadAllText($env:FB_SELF)))"
if "%errorlevel%"=="7" exit /b 0
echo.
pause
exit /b 0
#>
$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    try { Start-Process -FilePath $env:FB_SELF -Verb RunAs -ErrorAction Stop; exit 7 }
    catch { 'Nothing was changed, because Windows was not given permission. Run this again and choose Yes.'; exit 1 }
}
$found = 0
function Did($text) { $script:found++; "  - $text" }
function Attempt($what, [scriptblock]$do) { try { & $do } catch { "  ! $what failed: $($_.Exception.Message)" } }

'Looking for blocks...'

# The current version: a Windows service.
$service = Get-WmiObject Win32_Service -Filter "Name='FreedomBlocker'"
if ($service) {
    Attempt 'Removing the app' {
        $exe = if ($service.PathName -match '^"([^"]+)"') { $matches[1] } else { ($service.PathName -split '\.exe')[0] + '.exe' }
        if (Test-Path -LiteralPath $exe) {
            $p = Start-Process -FilePath $exe -ArgumentList 'uninstall --yes --force' -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "it stopped with code $($p.ExitCode)" }
        } else {
            & sc.exe delete FreedomBlocker | Out-Null
        }
        Did 'Removed Freedom Blocker (the version with the yellow page)'
    }
}

# The older version: a scheduled task that puts the block back every minute.
& schtasks.exe /Query /TN FreedomBlockerEnforcer 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0) {
    & schtasks.exe /End /TN FreedomBlockerEnforcer 2>&1 | Out-Null
    & schtasks.exe /Delete /TN FreedomBlockerEnforcer /F 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Did 'Removed the older version''s hidden task, which put the block back every minute' }
    else { '  ! The older version''s hidden task could not be removed' }
}
Get-WmiObject Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'FreedomBlocker\.ps1' } |
    ForEach-Object { $id = $_.ProcessId; Attempt 'Closing the older version' { Stop-Process -Id $id -Force -ErrorAction Stop; Did 'Closed the older version' } }
if (Test-Path 'HKLM:\SOFTWARE\Classes\freedomblocker') {
    Attempt 'Removing old bookmark links' { Remove-Item 'HKLM:\SOFTWARE\Classes\freedomblocker' -Recurse -Force -ErrorAction Stop; Did 'Removed the older version''s bookmark links' }
}
$data = Join-Path $env:ProgramData 'FreedomBlocker'
if (Test-Path -LiteralPath $data) {
    Attempt 'Setting old settings aside' {
        $aside = 'FreedomBlocker-old-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Rename-Item -LiteralPath $data -NewName $aside -ErrorAction Stop
        Did "Set the old settings aside in $env:ProgramData\$aside"
    }
}

# What either version leaves in the hosts file. Everything else in the file stays.
$hostsFile = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$rest = @()
Attempt 'Cleaning the hosts file' {
    if (-not (Test-Path -LiteralPath $hostsFile)) { return }
    $bytes = [Text.Encoding]::GetEncoding(28591)   # keeps every byte as it is
    $text = [IO.File]::ReadAllText($hostsFile, $bytes)
    $inside = $false; $gone = 0
    $kept = foreach ($line in ($text -split '(?<=\n)')) {
        $t = $line.Trim()
        if ($t -like '# >>> FreedomBlocker BEGIN*' -or $t -like '# >>> Freedom Blocker*') { $inside = $true; continue }
        if ($t -like '# <<< FreedomBlocker END*' -or $t -like '# <<< Freedom Blocker*') { $inside = $false; continue }
        if ($inside -and $t -match '^(0\.0\.0\.0|::1?|192\.0\.2\.66)\s') { $gone++; continue }
        $inside = $false
        $line
    }
    $new = -join $kept
    if ($new -ne $text) {
        Copy-Item -LiteralPath $hostsFile -Destination "$hostsFile.before-unblock" -Force
        Set-ItemProperty -LiteralPath $hostsFile -Name IsReadOnly -Value $false
        [IO.File]::WriteAllText($hostsFile, $new, $bytes)
        Did "Took $gone blocked addresses out of the Windows hosts file"
    }
    $script:rest = @($new -split '\r?\n' | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' -and $_ -notmatch '\slocalhost\s*$' })
}
Attempt 'Removing firewall rules' {
    $rules = @(Get-NetFirewallRule -DisplayName 'Freedom Blocker*' -ErrorAction SilentlyContinue)
    if ($rules.Count) { $rules | Remove-NetFirewallRule -ErrorAction Stop; Did "Removed $($rules.Count) firewall rules" }
}
& ipconfig.exe /flushdns | Out-Null

if (-not $found) { '  - Nothing from Freedom Blocker was found on this PC' }
''
'Now:'
$to = try { @([Net.Dns]::GetHostAddresses('www.youtube.com') | ForEach-Object { "$_" }) } catch { @() }
$blocked = -not $to.Count -or ($to | Where-Object { $_ -match '^(0\.0\.0\.0|::1?|127\.|192\.0\.2\.66$)' })
if ($to.Count) { "  www.youtube.com goes to $(($to | Select-Object -First 2) -join ', ')" } else { '  www.youtube.com could not be looked up' }
if ($rest.Count) { "  Other entries in the hosts file ($($rest.Count)):"; $rest | Select-Object -First 8 | ForEach-Object { "    $_" } }
$others = @(Get-Process | Where-Object { $_.ProcessName -match 'freedom|coldturkey|cold turkey|focusme|selfcontrol|qustodio|netnanny|covenant' } |
    Select-Object -ExpandProperty ProcessName -Unique)
if ($others.Count) { "  Other blockers running: $($others -join ', ')" }
''
if ($blocked) { 'Something on this PC is STILL blocking YouTube. Please send a screenshot of this window.' }
elseif ($found) { 'DONE. The block is off. Close every browser window, then open YouTube again.' }
else { 'Windows is not blocking YouTube. If it still will not open, look for a browser extension such as StayFocusd, and send a screenshot of this window.' }
exit 0
