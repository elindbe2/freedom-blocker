<#
.SYNOPSIS
    Freedom Blocker - block distracting websites system-wide on Windows for a set time.

.DESCRIPTION
    Blocks sites through the Windows hosts file, so every browser (Chrome, Edge,
    Firefox, Brave, Opera...) and every app is blocked at once. A SYSTEM scheduled
    task re-applies the block every minute and at boot, so hand-editing the hosts
    file or rebooting does not end a session early. When the time is up the task
    removes the block and deletes itself.

    Run with no arguments to open the window. The scheduled task calls it with -Enforce.

.PARAMETER Enforce
    Used by the scheduled task: re-apply or lift the block according to the saved session.

.PARAMETER Status
    Print the current session to the console and exit.
#>
[CmdletBinding()]
param(
    [switch]$Enforce,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------
$AppName     = 'Freedom Blocker'
$AppDir      = Join-Path $env:ProgramData 'FreedomBlocker'
$StateFile   = Join-Path $AppDir 'session.json'
$ConfigFile  = Join-Path $AppDir 'config.json'
$LogFile     = Join-Path $AppDir 'enforcer.log'
$InstalledPs = Join-Path $AppDir 'FreedomBlocker.ps1'
$HostsPath   = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$TaskName    = 'FreedomBlockerEnforcer'
$BeginMarker = '# >>> FreedomBlocker BEGIN (managed automatically - edits are undone every minute)'
$EndMarker   = '# <<< FreedomBlocker END'

$DefaultSites = @(
    'facebook.com'
    'instagram.com'
    'x.com'
    'reddit.com'
    'youtube.com'
    'tiktok.com'
    'news.ycombinator.com'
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
    $Object | ConvertTo-Json -Depth 5 | Set-Content -Path $Path -Encoding UTF8
}

function Get-Session {
    $s = Read-Json $StateFile
    if (-not $s -or -not $s.EndUnix) { return $null }
    # Unix seconds, so neither culture nor JSON date handling can change its meaning.
    try { $end = [DateTimeOffset]::FromUnixTimeSeconds([int64]$s.EndUnix).UtcDateTime } catch { return $null }
    [pscustomobject]@{
        EndUtc  = $end
        Sites   = @($s.Sites)
        Domains = @($s.Domains)
        Active  = ([DateTime]::UtcNow -lt $end)
    }
}

function Save-Session([DateTime]$EndUtc, [string[]]$Sites) {
    Write-Json $StateFile ([ordered]@{
        EndUnix = ([DateTimeOffset]$EndUtc.ToUniversalTime()).ToUnixTimeSeconds()
        EndUtc  = $EndUtc.ToUniversalTime().ToString('u')   # for humans only
        Sites   = @($Sites)
        Domains = @(Get-DomainsToBlock $Sites)
    })
}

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
function Install-Enforcer([DateTime]$EndUtc) {
    if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
    # SYSTEM runs a copy in ProgramData so moving or deleting the download doesn't break it.
    if ($PSCommandPath -and ($PSCommandPath -ne $InstalledPs)) {
        Copy-Item -Path $PSCommandPath -Destination $InstalledPs -Force
    }

    $psExe  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument (
        "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstalledPs`" -Enforce")

    # Repeat every minute until well past the end; the task removes itself once the time is up.
    $window   = ($EndUtc - [DateTime]::UtcNow) + (New-TimeSpan -Days 1)
    $triggers = @(
        (New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(5) `
            -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration $window),
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -AtLogOn)
    )
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal `
        -Settings $settings -Description "$AppName - keeps blocked sites blocked until the session ends." `
        -Force | Out-Null
}

function Uninstall-Enforcer {
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop } catch { }
}

# ---------------------------------------------------------------------------
# Core actions
# ---------------------------------------------------------------------------
function Stop-ExpiredSession {
    Remove-HostsBlock | Out-Null
    if (Test-Path $StateFile) { Remove-Item $StateFile -Force }
    Uninstall-Enforcer
}

function Invoke-Enforce {
    $session = Get-Session
    if (-not $session -or -not $session.Active) {
        Stop-ExpiredSession
        Write-Log 'Session over: block removed, task deleted.'
        return
    }
    $domains = $session.Domains
    if (-not $domains -or $domains.Count -eq 0) { $domains = Get-DomainsToBlock $session.Sites }
    if (Set-HostsBlock $domains) { Write-Log "Block (re)applied: $($domains.Count) hostnames until $($session.EndUtc.ToString('u'))." }
}

function Start-BlockSession([string[]]$Sites, [TimeSpan]$Duration) {
    # Starts a session, or adds to the running one. A running session can be
    # extended and given more sites, never shortened or relaxed.
    $existing = Get-Session
    $endUtc   = [DateTime]::UtcNow + $Duration
    if ($existing -and $existing.Active) {
        if ($existing.EndUtc -gt $endUtc) { $endUtc = $existing.EndUtc }
        $Sites = @($existing.Sites) + @($Sites)
    }
    $Sites = @($Sites | ForEach-Object { ConvertTo-Domain $_ } | Where-Object { $_ } | Sort-Object -Unique)
    if ($Sites.Count -eq 0) { throw 'No valid websites in the list.' }

    Save-Session $endUtc $Sites
    Set-HostsBlock (Get-DomainsToBlock $Sites) | Out-Null
    Install-Enforcer $endUtc
    Write-Log "Session started/extended: $($Sites.Count) sites until $($endUtc.ToString('u'))."
    return Get-Session
}

function Format-Remaining([TimeSpan]$t) {
    if ($t.TotalSeconds -lt 0) { $t = [TimeSpan]::Zero }
    if ($t.Days -gt 0) { return '{0}d {1}h {2:00}m' -f $t.Days, $t.Hours, $t.Minutes }
    return '{0}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds
}

# ---------------------------------------------------------------------------
# Non-GUI entry points
# ---------------------------------------------------------------------------
if ($Enforce) {
    try { Invoke-Enforce } catch { Write-Log "ERROR: $($_.Exception.Message)" ; exit 1 }
    exit 0
}

if ($Status) {
    $s = Get-Session
    if ($s -and $s.Active) {
        "Blocking $($s.Sites.Count) sites until $($s.EndUtc.ToLocalTime()) ($(Format-Remaining ($s.EndUtc - [DateTime]::UtcNow)) left):"
        $s.Sites | ForEach-Object { "  $_" }
    } else { 'No blocking session running.' }
    exit 0
}

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------
if (-not (Test-IsAdmin)) {
    # Changing the hosts file and creating a SYSTEM task need admin rights.
    $psExe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $psExe -Verb RunAs -ArgumentList @(
        '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    exit
}

# Clean up a session that ended while the machine was off or the task was missing.
$startup = Get-Session
if ($startup -and -not $startup.Active) { Stop-ExpiredSession }
elseif (-not $startup) { Remove-HostsBlock | Out-Null }
elseif ($startup.Active -and -not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
    Install-Enforcer $startup.EndUtc   # task was deleted mid-session: put it back
    Invoke-Enforce
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$config = Read-Json $ConfigFile
$savedSites = if ($config -and $config.Sites) { @($config.Sites) } else { $DefaultSites }
$savedHours = if ($config -and $null -ne $config.Hours) { [int]$config.Hours } else { 1 }
$savedMins  = if ($config -and $null -ne $config.Minutes) { [int]$config.Minutes } else { 0 }

$font     = New-Object System.Drawing.Font('Segoe UI', 10)
$boldFont = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)

$form = New-Object System.Windows.Forms.Form
$form.Text = $AppName
$form.ClientSize = New-Object System.Drawing.Size(440, 560)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = $font

$status = New-Object System.Windows.Forms.Label
$status.Location = New-Object System.Drawing.Point(16, 14)
$status.Size = New-Object System.Drawing.Size(408, 56)
$status.Font = $boldFont
$form.Controls.Add($status)

$sitesLabel = New-Object System.Windows.Forms.Label
$sitesLabel.Text = 'Websites to block (one per line):'
$sitesLabel.Location = New-Object System.Drawing.Point(16, 76)
$sitesLabel.AutoSize = $true
$form.Controls.Add($sitesLabel)

$sitesBox = New-Object System.Windows.Forms.TextBox
$sitesBox.Multiline = $true
$sitesBox.ScrollBars = 'Vertical'
$sitesBox.AcceptsReturn = $true
$sitesBox.Location = New-Object System.Drawing.Point(16, 100)
$sitesBox.Size = New-Object System.Drawing.Size(408, 280)
$sitesBox.Text = ($savedSites -join "`r`n")
$form.Controls.Add($sitesBox)

$durLabel = New-Object System.Windows.Forms.Label
$durLabel.Text = 'Block for:'
$durLabel.Location = New-Object System.Drawing.Point(16, 396)
$durLabel.AutoSize = $true
$form.Controls.Add($durLabel)

$hours = New-Object System.Windows.Forms.NumericUpDown
$hours.Location = New-Object System.Drawing.Point(96, 393)
$hours.Size = New-Object System.Drawing.Size(64, 26)
$hours.Minimum = 0; $hours.Maximum = 720
$hours.Value = [Math]::Min([Math]::Max($savedHours, 0), 720)
$form.Controls.Add($hours)

$hLabel = New-Object System.Windows.Forms.Label
$hLabel.Text = 'hours'
$hLabel.Location = New-Object System.Drawing.Point(164, 396)
$hLabel.AutoSize = $true
$form.Controls.Add($hLabel)

$mins = New-Object System.Windows.Forms.NumericUpDown
$mins.Location = New-Object System.Drawing.Point(220, 393)
$mins.Size = New-Object System.Drawing.Size(64, 26)
$mins.Minimum = 0; $mins.Maximum = 59; $mins.Increment = 5
$mins.Value = [Math]::Min([Math]::Max($savedMins, 0), 59)
$form.Controls.Add($mins)

$mLabel = New-Object System.Windows.Forms.Label
$mLabel.Text = 'minutes'
$mLabel.Location = New-Object System.Drawing.Point(288, 396)
$mLabel.AutoSize = $true
$form.Controls.Add($mLabel)

$startBtn = New-Object System.Windows.Forms.Button
$startBtn.Location = New-Object System.Drawing.Point(16, 436)
$startBtn.Size = New-Object System.Drawing.Size(408, 44)
$startBtn.Font = $boldFont
$form.Controls.Add($startBtn)

$note = New-Object System.Windows.Forms.Label
$note.Location = New-Object System.Drawing.Point(16, 490)
$note.Size = New-Object System.Drawing.Size(408, 60)
$note.ForeColor = [System.Drawing.Color]::DimGray
$note.Text = "Blocks every browser and app. Once started, a session can be extended or " +
             "given more sites, but not shortened or cancelled - rebooting won't end it."
$form.Controls.Add($note)

function Update-Ui {
    $s = Get-Session
    if ($s -and $s.Active) {
        $left = $s.EndUtc - [DateTime]::UtcNow
        $status.ForeColor = [System.Drawing.Color]::Firebrick
        $status.Text = "BLOCKING $($s.Sites.Count) site(s)`n$(Format-Remaining $left) left - until $($s.EndUtc.ToLocalTime().ToString('g'))"
        $startBtn.Text = 'Add sites / extend session'
        $sitesLabel.Text = 'Blocked now (add more lines to block more):'
    } else {
        $status.ForeColor = [System.Drawing.Color]::SeaGreen
        $status.Text = "Not blocking.`nPick sites and a duration, then start."
        $startBtn.Text = 'Start blocking'
        $sitesLabel.Text = 'Websites to block (one per line):'
    }
    return $s
}

$script:wasActive = $false
$initial = Update-Ui
if ($initial -and $initial.Active) {
    $sitesBox.Text = ($initial.Sites -join "`r`n")
    $script:wasActive = $true
}

$startBtn.Add_Click({
    $lines = @($sitesBox.Text -split "`r?`n" | Where-Object { $_.Trim() })
    $valid = @($lines | ForEach-Object { ConvertTo-Domain $_ } | Where-Object { $_ })
    $bad   = @($lines | Where-Object { $_.Trim() -notmatch '^#' -and -not (ConvertTo-Domain $_) })
    $duration = New-TimeSpan -Hours ([int]$hours.Value) -Minutes ([int]$mins.Value)

    if ($valid.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('Add at least one website, e.g. reddit.com.', $AppName) | Out-Null; return
    }
    $current = Get-Session
    $running = $current -and $current.Active
    if ($duration.TotalMinutes -lt 1 -and -not $running) {
        [System.Windows.Forms.MessageBox]::Show('Pick a duration of at least 1 minute.', $AppName) | Out-Null; return
    }
    if ($bad.Count -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            "These lines aren't valid domains and will be skipped:`n`n$($bad -join "`n")`n`nContinue?",
            $AppName, 'YesNo', 'Warning')
        if ($r -ne 'Yes') { return }
    }

    $endLocal = (Get-Date) + $duration
    if ($running -and $current.EndUtc.ToLocalTime() -gt $endLocal) { $endLocal = $current.EndUtc.ToLocalTime() }
    $msg = "Block $($valid.Count) site(s) until $($endLocal.ToString('g'))?`n`n" +
           "You will NOT be able to cancel this early."
    if ([System.Windows.Forms.MessageBox]::Show($msg, $AppName, 'OKCancel', 'Question') -ne 'OK') { return }

    try {
        $form.Cursor = 'WaitCursor'
        Write-Json $ConfigFile ([ordered]@{ Sites = $valid; Hours = [int]$hours.Value; Minutes = [int]$mins.Value })
        $s = Start-BlockSession $valid $duration
        $sitesBox.Text = ($s.Sites -join "`r`n")
        $script:wasActive = $true
        Update-Ui | Out-Null
        [System.Windows.Forms.MessageBox]::Show(
            "Blocking is on.`n`nTabs that are already open may keep working until you restart the browser, " +
            "because browsers reuse open connections.", $AppName, 'OK', 'Information') | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Could not start blocking:`n`n$($_.Exception.Message)",
            $AppName, 'OK', 'Error') | Out-Null
    } finally { $form.Cursor = 'Default' }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    $s = Update-Ui
    if ($script:wasActive -and -not ($s -and $s.Active)) {
        # Time is up: lift the block now instead of waiting for the task's next run.
        $script:wasActive = $false
        try { Stop-ExpiredSession } catch { }
        Update-Ui | Out-Null
    }
})
$timer.Start()

[void]$form.ShowDialog()
$timer.Stop()
