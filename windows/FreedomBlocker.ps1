<#
.SYNOPSIS
    Freedom Blocker - block distracting websites on Windows, in every browser, for a set time.

.DESCRIPTION
    Saved block lists, one-off sessions, recurring schedules (e.g. weekdays 9 to 12) and
    locked mode, all stored on this PC. No account, no server.

    Sites are blocked through the Windows hosts file, so every browser and app is covered.
    A SYSTEM scheduled task re-applies the block every minute and at boot, so editing the
    hosts file, switching browsers, rebooting or changing the clock doesn't end a block early.

    Run with no arguments to open the window. The scheduled task calls it with -Enforce.

.PARAMETER Enforce
    Used by the scheduled task: apply or lift blocks according to sessions and schedules.

.PARAMETER Status
    Print what is being blocked and exit.

.PARAMETER Url
    A freedomblocker:// link from a browser bookmark, e.g.
    freedomblocker://open  or  freedomblocker://start?lists=Social%20media&hours=1&locked=1
#>
[CmdletBinding()]
param(
    [switch]$Enforce,
    [switch]$Status,
    [string]$Url
)

$ErrorActionPreference = 'Stop'

# The window runs without a console, so an error would otherwise vanish silently:
# log it and show it in a message box.
trap {
    $detail = "$($_.Exception.Message)`n`nAt line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
    foreach ($dir in @((Join-Path $env:ProgramData 'FreedomBlocker'), $env:TEMP)) {
        try {
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Add-Content -Path (Join-Path $dir 'FreedomBlocker-error.log') -Value ("{0:u}  {1}" -f (Get-Date), $detail)
            break
        } catch { }
    }
    if (-not $Enforce -and -not $Status) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show("Freedom Blocker hit an error and couldn't open:`n`n$detail",
                'Freedom Blocker', 'OK', 'Error') | Out-Null
        } catch { }
    }
    exit 1
}

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------
$AppName      = 'Freedom Blocker'
$AppDir       = Join-Path $env:ProgramData 'FreedomBlocker'
$ConfigFile   = Join-Path $AppDir 'config.json'     # lists and schedules
$SessionsFile = Join-Path $AppDir 'sessions.json'   # one-off sessions
$ClockFile    = Join-Path $AppDir 'clock.json'      # tamper-resistant clock
$OldStateFile = Join-Path $AppDir 'session.json'    # version 1 format, migrated on read
$LogFile      = Join-Path $AppDir 'enforcer.log'
$InstalledPs  = Join-Path $AppDir 'FreedomBlocker.ps1'
$HostsPath    = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$TaskName     = 'FreedomBlockerEnforcer'
$BeginMarker  = '# >>> FreedomBlocker BEGIN (managed automatically - edits are undone every minute)'
$EndMarker    = '# <<< FreedomBlocker END'
$DayNames     = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')

$PresetLists = @(
    @{ Name = 'Social media'; Sites = @('facebook.com', 'instagram.com', 'x.com', 'threads.net', 'tiktok.com', 'snapchat.com', 'linkedin.com', 'pinterest.com', 'bsky.app') }
    @{ Name = 'News'; Sites = @('cnn.com', 'foxnews.com', 'nytimes.com', 'washingtonpost.com', 'wsj.com', 'bbc.com', 'theguardian.com', 'news.google.com', 'drudgereport.com', 'dailywire.com') }
    @{ Name = 'Video & streaming'; Sites = @('youtube.com', 'netflix.com', 'twitch.tv', 'hulu.com', 'disneyplus.com', 'max.com', 'primevideo.com', 'rumble.com', 'kick.com') }
    @{ Name = 'Forums'; Sites = @('reddit.com', 'news.ycombinator.com', '4chan.org', 'quora.com', 'discord.com') }
    @{ Name = 'Shopping'; Sites = @('amazon.com', 'ebay.com', 'etsy.com', 'walmart.com', 'target.com', 'temu.com', 'shein.com', 'aliexpress.com') }
)

# Subdomains added for every site, since the hosts file has no wildcards.
$CommonPrefixes = @('www', 'm', 'mobile', 'old', 'new', 'web', 'touch', 'amp')

# Sister domains: blocking one blocks the others too, so the obvious workaround fails.
$Aliases = @{
    'x.com'         = @('twitter.com', 'mobile.twitter.com', 't.co')
    'twitter.com'   = @('x.com', 't.co')
    'youtube.com'   = @('youtu.be', 'youtube-nocookie.com', 'music.youtube.com', 'studio.youtube.com')
    'reddit.com'    = @('redd.it', 'i.redd.it', 'v.redd.it', 'np.reddit.com', 'sh.reddit.com')
    'facebook.com'  = @('fb.com', 'fb.me', 'messenger.com', 'fbcdn.net')
    'instagram.com' = @('instagr.am', 'cdninstagram.com')
    'tiktok.com'    = @('tiktokv.com', 'tiktokcdn.com', 'vm.tiktok.com')
    'linkedin.com'  = @('lnkd.in')
    'twitch.tv'     = @('clips.twitch.tv', 'player.twitch.tv')
    'netflix.com'   = @('nflxvideo.net')
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log([string]$Message) {
    try {
        if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 512KB) { Remove-Item $LogFile -Force }
        Add-Content -Path $LogFile -Value ("{0:u}  {1}" -f (Get-Date), $Message) -Encoding UTF8
    } catch { }
}

function ConvertTo-Domain([string]$Text) {
    # Accepts "https://www.Reddit.com/r/foo?x=1" and returns "reddit.com".
    $s = $Text.Trim().ToLowerInvariant()
    if (-not $s -or $s.StartsWith('#')) { return $null }
    $s = $s -replace '^[a-z][a-z0-9+.-]*://', ''   # scheme
    $s = $s -replace '^[^@/]*@', ''                  # user:pass@
    $s = ($s -split '[/?#]')[0]                      # path, query, fragment
    $s = $s -replace ':\d+$', ''                     # port
    $s = $s.Trim('.')
    $s = $s -replace '^\*\.', ''                     # *.example.com
    $s = $s -replace '^www\d*\.', ''
    if ($s -notmatch '^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$') { return $null }
    return $s
}

function Get-DomainsToBlock([string[]]$Sites) {
    $set = New-Object 'System.Collections.Generic.SortedSet[string]'
    foreach ($site in $Sites) {
        $d = ConvertTo-Domain $site
        if (-not $d) { continue }
        [void]$set.Add($d)
        foreach ($p in $CommonPrefixes) { [void]$set.Add("$p.$d") }
        if ($Aliases.ContainsKey($d)) {
            foreach ($a in $Aliases[$d]) {
                [void]$set.Add($a)
                # Add www./m. etc. only to bare domains like redd.it, not to i.redd.it.
                if (($a -split '\.').Count -eq 2) { foreach ($p in $CommonPrefixes) { [void]$set.Add("$p.$a") } }
            }
        }
    }
    return @($set)
}


function Read-Json([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

function Write-Json([string]$Path, $Object) {
    if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
    $tmp = "$Path.tmp"
    $Object | ConvertTo-Json -Depth 8 | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $Path -Force
}

function New-ShortId { [Guid]::NewGuid().ToString('N').Substring(0, 10) }

# ---------------------------------------------------------------------------
# Hosts file
# ---------------------------------------------------------------------------
function Read-HostsLines {
    if (-not (Test-Path $HostsPath)) { return @() }
    return @([IO.File]::ReadAllLines($HostsPath))
}

function Split-HostsFile {
    # Returns the user's own lines and the lines currently inside our block.
    $outside = New-Object System.Collections.Generic.List[string]
    $inside  = New-Object System.Collections.Generic.List[string]
    $inBlock = $false
    foreach ($line in Read-HostsLines) {
        if ($line.StartsWith('# >>> FreedomBlocker BEGIN')) { $inBlock = $true; continue }
        if ($line.StartsWith('# <<< FreedomBlocker END'))   { $inBlock = $false; continue }
        if ($inBlock) { $inside.Add($line) } else { $outside.Add($line) }
    }
    # Drop trailing blank lines we may have added before the block.
    while ($outside.Count -gt 0 -and [string]::IsNullOrWhiteSpace($outside[$outside.Count - 1])) {
        $outside.RemoveAt($outside.Count - 1)
    }
    return , @($outside.ToArray(), $inside.ToArray())
}

function Get-BlockLines([string[]]$Domains) {
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($d in $Domains) {
        $lines.Add("0.0.0.0 $d")
        $lines.Add(":: $d")
    }
    return $lines.ToArray()
}

function Write-HostsLines([string[]]$Lines) {
    $item = Get-Item $HostsPath -ErrorAction SilentlyContinue
    if ($item -and $item.IsReadOnly) { $item.IsReadOnly = $false }
    $text = ($Lines -join "`r`n") + "`r`n"
    for ($i = 1; $i -le 10; $i++) {
        try { [IO.File]::WriteAllText($HostsPath, $text, (New-Object Text.UTF8Encoding $false)); return }
        catch { if ($i -eq 10) { throw } Start-Sleep -Milliseconds 300 }
    }
}

function Clear-DnsCaches {
    try { Clear-DnsClientCache -ErrorAction Stop } catch { & ipconfig.exe /flushdns | Out-Null }
}

function Set-HostsBlock([string[]]$Domains) {
    # Writes the block only if it differs from what is there; returns $true if it changed.
    $parts   = Split-HostsFile
    $outside = $parts[0]; $inside = $parts[1]
    $wanted  = Get-BlockLines $Domains
    if ((@($inside) -join "`n") -eq (@($wanted) -join "`n")) { return $false }
    $new = @($outside) + @('', $BeginMarker) + @($wanted) + @($EndMarker)
    Write-HostsLines $new
    Clear-DnsCaches
    return $true
}

function Remove-HostsBlock {
    $parts = Split-HostsFile
    $all   = Read-HostsLines
    if ($all.Count -eq $parts[0].Count) { return $false }   # nothing of ours in the file
    Write-HostsLines $parts[0]
    Clear-DnsCaches
    return $true
}

# ---------------------------------------------------------------------------
# Scheduled task (runs as SYSTEM, enforces the block)
# ---------------------------------------------------------------------------
function Install-Enforcer {
    if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
    # SYSTEM runs a copy in ProgramData so moving or deleting the download doesn't break it.
    if ($PSCommandPath -and ($PSCommandPath -ne $InstalledPs)) {
        Copy-Item -Path $PSCommandPath -Destination $InstalledPs -Force
    }

    $psExe  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument (
        "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstalledPs`" -Enforce")

    # Every minute, every day, plus at boot and logon. The task deletes itself once no
    # session is left to finish and no schedule is on.
    $triggers = @(
        (New-ScheduledTaskTrigger -Daily -At (Get-Date).Date `
            -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 1)),
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -AtLogOn)
    )
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal `
        -Settings $settings -Description "$AppName - keeps blocked sites blocked until the session ends." `
        -Force | Out-Null
    try { Start-ScheduledTask -TaskName $TaskName } catch { }
}

function Uninstall-Enforcer {
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop } catch { }
}

# ---------------------------------------------------------------------------
# Tamper-resistant clock
# ---------------------------------------------------------------------------
# Block times are measured with the uptime counter, which changing the Windows clock
# doesn't affect. Setting the clock forward therefore doesn't end a block early.
# Small differences (normal clock sync) are absorbed at most once an hour; after a
# reboot the wall clock is trusted again, but time never moves backwards.
function Get-UptimeMs {
    $t = [int64][Environment]::TickCount
    if ($t -lt 0) { $t += 4294967296 }
    return $t
}

function Get-TrustedNowUnix([switch]$NoSave) {
    $wall = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $tick = Get-UptimeMs
    $c = Read-Json $ClockFile
    if ($c -and $null -ne $c.BaseUnix -and $null -ne $c.BaseTick -and $tick -ge [int64]$c.BaseTick) {
        $baseUnix = [int64]$c.BaseUnix; $baseTick = [int64]$c.BaseTick; $rebased = [int64]$c.RebasedUnix
        $trusted = $baseUnix + [int64][Math]::Floor(($tick - $baseTick) / 1000)
        if ([Math]::Abs($wall - $trusted) -le 30 -and ($trusted - $rebased) -ge 3600) {
            $baseUnix = $wall; $baseTick = $tick; $rebased = $wall; $trusted = $wall
        }
    } else {
        # First run, or rebooted since the last check.
        $last = if ($c -and $null -ne $c.LastUnix) { [int64]$c.LastUnix } else { 0 }
        $trusted = [Math]::Max($wall, $last)
        $baseUnix = $trusted; $baseTick = $tick; $rebased = $trusted
    }
    if (-not $NoSave) {
        try { Write-Json $ClockFile ([ordered]@{ BaseUnix = $baseUnix; BaseTick = $baseTick; RebasedUnix = $rebased; LastUnix = $trusted }) } catch { }
    }
    return [int64]$trusted
}

function ConvertTo-LocalTime([int64]$Unix) { [DateTimeOffset]::FromUnixTimeSeconds($Unix).LocalDateTime }

# ---------------------------------------------------------------------------
# Lists and schedules (config.json)
# ---------------------------------------------------------------------------
function ConvertTo-Sites($Items) {
    @($Items | ForEach-Object { ConvertTo-Domain ([string]$_) } | Where-Object { $_ } | Sort-Object -Unique)
}

function Get-Config {
    $c = Read-Json $ConfigFile
    $cfg = [pscustomobject]@{ Lists = @(); Schedules = @(); Hours = 1; Minutes = 0; LastListIds = @(); Locked = $true }
    $migrated = $false
    if (-not $c) {
        # First run: save the starter lists right away so their ids stay the same between reads.
        $cfg.Lists = @($PresetLists | ForEach-Object { [pscustomobject]@{ Id = (New-ShortId); Name = $_.Name; Sites = @($_.Sites | Sort-Object) } })
        try { Save-Config $cfg } catch { }
        return $cfg
    }
    if ($c.Lists) {
        $cfg.Lists = @($c.Lists | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name; Sites = @(ConvertTo-Sites $_.Sites) } })
    } else {
        # Version 1 kept a single site list: keep it, and add the presets.
        $cfg.Lists = @($PresetLists | ForEach-Object { [pscustomobject]@{ Id = (New-ShortId); Name = $_.Name; Sites = @($_.Sites | Sort-Object) } })
        if ($c.Sites) { $cfg.Lists = @([pscustomobject]@{ Id = (New-ShortId); Name = 'My sites'; Sites = @(ConvertTo-Sites $c.Sites) }) + $cfg.Lists }
        $migrated = $true
    }
    if ($c.Schedules) {
        $cfg.Schedules = @($c.Schedules | ForEach-Object {
            [pscustomobject]@{
                Id = [string]$_.Id; Name = [string]$_.Name; Days = @($_.Days | ForEach-Object { [int]$_ })
                Start = [string]$_.Start; End = [string]$_.End; ListIds = @($_.ListIds | ForEach-Object { [string]$_ })
                Locked = [bool]$_.Locked; Enabled = [bool]$_.Enabled
            }
        })
    }
    if ($null -ne $c.Hours)   { $cfg.Hours = [int]$c.Hours }
    if ($null -ne $c.Minutes) { $cfg.Minutes = [int]$c.Minutes }
    if ($null -ne $c.Locked)  { $cfg.Locked = [bool]$c.Locked }
    if ($c.LastListIds)       { $cfg.LastListIds = @($c.LastListIds | ForEach-Object { [string]$_ }) }
    if ($migrated) { try { Save-Config $cfg } catch { } }   # keep the new ids stable
    return $cfg
}

function Save-Config($Cfg) {
    Write-Json $ConfigFile ([ordered]@{
        Version = 2; Lists = @($Cfg.Lists); Schedules = @($Cfg.Schedules)
        Hours = $Cfg.Hours; Minutes = $Cfg.Minutes; Locked = $Cfg.Locked; LastListIds = @($Cfg.LastListIds)
    })
}

function Get-ListSites($Cfg, [string[]]$ListIds) {
    @($Cfg.Lists | Where-Object { $ListIds -contains $_.Id } | ForEach-Object { $_.Sites } | Where-Object { $_ } | Sort-Object -Unique)
}

# Occurrences of a weekly schedule from the day before $FromLocal to $Days days after.
function Get-ScheduleWindows($Schedule, [DateTime]$FromLocal, [int]$Days = 7) {
    $st = [TimeSpan]::Parse($Schedule.Start)
    $en = [TimeSpan]::Parse($Schedule.End)
    for ($i = -1; $i -le $Days; $i++) {
        $d = $FromLocal.Date.AddDays($i)
        if (@($Schedule.Days) -notcontains [int]$d.DayOfWeek) { continue }
        $s = $d + $st
        $e = $d + $en
        if ($en -le $st) { $e = $e.AddDays(1) }   # overnight, e.g. 22:00 to 06:00
        [pscustomobject]@{ Start = $s; End = $e }
    }
}

function Test-ScheduleRunning($Schedule, [DateTime]$NowLocal) {
    if (-not $Schedule.Enabled) { return $false }
    foreach ($w in @(Get-ScheduleWindows $Schedule $NowLocal 0)) {
        if ($w.Start -le $NowLocal -and $NowLocal -lt $w.End) { return $true }
    }
    return $false
}

# A locked schedule can't be changed while running, and its lists can gain sites but not lose them.
function Test-ScheduleLocked($Schedule, [DateTime]$NowLocal) { $Schedule.Locked -and (Test-ScheduleRunning $Schedule $NowLocal) }
function Test-ListLocked($Cfg, [string]$ListId, [DateTime]$NowLocal) {
    foreach ($s in @($Cfg.Schedules)) {
        if (@($s.ListIds) -contains $ListId -and (Test-ScheduleLocked $s $NowLocal)) { return $true }
    }
    return $false
}

function Format-Days([int[]]$Days) {
    $k = (@($Days | Sort-Object) -join ',')
    if ($k -eq '1,2,3,4,5') { return 'Weekdays' }
    if ($k -eq '0,6') { return 'Weekends' }
    if (@($Days).Count -eq 7) { return 'Every day' }
    return (@($Days | Sort-Object | ForEach-Object { $DayNames[$_] }) -join ' ')
}

# ---------------------------------------------------------------------------
# Sessions (sessions.json)
# ---------------------------------------------------------------------------
function Get-Sessions {
    $list = @()
    $d = Read-Json $SessionsFile
    if ($d -and $d.Sessions) {
        $list = @($d.Sessions | ForEach-Object {
            [pscustomobject]@{
                Id = [string]$_.Id; Name = [string]$_.Name; Sites = @($_.Sites)
                StartUnix = [int64]$_.StartUnix; EndUnix = [int64]$_.EndUnix; Locked = [bool]$_.Locked
            }
        })
    }
    $old = Read-Json $OldStateFile   # version 1: a single locked session
    if ($old -and $old.EndUnix) {
        $list += [pscustomobject]@{ Id = 'v1'; Name = 'Session'; Sites = @($old.Sites); StartUnix = 0; EndUnix = [int64]$old.EndUnix; Locked = $true }
    }
    return $list
}

function Save-Sessions($Sessions, [int64]$NowUnix) {
    $keep = @($Sessions | Where-Object { $_.EndUnix -gt $NowUnix - 86400 })
    Write-Json $SessionsFile ([ordered]@{ Sessions = $keep })
    if (Test-Path $OldStateFile) { Remove-Item $OldStateFile -Force }
}

# ---------------------------------------------------------------------------
# What to block right now
# ---------------------------------------------------------------------------
function Get-EffectiveBlock([int64]$NowUnix = 0) {
    if (-not $NowUnix) { $NowUnix = Get-TrustedNowUnix -NoSave }
    $nowLocal = ConvertTo-LocalTime $NowUnix
    $cfg      = Get-Config
    $sites    = New-Object System.Collections.Generic.List[string]
    $active   = New-Object System.Collections.Generic.List[object]
    $next     = $null

    foreach ($s in @(Get-Sessions)) {
        if ($s.StartUnix -le $NowUnix -and $NowUnix -lt $s.EndUnix) {
            $sites.AddRange([string[]]@($s.Sites))
            $active.Add([pscustomobject]@{
                Kind = 'Session'; Id = $s.Id; Name = $s.Name; Count = @($s.Sites).Count
                EndLocal = (ConvertTo-LocalTime $s.EndUnix); Locked = $s.Locked
            })
        } elseif ($s.StartUnix -gt $NowUnix) {
            $st = ConvertTo-LocalTime $s.StartUnix
            if (-not $next -or $st -lt $next.StartLocal) { $next = [pscustomobject]@{ Name = $s.Name; StartLocal = $st } }
        }
    }
    foreach ($sch in @($cfg.Schedules)) {
        if (-not $sch.Enabled) { continue }
        $schSites = @(Get-ListSites $cfg $sch.ListIds)
        if ($schSites.Count -eq 0) { continue }
        foreach ($w in @(Get-ScheduleWindows $sch $nowLocal 7)) {
            if ($w.Start -le $nowLocal -and $nowLocal -lt $w.End) {
                $sites.AddRange([string[]]$schSites)
                $active.Add([pscustomobject]@{
                    Kind = 'Schedule'; Id = $sch.Id; Name = $sch.Name; Count = $schSites.Count; EndLocal = $w.End; Locked = $sch.Locked
                })
            } elseif ($w.Start -gt $nowLocal -and (-not $next -or $w.Start -lt $next.StartLocal)) {
                $next = [pscustomobject]@{ Name = $sch.Name; StartLocal = $w.Start }
            }
        }
    }
    $unique = @($sites | Where-Object { $_ } | Sort-Object -Unique)
    $end = $null
    foreach ($a in $active) { if (-not $end -or $a.EndLocal -gt $end) { $end = $a.EndLocal } }
    [pscustomobject]@{
        NowUnix  = $NowUnix
        NowLocal = $nowLocal
        Sites    = $unique
        Domains  = @(if ($unique.Count) { Get-DomainsToBlock $unique })
        Active   = $active.ToArray()
        EndLocal = $end
        Next     = $next
    }
}

# The task is only needed while there's a session to finish or a schedule to run.
function Test-NeedsEnforcer([int64]$NowUnix) {
    if (@(Get-Sessions | Where-Object { $_.EndUnix -gt $NowUnix }).Count) { return $true }
    $cfg = Get-Config
    return [bool]@($cfg.Schedules | Where-Object { $_.Enabled -and @(Get-ListSites $cfg $_.ListIds).Count }).Count
}

function Invoke-Enforce {
    $now = Get-TrustedNowUnix
    $sessions = @(Get-Sessions)
    if ((Test-Path $OldStateFile) -or @($sessions | Where-Object { $_.EndUnix -le $now - 86400 }).Count) {
        Save-Sessions $sessions $now
    }
    $eff = Get-EffectiveBlock $now
    if ($eff.Domains.Count -gt 0) {
        if (Set-HostsBlock $eff.Domains) { Write-Log "Block applied: $($eff.Domains.Count) hostnames." }
    } elseif (Remove-HostsBlock) {
        Write-Log 'Nothing to block: block removed.'
    }
    return $eff
}

# Called by the window after any change: make sure the task exists exactly when needed.
function Sync-Enforcer {
    $now  = Get-TrustedNowUnix
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (Test-NeedsEnforcer $now) { if (-not $task) { Install-Enforcer } }
    elseif ($task) { Uninstall-Enforcer }
}

# ---------------------------------------------------------------------------
# Actions used by the window
# ---------------------------------------------------------------------------
function Start-BlockSession([string[]]$ListIds, [string]$ExtraSites, [int]$Minutes, [bool]$Locked) {
    if ($Minutes -lt 1) { throw 'Pick a length of at least 1 minute.' }
    $cfg   = Get-Config
    $extra = @(ConvertTo-Sites ($ExtraSites -split '[\s,;]+'))
    $sites = @(@(Get-ListSites $cfg $ListIds) + $extra | Sort-Object -Unique)
    if ($sites.Count -eq 0) { throw 'Pick at least one list (with sites in it) or type a site.' }
    $names = @($cfg.Lists | Where-Object { $ListIds -contains $_.Id } | ForEach-Object { $_.Name })
    if ($extra.Count) { $names += 'extra sites' }
    $now = Get-TrustedNowUnix
    $sessions = @(Get-Sessions) + [pscustomobject]@{
        Id = (New-ShortId); Name = ($names -join ' + '); Sites = $sites
        StartUnix = $now; EndUnix = $now + 60 * [int64]$Minutes; Locked = $Locked
    }
    Save-Sessions $sessions $now
    Invoke-Enforce | Out-Null
    Sync-Enforcer
    Write-Log "Session started: $($sites.Count) sites for $Minutes min$(if ($Locked) { ', locked' })."
}

function Update-Session([string]$Id, [int]$AddMinutes, [switch]$Stop) {
    $now = Get-TrustedNowUnix
    $sessions = @(Get-Sessions)
    $s = $sessions | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if (-not $s -or $s.EndUnix -le $now) { throw 'That session has already ended.' }
    if ($Stop) {
        if ($s.Locked) { throw 'This session is locked. It ends on its own when the time runs out.' }
        $s.EndUnix = $now
    } else {
        $s.EndUnix += 60 * [int64]$AddMinutes
    }
    Save-Sessions $sessions $now
    Invoke-Enforce | Out-Null
    Sync-Enforcer
}

function Save-BlockList([string]$Id, [string]$Name, [string]$SitesText) {
    $cfg = Get-Config
    $nowLocal = ConvertTo-LocalTime (Get-TrustedNowUnix)
    $lines = @($SitesText -split '[\r\n,;]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' })
    $sites = @(ConvertTo-Sites $lines)
    $bad   = @($lines | Where-Object { -not (ConvertTo-Domain $_) })
    if (-not $Name.Trim()) { $Name = 'Untitled list' }
    $list = $cfg.Lists | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if ($list) {
        if (Test-ListLocked $cfg $list.Id $nowLocal) {
            $removed = @($list.Sites | Where-Object { $sites -notcontains $_ })
            if ($removed.Count) { throw "A locked schedule is using this list right now, so sites can't be removed until it ends: $($removed -join ', ')" }
        }
        $list.Name = $Name.Trim(); $list.Sites = $sites
    } else {
        $list = [pscustomobject]@{ Id = (New-ShortId); Name = $Name.Trim(); Sites = $sites }
        $cfg.Lists = @($cfg.Lists) + $list
    }
    Save-Config $cfg
    Invoke-Enforce | Out-Null
    Sync-Enforcer
    return [pscustomobject]@{ Id = $list.Id; Invalid = $bad }
}

function Remove-BlockList([string]$Id) {
    $cfg = Get-Config
    if (Test-ListLocked $cfg $Id (ConvertTo-LocalTime (Get-TrustedNowUnix))) { throw 'A locked schedule is using this list right now.' }
    $cfg.Lists = @($cfg.Lists | Where-Object { $_.Id -ne $Id })
    foreach ($s in @($cfg.Schedules)) { $s.ListIds = @($s.ListIds | Where-Object { $_ -ne $Id }) }
    Save-Config $cfg
    Invoke-Enforce | Out-Null
    Sync-Enforcer
}

function Save-BlockSchedule([string]$Id, [string]$Name, [int[]]$Days, [string]$Start, [string]$End, [string[]]$ListIds, [bool]$Locked, [bool]$Enabled) {
    if (@($Days).Count -eq 0) { throw 'Pick at least one day.' }
    if ($Start -notmatch '^\d{1,2}:\d{2}$' -or $End -notmatch '^\d{1,2}:\d{2}$') { throw 'Times must look like 09:00.' }
    if ([TimeSpan]::Parse($Start) -eq [TimeSpan]::Parse($End)) { throw "Start and end can't be the same time." }
    if (@($ListIds).Count -eq 0) { throw 'Pick at least one list.' }
    $cfg = Get-Config
    $nowLocal = ConvertTo-LocalTime (Get-TrustedNowUnix)
    $sch = $cfg.Schedules | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if ($sch -and (Test-ScheduleLocked $sch $nowLocal)) { throw "This schedule is locked and running. You can change it after it ends." }
    $values = @{
        Name = $(if ($Name.Trim()) { $Name.Trim() } else { 'Schedule' }); Days = @($Days | Sort-Object -Unique)
        Start = $Start; End = $End; ListIds = @($ListIds); Locked = $Locked; Enabled = $Enabled
    }
    if ($sch) { foreach ($k in $values.Keys) { $sch.$k = $values[$k] } }
    else {
        $o = [ordered]@{ Id = (New-ShortId) }
        foreach ($k in 'Name', 'Days', 'Start', 'End', 'ListIds', 'Locked', 'Enabled') { $o[$k] = $values[$k] }
        $sch = [pscustomobject]$o
        $cfg.Schedules = @($cfg.Schedules) + $sch
    }
    Save-Config $cfg
    Invoke-Enforce | Out-Null
    Sync-Enforcer
    return $sch.Id
}

function Remove-BlockSchedule([string]$Id) {
    $cfg = Get-Config
    $sch = $cfg.Schedules | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if ($sch -and (Test-ScheduleLocked $sch (ConvertTo-LocalTime (Get-TrustedNowUnix)))) {
        throw "This schedule is locked and running. You can delete it after it ends."
    }
    $cfg.Schedules = @($cfg.Schedules | Where-Object { $_.Id -ne $Id })
    Save-Config $cfg
    Invoke-Enforce | Out-Null
    Sync-Enforcer
}

function Format-Remaining([TimeSpan]$t) {
    if ($t.TotalSeconds -lt 0) { $t = [TimeSpan]::Zero }
    if ($t.Days -gt 0) { return '{0}d {1}h {2:00}m' -f $t.Days, $t.Hours, $t.Minutes }
    return '{0}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds
}

# ---------------------------------------------------------------------------
# Bookmark links: freedomblocker://open and freedomblocker://start?...
# ---------------------------------------------------------------------------
$UrlScheme = 'freedomblocker'

# Lets browsers open freedomblocker:// links with this app. Machine-wide, so the
# admin window can write it; points at the ProgramData copy so it survives moving the folder.
function Register-UrlProtocol {
    if ($PSCommandPath -and $PSCommandPath -ne $InstalledPs) {
        if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
        Copy-Item -Path $PSCommandPath -Destination $InstalledPs -Force
    }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $key = "HKLM:\SOFTWARE\Classes\$UrlScheme"
    New-Item -Path "$key\shell\open\command" -Force | Out-Null
    Set-Item -Path $key -Value "URL:$AppName"
    New-ItemProperty -Path $key -Name 'URL Protocol' -Value '' -PropertyType String -Force | Out-Null
    New-Item -Path "$key\DefaultIcon" -Force | Out-Null
    Set-Item -Path "$key\DefaultIcon" -Value "$psExe,0"
    Set-Item -Path "$key\shell\open\command" -Value (
        "`"$psExe`" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstalledPs`" -Url `"%1`"")
}

# Turns a link into { Action; ListIds; ListNames; Sites; Minutes; Locked }. Throws a readable
# error for anything it doesn't understand. Links can only open the app or start a block.
function ConvertFrom-BookmarkUrl([string]$Link, $Cfg) {
    $m = [regex]::Match($Link.Trim(), "^$($UrlScheme):(?://)?([a-z]+)/?(?:\?(.*))?$", 'IgnoreCase')
    if (-not $m.Success) { throw "That link isn't a Freedom Blocker link: $Link" }
    $action = $m.Groups[1].Value.ToLowerInvariant()
    $q = @{}
    foreach ($pair in ($m.Groups[2].Value -split '&')) {
        if (-not $pair) { continue }
        $kv = $pair -split '=', 2
        $val = if ($kv.Count -gt 1) { [Uri]::UnescapeDataString($kv[1].Replace('+', ' ')) } else { '' }
        $q[[Uri]::UnescapeDataString($kv[0]).ToLowerInvariant()] = $val
    }
    $result = [pscustomobject]@{ Action = $action; ListIds = @(); ListNames = @(); Sites = ''; Minutes = 0; Locked = $false }
    if ($action -eq 'open') { return $result }
    if ($action -ne 'start') { throw "Links can only open Freedom Blocker or start a block ('$action' isn't supported)." }

    if ($q['lists']) {
        foreach ($name in ($q['lists'] -split ',')) {
            $name = $name.Trim()
            if (-not $name) { continue }
            if ($name -eq 'all') { $found = @($Cfg.Lists) }
            else { $found = @($Cfg.Lists | Where-Object { $_.Name -ieq $name }) }
            if ($found.Count -eq 0) { throw "There's no list called '$name'. Check the Lists tab for the exact name." }
            foreach ($l in $found) { if ($result.ListIds -notcontains $l.Id) { $result.ListIds += $l.Id; $result.ListNames += $l.Name } }
        }
    }
    $result.Sites = [string]$q['sites']
    $h = 0; $mi = 0
    if ($q['hours'] -and -not [int]::TryParse($q['hours'], [ref]$h)) { throw "hours must be a whole number." }
    if ($q['minutes'] -and -not [int]::TryParse($q['minutes'], [ref]$mi)) { throw "minutes must be a whole number." }
    $result.Minutes = [Math]::Min(30 * 24 * 60, [Math]::Max(0, $h) * 60 + [Math]::Max(0, $mi))
    if ($result.Minutes -lt 1) { throw 'The link needs a length, e.g. hours=1 or minutes=30.' }
    $result.Locked = @('1', 'true', 'yes', 'on') -contains ([string]$q['locked']).ToLowerInvariant()
    if ($result.ListIds.Count -eq 0 -and -not ($result.Sites -split '[\s,;]+' | Where-Object { ConvertTo-Domain $_ })) {
        throw 'The link needs lists=... or sites=... to know what to block.'
    }
    return $result
}

function New-BookmarkUrl([string[]]$ListNames, [string]$Sites, [int]$Minutes, [bool]$Locked) {
    $parts = @()
    if (@($ListNames).Count) { $parts += 'lists=' + [Uri]::EscapeDataString(($ListNames -join ',')) }
    $siteList = @(ConvertTo-Sites ($Sites -split '[\s,;]+'))
    if ($siteList.Count) { $parts += 'sites=' + [Uri]::EscapeDataString(($siteList -join ',')) }
    if ($Minutes -ge 60) { $parts += "hours=$([Math]::Floor($Minutes / 60))" }
    if ($Minutes % 60) { $parts += "minutes=$($Minutes % 60)" }
    if ($Locked) { $parts += 'locked=1' }
    return "$($UrlScheme)://start?" + ($parts -join '&')
}

function Format-Minutes([int]$Minutes) {
    $h = [Math]::Floor($Minutes / 60); $m = $Minutes % 60
    if ($h -and $m) { return "$h h $m min" }
    if ($h) { return "$h hour$(if ($h -ne 1) { 's' })" }
    return "$m min"
}

# ---------------------------------------------------------------------------
# Non-GUI entry points
# ---------------------------------------------------------------------------
if ($Enforce) {
    try {
        Invoke-Enforce | Out-Null
        if (-not (Test-NeedsEnforcer (Get-TrustedNowUnix -NoSave))) {
            Uninstall-Enforcer   # nothing left to finish and no schedules
            Write-Log 'Nothing left to enforce: task removed.'
        }
    } catch { Write-Log "ERROR: $($_.Exception.Message)"; exit 1 }
    exit 0
}

if ($Status) {
    $eff = Get-EffectiveBlock
    if ($eff.Active.Count) {
        "Blocking $($eff.Sites.Count) sites until $($eff.EndLocal) ($(Format-Remaining ($eff.EndLocal - $eff.NowLocal)) left):"
        foreach ($a in $eff.Active) { "  $($a.Kind) '$($a.Name)': $($a.Count) sites until $($a.EndLocal)$(if ($a.Locked) { ' (locked)' })" }
        $eff.Sites | ForEach-Object { "    $_" }
    } else { 'Nothing blocked right now.' }
    if ($eff.Next) { "Next: '$($eff.Next.Name)' at $($eff.Next.StartLocal)" }
    exit 0
}

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------
if (-not (Test-IsAdmin)) {
    # Changing the hosts file and creating a SYSTEM task need admin rights.
    $psExe = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    if ($Url) { $argList += @('-Url', "`"$($Url.Replace('"', ''))`"") }
    Start-Process -FilePath $psExe -Verb RunAs -ArgumentList $argList
    exit
}

# Repair: apply what's due now, and put the task back if it was deleted while needed.
Invoke-Enforce | Out-Null
Sync-Enforcer
# Keep the ProgramData copy current (the task and bookmark links run it) and the links registered.
try { Register-UrlProtocol } catch { Write-Log "Couldn't register bookmark links: $($_.Exception.Message)" }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# A bookmark link: start the preset block after a confirmation, without opening the window.
if ($Url) {
    $preset = $null
    try { $preset = ConvertFrom-BookmarkUrl $Url (Get-Config) }
    catch { [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $AppName, 'OK', 'Warning') | Out-Null; exit 1 }
    if ($preset.Action -eq 'start') {
        $what = @($preset.ListNames)
        $extra = @(ConvertTo-Sites ($preset.Sites -split '[\s,;]+'))
        if ($extra.Count) { $what += $extra }
        $until = (ConvertTo-LocalTime (Get-TrustedNowUnix -NoSave)).AddMinutes($preset.Minutes)
        $text = "Block $($what -join ', ') for $(Format-Minutes $preset.Minutes), until $($until.ToString('g'))?"
        if ($preset.Locked) { $text += "`n`nThis session is LOCKED: you won't be able to stop it early." }
        if ([System.Windows.Forms.MessageBox]::Show($text, $AppName, 'OKCancel', 'Question') -ne 'OK') { exit 0 }
        try {
            Start-BlockSession $preset.ListIds $preset.Sites $preset.Minutes $preset.Locked
            [System.Windows.Forms.MessageBox]::Show("Blocking until $($until.ToString('g')).`n`nRestart your browser if an open tab still works.",
                $AppName, 'OK', 'Information') | Out-Null
            exit 0
        } catch {
            [System.Windows.Forms.MessageBox]::Show("Couldn't start blocking:`n`n$($_.Exception.Message)", $AppName, 'OK', 'Error') | Out-Null
            exit 1
        }
    }
    # 'open' falls through to the window.
}

$font     = New-Object System.Drawing.Font('Segoe UI', 10)
$boldFont = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
$red      = [System.Drawing.Color]::Firebrick
$green    = [System.Drawing.Color]::SeaGreen
$grey     = [System.Drawing.Color]::DimGray

function Show-Message([string]$Text, [string]$Icon = 'Information') {
    [System.Windows.Forms.MessageBox]::Show($Text, $AppName, 'OK', $Icon) | Out-Null
}
function Confirm-Action([string]$Text) {
    [System.Windows.Forms.MessageBox]::Show($Text, $AppName, 'OKCancel', 'Question') -eq 'OK'
}
function Add-Control($Parent, $Control, $X, $Y, $W = 0, $H = 0) {
    $Control.Location = New-Object System.Drawing.Point($X, $Y)
    if ($W) { $Control.Size = New-Object System.Drawing.Size($W, $H) } else { $Control.AutoSize = $true }
    $Parent.Controls.Add($Control)
    return $Control
}
function New-Ctl([string]$Type, [string]$Text = '') {
    $c = New-Object "System.Windows.Forms.$Type"
    if ($Text) { $c.Text = $Text }
    return $c
}
# Runs an action; shows its error in a message box instead of crashing the window.
function Invoke-Safely([scriptblock]$Action) {
    try {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        & $Action
        return $true
    } catch {
        Show-Message $_.Exception.Message 'Warning'
        return $false
    } finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = $AppName
$form.ClientSize = New-Object System.Drawing.Size(540, 640)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
# Started from a hidden console, the window can open behind everything else: bring it to the front.
$form.TopMost = $true
$form.Add_Shown({ $form.Activate(); $form.TopMost = $false })
$form.Font = $font

$statusLabel = Add-Control $form (New-Ctl Label) 14 10 512 66
$statusLabel.Font = $boldFont

$tabs = Add-Control $form (New-Ctl TabControl) 10 80 520 550
$tabBlock = New-Ctl TabPage 'Block'
$tabLists = New-Ctl TabPage 'Lists'
$tabSched = New-Ctl TabPage 'Schedules'
$tabs.TabPages.AddRange(@($tabBlock, $tabLists, $tabSched))

# ---------------------------------------------------------------- Block tab
Add-Control $tabBlock (New-Ctl Label 'Running now:') 10 10 | Out-Null
$activeBox = Add-Control $tabBlock (New-Ctl ListBox) 10 32 490 92
$stopBtn   = Add-Control $tabBlock (New-Ctl Button 'Stop') 10 128 90 30
$plus15Btn = Add-Control $tabBlock (New-Ctl Button '+15 min') 106 128 90 30
$plus60Btn = Add-Control $tabBlock (New-Ctl Button '+1 hour') 202 128 90 30

$sep1 = Add-Control $tabBlock (New-Ctl Label) 10 170 490 2
$sep1.BorderStyle = 'Fixed3D'

Add-Control $tabBlock (New-Ctl Label 'Start a session with these lists:') 10 180 | Out-Null
$blockLists = Add-Control $tabBlock (New-Ctl CheckedListBox) 10 204 490 140
$blockLists.CheckOnClick = $true
Add-Control $tabBlock (New-Ctl Label 'Extra sites (optional):') 10 352 | Out-Null
$extraBox = Add-Control $tabBlock (New-Ctl TextBox) 160 349 340 26

Add-Control $tabBlock (New-Ctl Label 'Block for:') 10 388 | Out-Null
$hours = Add-Control $tabBlock (New-Ctl NumericUpDown) 90 385 60 26
$hours.Minimum = 0; $hours.Maximum = 720
Add-Control $tabBlock (New-Ctl Label 'hours') 154 388 | Out-Null
$mins = Add-Control $tabBlock (New-Ctl NumericUpDown) 205 385 60 26
$mins.Minimum = 0; $mins.Maximum = 59; $mins.Increment = 5
Add-Control $tabBlock (New-Ctl Label 'minutes') 269 388 | Out-Null

$lockedBox = Add-Control $tabBlock (New-Ctl CheckBox "Locked: can't be stopped early, only extended") 10 420
$bookmarkBtn = Add-Control $tabBlock (New-Ctl Button 'Copy as bookmark') 360 385 140 30
$startBtn  = Add-Control $tabBlock (New-Ctl Button 'Start blocking') 10 452 490 44
$startBtn.Font = $boldFont

# ---------------------------------------------------------------- Lists tab
$listsBox  = Add-Control $tabLists (New-Ctl ListBox) 10 10 160 440
$newListBtn = Add-Control $tabLists (New-Ctl Button 'New list') 10 458 160 32
Add-Control $tabLists (New-Ctl Label 'Name:') 184 10 | Out-Null
$listName  = Add-Control $tabLists (New-Ctl TextBox) 184 32 316 26
Add-Control $tabLists (New-Ctl Label 'Sites, one per line:') 184 66 | Out-Null
$listSites = Add-Control $tabLists (New-Ctl TextBox) 184 88 316 300
$listSites.Multiline = $true; $listSites.ScrollBars = 'Vertical'; $listSites.AcceptsReturn = $true
$listNote  = Add-Control $tabLists (New-Ctl Label) 184 392 316 58
$listNote.ForeColor = $grey
$saveListBtn = Add-Control $tabLists (New-Ctl Button 'Save') 184 458 100 32
$delListBtn  = Add-Control $tabLists (New-Ctl Button 'Delete') 400 458 100 32

# ---------------------------------------------------------------- Schedules tab
$schedBox  = Add-Control $tabSched (New-Ctl ListBox) 10 10 160 440
$newSchedBtn = Add-Control $tabSched (New-Ctl Button 'New schedule') 10 458 160 32
Add-Control $tabSched (New-Ctl Label 'Name:') 184 10 | Out-Null
$schedName = Add-Control $tabSched (New-Ctl TextBox) 184 32 316 26
Add-Control $tabSched (New-Ctl Label 'Days:') 184 66 | Out-Null
$dayBoxes = @()
for ($i = 0; $i -lt 7; $i++) {
    $d = ($i + 1) % 7   # show Mon..Sun
    $cb = Add-Control $tabSched (New-Ctl CheckBox $DayNames[$d]) (184 + ($i % 4) * 78) (88 + [Math]::Floor($i / 4) * 26)
    $cb.Tag = $d
    $dayBoxes += $cb
}
Add-Control $tabSched (New-Ctl Label 'From:') 184 148 | Out-Null
$fromPicker = Add-Control $tabSched (New-Ctl DateTimePicker) 230 145 90 26
Add-Control $tabSched (New-Ctl Label 'To:') 336 148 | Out-Null
$toPicker = Add-Control $tabSched (New-Ctl DateTimePicker) 366 145 90 26
foreach ($p in @($fromPicker, $toPicker)) { $p.Format = 'Custom'; $p.CustomFormat = 'HH:mm'; $p.ShowUpDown = $true }
Add-Control $tabSched (New-Ctl Label 'Lists:') 184 180 | Out-Null
$schedLists = Add-Control $tabSched (New-Ctl CheckedListBox) 184 202 316 150
$schedLists.CheckOnClick = $true
$schedLocked  = Add-Control $tabSched (New-Ctl CheckBox "Locked: can't be changed while it's running") 184 358
$schedEnabled = Add-Control $tabSched (New-Ctl CheckBox 'On') 184 384
$schedNote = Add-Control $tabSched (New-Ctl Label) 184 410 316 44
$schedNote.ForeColor = $grey
$saveSchedBtn = Add-Control $tabSched (New-Ctl Button 'Save') 184 458 100 32
$delSchedBtn  = Add-Control $tabSched (New-Ctl Button 'Delete') 400 458 100 32

# ---------------------------------------------------------------- state and refresh
$script:cfg = Get-Config
$script:activeItems = @()
$script:activeSig = $null   # differs from '' so the empty state is drawn the first time
$script:editListId = $null
$script:editSchedId = $null

function Get-CheckedIds($Box, [string[]]$Ids) {
    @(for ($i = 0; $i -lt $Box.Items.Count; $i++) { if ($Box.GetItemChecked($i)) { $Ids[$i] } })
}
function Fill-ListChecks($Box, [string[]]$Checked) {
    $Box.Items.Clear()
    foreach ($l in @($script:cfg.Lists)) {
        [void]$Box.Items.Add("$($l.Name)  ($(@($l.Sites).Count))", ($Checked -contains $l.Id))
    }
}
function Get-ListIds { @($script:cfg.Lists | ForEach-Object { $_.Id }) }

function Refresh-Lists {
    $script:cfg = Get-Config
    $keepBlock = Get-CheckedIds $blockLists (Get-ListIds)
    if ($blockLists.Items.Count -eq 0) { $keepBlock = @($script:cfg.LastListIds) }
    $listsBox.Items.Clear()
    foreach ($l in @($script:cfg.Lists)) { [void]$listsBox.Items.Add($l.Name) }
    Fill-ListChecks $blockLists $keepBlock
    $schedBox.Items.Clear()
    foreach ($s in @($script:cfg.Schedules)) {
        $flag = if (-not $s.Enabled) { ' (off)' } elseif ($s.Locked) { ' (locked)' } else { '' }
        [void]$schedBox.Items.Add("$($s.Name)$flag")
    }
}

function Show-ListEditor([string]$Id) {
    $script:editListId = $Id
    $l = $script:cfg.Lists | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    $listName.Text  = if ($l) { $l.Name } else { '' }
    $listSites.Text = if ($l) { @($l.Sites) -join "`r`n" } else { '' }
    $delListBtn.Enabled = [bool]$l
    $locked = $l -and (Test-ListLocked $script:cfg $l.Id (Get-EffectiveBlock).NowLocal)
    $listNote.Text = if ($locked) { "A locked schedule is running with this list: you can add sites but not remove them." }
                     else { "Each site also blocks www., m. and similar versions, plus sister sites for the big ones (x.com and twitter.com, youtube.com and youtu.be...)." }
    $listNote.ForeColor = if ($locked) { $red } else { $grey }
}

function Show-ScheduleEditor([string]$Id) {
    $script:editSchedId = $Id
    $s = $script:cfg.Schedules | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    $schedName.Text = if ($s) { $s.Name } else { 'Focus time' }
    $days = if ($s) { @($s.Days) } else { @(1, 2, 3, 4, 5) }
    foreach ($cb in $dayBoxes) { $cb.Checked = $days -contains [int]$cb.Tag }
    $fromPicker.Value = [DateTime]::Today + [TimeSpan]::Parse($(if ($s) { $s.Start } else { '09:00' }))
    $toPicker.Value   = [DateTime]::Today + [TimeSpan]::Parse($(if ($s) { $s.End } else { '12:00' }))
    $checked = if ($s) { @($s.ListIds) } else { @(Get-ListIds | Select-Object -First 1) }
    Fill-ListChecks $schedLists $checked
    $schedLocked.Checked  = $s -and $s.Locked
    $schedEnabled.Checked = (-not $s) -or $s.Enabled
    $delSchedBtn.Enabled  = [bool]$s
    $running = $s -and (Test-ScheduleLocked $s (Get-EffectiveBlock).NowLocal)
    foreach ($c in @($schedName, $fromPicker, $toPicker, $schedLists, $schedLocked, $schedEnabled, $saveSchedBtn, $delSchedBtn) + $dayBoxes) {
        $c.Enabled = -not $running
    }
    if (-not $s) { $delSchedBtn.Enabled = $false }
    $schedNote.Text = if ($running) { "Locked and running: you can change it after it ends." }
                      else { "An end time earlier than the start runs overnight (e.g. 22:00 to 06:00)." }
    $schedNote.ForeColor = if ($running) { $red } else { $grey }
}

function Update-Status {
    $eff = Get-EffectiveBlock
    if ($eff.Active.Count) {
        $statusLabel.ForeColor = $red
        $statusLabel.Text = "BLOCKING $($eff.Sites.Count) site(s) - $(Format-Remaining ($eff.EndLocal - $eff.NowLocal)) left`nuntil $($eff.EndLocal.ToString('g'))"
    } else {
        $statusLabel.ForeColor = $green
        $statusLabel.Text = 'Not blocking.' + $(if ($eff.Next) { "`nNext: $($eff.Next.Name), $($eff.Next.StartLocal.ToString('ddd')) $($eff.Next.StartLocal.ToString('g'))" } else { '' })
    }
    # Rebuild the running list only when it changes, so the selection survives.
    $sig = (@($eff.Active | ForEach-Object { "$($_.Kind)|$($_.Id)|$($_.EndLocal.Ticks)" }) -join ';')
    if ($sig -ne $script:activeSig) {
        $script:activeSig = $sig
        $sel = if ($activeBox.SelectedIndex -ge 0 -and $activeBox.SelectedIndex -lt $script:activeItems.Count) { $script:activeItems[$activeBox.SelectedIndex].Id } else { $null }
        $script:activeItems = @($eff.Active)
        $activeBox.Items.Clear()
        foreach ($a in $script:activeItems) {
            $kind = if ($a.Kind -eq 'Schedule') { 'Schedule: ' } else { '' }
            [void]$activeBox.Items.Add("$kind$($a.Name) - $($a.Count) sites until $($a.EndLocal.ToString('t'))$(if ($a.Locked) { '  [locked]' })")
            if ($a.Id -eq $sel) { $activeBox.SelectedIndex = $activeBox.Items.Count - 1 }
        }
        if ($script:activeItems.Count -eq 0) { [void]$activeBox.Items.Add('(nothing)') }
    }
    $item = if ($activeBox.SelectedIndex -ge 0 -and $activeBox.SelectedIndex -lt $script:activeItems.Count) { $script:activeItems[$activeBox.SelectedIndex] } else { $null }
    $isSession = $item -and $item.Kind -eq 'Session'
    $stopBtn.Enabled   = $isSession -and -not $item.Locked
    $plus15Btn.Enabled = $isSession
    $plus60Btn.Enabled = $isSession
    return $eff
}

$hours.Value = [Math]::Min([Math]::Max($script:cfg.Hours, 0), 720)
$mins.Value  = [Math]::Min([Math]::Max($script:cfg.Minutes, 0), 59)
$lockedBox.Checked = $script:cfg.Locked
Refresh-Lists
if ($blockLists.Items.Count -gt 0 -and (Get-CheckedIds $blockLists (Get-ListIds)).Count -eq 0) { $blockLists.SetItemChecked(0, $true) }
Show-ListEditor $(if ($script:cfg.Lists.Count) { $script:cfg.Lists[0].Id } else { $null })
if ($script:cfg.Lists.Count) { $listsBox.SelectedIndex = 0 }
Show-ScheduleEditor $(if ($script:cfg.Schedules.Count) { $script:cfg.Schedules[0].Id } else { $null })
if ($script:cfg.Schedules.Count) { $schedBox.SelectedIndex = 0 }
$script:lastDomainCount = (Update-Status).Domains.Count

# ---------------------------------------------------------------- events: Block
$startBtn.Add_Click({
    $ids = Get-CheckedIds $blockLists (Get-ListIds)
    $minutes = [int]$hours.Value * 60 + [int]$mins.Value
    if ($minutes -lt 1) { Show-Message 'Pick a length of at least 1 minute.' 'Warning'; return }
    $until = (Get-EffectiveBlock).NowLocal.AddMinutes($minutes)
    $text = "Block until $($until.ToString('g'))?"
    if ($lockedBox.Checked) { $text += "`n`nThis session is LOCKED: you won't be able to stop it early." }
    if (-not (Confirm-Action $text)) { return }
    $ok = Invoke-Safely {
        Start-BlockSession $ids $extraBox.Text $minutes $lockedBox.Checked
        $c = Get-Config
        $c.Hours = [int]$hours.Value; $c.Minutes = [int]$mins.Value; $c.Locked = $lockedBox.Checked; $c.LastListIds = $ids
        Save-Config $c
    }
    if ($ok) {
        $extraBox.Text = ''
        $script:lastDomainCount = (Update-Status).Domains.Count
        Show-Message ("Blocking is on.`n`nTabs that are already open may keep working until you restart the browser, " +
                      "because browsers reuse open connections.")
    }
})
$bookmarkBtn.Add_Click({
    $ids = Get-CheckedIds $blockLists (Get-ListIds)
    $names = @($script:cfg.Lists | Where-Object { $ids -contains $_.Id } | ForEach-Object { $_.Name })
    $minutes = [int]$hours.Value * 60 + [int]$mins.Value
    if ($minutes -lt 1) { Show-Message 'Pick a length first.' 'Warning'; return }
    if ($names.Count -eq 0 -and -not $extraBox.Text.Trim()) { Show-Message 'Tick a list or type a site first.' 'Warning'; return }
    $link = New-BookmarkUrl $names $extraBox.Text $minutes $lockedBox.Checked
    [System.Windows.Forms.Clipboard]::SetText($link)
    Show-Message ("Copied this link:`n`n$link`n`nIn your browser, add a bookmark and paste it as the URL (address). " +
                  "Clicking it starts this block after you confirm. The first time, the browser asks whether to open " +
                  "Freedom Blocker: tick 'Always allow'.`n`nA bookmark to just open this window: $($UrlScheme)://open")
})
$activeBox.Add_SelectedIndexChanged({ Update-Status | Out-Null })
$stopBtn.Add_Click({
    $item = $script:activeItems[$activeBox.SelectedIndex]
    if ($item -and (Confirm-Action "Stop '$($item.Name)' now?")) { Invoke-Safely { Update-Session $item.Id 0 -Stop } | Out-Null; Update-Status | Out-Null }
})
$plus15Btn.Add_Click({ $item = $script:activeItems[$activeBox.SelectedIndex]; if ($item) { Invoke-Safely { Update-Session $item.Id 15 } | Out-Null; Update-Status | Out-Null } })
$plus60Btn.Add_Click({ $item = $script:activeItems[$activeBox.SelectedIndex]; if ($item) { Invoke-Safely { Update-Session $item.Id 60 } | Out-Null; Update-Status | Out-Null } })

# ---------------------------------------------------------------- events: Lists
$listsBox.Add_SelectedIndexChanged({
    if ($listsBox.SelectedIndex -ge 0) { Show-ListEditor $script:cfg.Lists[$listsBox.SelectedIndex].Id }
})
$newListBtn.Add_Click({ $listsBox.ClearSelected(); Show-ListEditor $null; $listName.Focus() | Out-Null })
$saveListBtn.Add_Click({
    $result = $null
    if (Invoke-Safely { $script:saved = Save-BlockList $script:editListId $listName.Text $listSites.Text }) {
        $result = $script:saved
        Refresh-Lists
        $idx = [Array]::IndexOf([string[]](Get-ListIds), [string]$result.Id)
        if ($idx -ge 0) { $listsBox.SelectedIndex = $idx }
        if ($result.Invalid.Count) { Show-Message "Saved. These lines aren't websites and were skipped:`n`n$($result.Invalid -join "`n")" 'Warning' }
    }
})
$delListBtn.Add_Click({
    if (-not $script:editListId -or -not (Confirm-Action "Delete the list '$($listName.Text)'?")) { return }
    if (Invoke-Safely { Remove-BlockList $script:editListId }) {
        Refresh-Lists
        Show-ListEditor $(if ($script:cfg.Lists.Count) { $script:cfg.Lists[0].Id } else { $null })
        if ($script:cfg.Lists.Count) { $listsBox.SelectedIndex = 0 }
    }
})

# ---------------------------------------------------------------- events: Schedules
$schedBox.Add_SelectedIndexChanged({
    if ($schedBox.SelectedIndex -ge 0) { Show-ScheduleEditor $script:cfg.Schedules[$schedBox.SelectedIndex].Id }
})
$newSchedBtn.Add_Click({ $schedBox.ClearSelected(); Show-ScheduleEditor $null; $schedName.Focus() | Out-Null })
$saveSchedBtn.Add_Click({
    $days = @($dayBoxes | Where-Object { $_.Checked } | ForEach-Object { [int]$_.Tag })
    $ids  = Get-CheckedIds $schedLists (Get-ListIds)
    if ($schedLocked.Checked -and -not (Confirm-Action "Lock this schedule? While it's running you won't be able to change, turn off or delete it.")) { return }
    if (Invoke-Safely {
            $script:savedSched = Save-BlockSchedule $script:editSchedId $schedName.Text $days `
                $fromPicker.Value.ToString('HH:mm') $toPicker.Value.ToString('HH:mm') $ids $schedLocked.Checked $schedEnabled.Checked
        }) {
        Refresh-Lists
        $idx = [Array]::IndexOf([string[]]@($script:cfg.Schedules | ForEach-Object { $_.Id }), [string]$script:savedSched)
        if ($idx -ge 0) { $schedBox.SelectedIndex = $idx }
        $script:lastDomainCount = (Update-Status).Domains.Count
    }
})
$delSchedBtn.Add_Click({
    if (-not $script:editSchedId -or -not (Confirm-Action "Delete the schedule '$($schedName.Text)'?")) { return }
    if (Invoke-Safely { Remove-BlockSchedule $script:editSchedId }) {
        Refresh-Lists
        Show-ScheduleEditor $(if ($script:cfg.Schedules.Count) { $script:cfg.Schedules[0].Id } else { $null })
        if ($script:cfg.Schedules.Count) { $schedBox.SelectedIndex = 0 }
        Update-Status | Out-Null
    }
})

# ---------------------------------------------------------------- clock
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$script:ticks = 0
$timer.Add_Tick({
    $script:ticks++
    $eff = Update-Status
    # Apply a block starting or ending right away instead of waiting for the task.
    if ($eff.Domains.Count -ne $script:lastDomainCount -or ($script:ticks % 30) -eq 0) {
        try { $script:lastDomainCount = (Invoke-Enforce).Domains.Count } catch { }
    }
})
$timer.Start()

[void]$form.ShowDialog()
$timer.Stop()
