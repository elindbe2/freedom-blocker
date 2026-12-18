<#
.SYNOPSIS
    Freedom Blocker - block distracting websites system-wide on Windows for a set time.

.DESCRIPTION
    Blocks sites through the Windows hosts file, so every browser (Chrome, Edge,
    Firefox, Brave, Opera...) and every app is blocked at once. A SYSTEM scheduled
    task re-applies the block every minute and at boot, so hand-editing the hosts
    file or rebooting does not end a session early. When the time is up the task
    removes the block and deletes itself.

    It can also be linked to the Freedom Blocker web app: sessions and schedules started
    there are synced every minute and enforced here, and locked ones keep running even
    if the computer goes offline.

    Run with no arguments to open the window. The scheduled task calls it with -Enforce.

.PARAMETER Enforce
    Used by the scheduled task: re-apply or lift the block according to the saved session.

.PARAMETER Status
    Print what is being blocked and exit.

.PARAMETER Link
    Link this computer to a web account: -Link -Server https://your-app.onrender.com -Code ABCD-EFGH
#>
[CmdletBinding()]
param(
    [switch]$Enforce,
    [switch]$Status,
    [switch]$Link,
    [string]$Server,
    [string]$Code
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------
$AppName     = 'Freedom Blocker'
$AppDir      = Join-Path $env:ProgramData 'FreedomBlocker'
$StateFile   = Join-Path $AppDir 'session.json'
$LinkFile    = Join-Path $AppDir 'link.json'
$SyncFile    = Join-Path $AppDir 'synced.json'
$ClientVersion = '2.0'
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
function Install-Enforcer {
    if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
    # SYSTEM runs a copy in ProgramData so moving or deleting the download doesn't break it.
    if ($PSCommandPath -and ($PSCommandPath -ne $InstalledPs)) {
        Copy-Item -Path $PSCommandPath -Destination $InstalledPs -Force
    }

    $psExe  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument (
        "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstalledPs`" -Enforce")

    # Every minute, every day, plus at boot and logon. The task deletes itself once there
    # is nothing left to block and the computer isn't linked to a web account.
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
# Core actions
# ---------------------------------------------------------------------------
function Get-NowUnix([int64]$Offset = 0) { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + $Offset }
function ConvertFrom-Unix([int64]$Unix) { [DateTimeOffset]::FromUnixTimeSeconds($Unix).UtcDateTime }

# ---------------------------------------------------------------------------
# Web account link and sync
# ---------------------------------------------------------------------------
function Get-Link {
    $l = Read-Json $LinkFile
    if ($l -and $l.Server -and $l.Token) { return $l }
    return $null
}

function Get-Synced {
    $s = Read-Json $SyncFile
    if ($s) { return $s }
    return [pscustomobject]@{ LastSyncUnix = 0; LastTryUnix = 0; PollSeconds = 60; OffsetSeconds = 0; Blocks = @(); Error = $null; DeviceName = $null }
}

function Get-ApiError($ErrorRecord) {
    try {
        $body = $ErrorRecord.ErrorDetails.Message | ConvertFrom-Json
        if ($body.error) { return [string]$body.error }
    } catch { }
    return $ErrorRecord.Exception.Message
}

function Invoke-Api([string]$BaseUrl, [string]$Path, $Body, [string]$Token, [int]$Timeout = 60) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $headers = @{}
    if ($Token) { $headers['Authorization'] = "Bearer $Token" }
    $json = $Body | ConvertTo-Json -Depth 5 -Compress
    Invoke-RestMethod -Method Post -Uri ($BaseUrl.TrimEnd('/') + $Path) -Headers $headers -UseBasicParsing `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec $Timeout
}

function Connect-Account([string]$BaseUrl, [string]$LinkCode) {
    $BaseUrl = $BaseUrl.Trim().TrimEnd('/')
    if ($BaseUrl -notmatch '^https?://') { $BaseUrl = "https://$BaseUrl" }
    # A free Render server can take a minute to wake up, hence the long timeout.
    $r = Invoke-Api $BaseUrl '/api/device/pair' @{
        code = $LinkCode.Trim(); hostname = $env:COMPUTERNAME; os = [Environment]::OSVersion.VersionString
    } $null 120
    Write-Json $LinkFile ([ordered]@{ Server = $BaseUrl; Token = $r.token; DeviceId = $r.deviceId; Name = $r.name; Account = $r.account })
    if (Test-Path $SyncFile) { Remove-Item $SyncFile -Force }
    Invoke-Sync -Force | Out-Null
    Invoke-Enforce
    Install-Enforcer
    Write-Log "Linked to $BaseUrl as '$($r.name)' ($($r.account))."
    return $r
}

function Invoke-Sync([switch]$Force) {
    $link = Get-Link
    if (-not $link) { return $false }
    $synced = Get-Synced
    $now = Get-NowUnix
    $poll = [Math]::Max(30, [int]$synced.PollSeconds)
    if (-not $Force -and ($now - [int64]$synced.LastTryUnix) -lt ($poll - 10)) { return $false }
    $cached = @($synced.Blocks | Where-Object { $_ })
    try {
        $r = Invoke-Api $link.Server '/api/device/sync' @{
            hostname = $env:COMPUTERNAME; version = $ClientVersion; blockingCount = (Get-EffectiveBlock).Domains.Count
        } $link.Token 90
        # Judge block times by the server's clock, so moving the PC clock forward doesn't end them early.
        $offset = [int64]$r.now - (Get-NowUnix)
        $ids = @($r.blocks | ForEach-Object { $_.id })
        # Fail closed: a locked block the server stops listing (lost data, removed device) still runs to its end.
        $keep = @($cached | Where-Object { $_.locked -and ($ids -notcontains $_.id) -and [int64]$_.endUnix -gt ($now + $offset) })
        Write-Json $SyncFile ([ordered]@{
            LastSyncUnix = $now; LastTryUnix = $now; PollSeconds = [int]$r.pollSeconds; OffsetSeconds = $offset
            Blocks = @(@($r.blocks) + $keep); Error = $null; DeviceName = [string]$r.device.name
        })
        return $true
    } catch {
        $msg = Get-ApiError $_
        $status = 0
        try { $status = [int]$_.Exception.Response.StatusCode } catch { }
        if ($status -eq 401) { $cached = @($cached | Where-Object { $_.locked }) }   # unlinked on the web: keep only locked blocks
        Write-Json $SyncFile ([ordered]@{
            LastSyncUnix = [int64]$synced.LastSyncUnix; LastTryUnix = $now; PollSeconds = $poll
            OffsetSeconds = [int64]$synced.OffsetSeconds; Blocks = $cached; Error = $msg; DeviceName = $synced.DeviceName
        })
        Write-Log "Sync failed: $msg"
        return $false
    }
}

# ---------------------------------------------------------------------------
# What to block right now: the local session plus synced blocks
# ---------------------------------------------------------------------------
function Get-EffectiveBlock {
    $sites  = New-Object System.Collections.Generic.List[string]
    $active = New-Object System.Collections.Generic.List[object]
    $local  = Get-Session
    if ($local -and $local.Active) {
        $sites.AddRange([string[]]@($local.Sites))
        $active.Add([pscustomobject]@{ Name = 'Started on this PC'; EndUtc = $local.EndUtc; Locked = $true; Count = $local.Sites.Count })
    }
    $synced = Get-Synced
    $offset = [int64]$synced.OffsetSeconds
    $now    = Get-NowUnix $offset
    $future = 0
    $next   = $null
    foreach ($b in @($synced.Blocks)) {
        if (-not $b) { continue }
        $start = [int64]$b.startUnix; $end = [int64]$b.endUnix
        if ($end -le $now) { continue }
        $future++
        if ($start -le $now) {
            $sites.AddRange([string[]]@($b.sites))
            $active.Add([pscustomobject]@{
                Name = [string]$b.name; EndUtc = (ConvertFrom-Unix ($end - $offset)); Locked = [bool]$b.locked; Count = @($b.sites).Count
            })
        } elseif (-not $next -or $start -lt $next.StartUnix) {
            $next = [pscustomobject]@{ Name = [string]$b.name; StartUnix = $start; StartUtc = (ConvertFrom-Unix ($start - $offset)) }
        }
    }
    $uniqueSites = @($sites | Where-Object { $_ } | Sort-Object -Unique)
    $endUtc = $null
    foreach ($a in $active) { if (-not $endUtc -or $a.EndUtc -gt $endUtc) { $endUtc = $a.EndUtc } }
    [pscustomobject]@{
        Sites         = $uniqueSites
        Domains       = @(if ($uniqueSites.Count) { Get-DomainsToBlock $uniqueSites })
        Active        = $active.ToArray()
        EndUtc        = $endUtc
        Next          = $next
        FutureSynced  = $future
    }
}

function Invoke-Enforce {
    $local = Get-Session
    if ($local -and -not $local.Active -and (Test-Path $StateFile)) { Remove-Item $StateFile -Force }
    $eff = Get-EffectiveBlock
    if ($eff.Domains.Count -gt 0) {
        if (Set-HostsBlock $eff.Domains) { Write-Log "Block applied: $($eff.Domains.Count) hostnames." }
    } elseif (Remove-HostsBlock) {
        Write-Log 'Nothing to block: block removed.'
    }
    if (-not (Get-Link) -and $eff.Domains.Count -eq 0 -and $eff.FutureSynced -eq 0) {
        Uninstall-Enforcer   # nothing left to do until the next session is started
    }
    return $eff
}

function Start-BlockSession([string[]]$Sites, [TimeSpan]$Duration) {
    # Starts a local session, or adds to the running one. A running session can be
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
    Invoke-Enforce | Out-Null
    Install-Enforcer
    Write-Log "Local session started/extended: $($Sites.Count) sites until $($endUtc.ToString('u'))."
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
    try { Invoke-Sync | Out-Null } catch { Write-Log "Sync error: $($_.Exception.Message)" }
    try { Invoke-Enforce | Out-Null } catch { Write-Log "ERROR: $($_.Exception.Message)"; exit 1 }
    exit 0
}

if ($Status) {
    $eff  = Get-EffectiveBlock
    $link = Get-Link
    if ($link) { "Linked to $($link.Server) as '$($link.Name)' ($($link.Account))." } else { 'Not linked to a web account.' }
    if ($eff.Active.Count) {
        "Blocking $($eff.Sites.Count) sites until $($eff.EndUtc.ToLocalTime()) ($(Format-Remaining ($eff.EndUtc - [DateTime]::UtcNow)) left):"
        foreach ($a in $eff.Active) { "  $($a.Name): $($a.Count) sites until $($a.EndUtc.ToLocalTime())$(if ($a.Locked) { ' (locked)' })" }
        $eff.Sites | ForEach-Object { "    $_" }
    } else { 'Nothing blocked right now.' }
    if ($eff.Next) { "Next: $($eff.Next.Name) at $($eff.Next.StartUtc.ToLocalTime())" }
    exit 0
}

if ($Link) {
    if (-not (Test-IsAdmin)) { Write-Error 'Run this from an administrator PowerShell.'; exit 1 }
    if (-not $Server -or -not $Code) { Write-Error 'Usage: FreedomBlocker.ps1 -Link -Server https://your-app.onrender.com -Code ABCD-EFGH'; exit 1 }
    try {
        $r = Connect-Account $Server $Code
        "Linked as '$($r.name)' to $($r.account)."
    } catch { Write-Error "Linking failed: $(Get-ApiError $_)"; exit 1 }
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

# Repair state: re-create the task if it was deleted while something still needs enforcing.
$eff0 = Get-EffectiveBlock
if (((Get-Link) -or $eff0.Domains.Count -gt 0 -or $eff0.FutureSynced -gt 0) -and
    -not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
    Install-Enforcer
}
Invoke-Enforce | Out-Null

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

# A download from the web app carries pairing.json, so it links itself on first run.
$pairingFile = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'pairing.json' } else { $null }
if ($pairingFile -and (Test-Path $pairingFile) -and -not (Get-Link)) {
    $pairing = Read-Json $pairingFile
    if ($pairing -and $pairing.server -and $pairing.code) {
        try {
            $r = Connect-Account $pairing.server $pairing.code
            Remove-Item $pairingFile -Force -ErrorAction SilentlyContinue
            [System.Windows.Forms.MessageBox]::Show(
                "This PC is linked to $($r.account) as '$($r.name)'.`n`nSessions and schedules you start in the web app now block sites here.",
                $AppName, 'OK', 'Information') | Out-Null
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                "Couldn't link to your web account:`n`n$(Get-ApiError $_)`n`nYou can try again with 'Link to web account'.",
                $AppName, 'OK', 'Warning') | Out-Null
        }
    }
}

$config = Read-Json $ConfigFile
$savedSites = if ($config -and $config.Sites) { @($config.Sites) } else { $DefaultSites }
$savedHours = if ($config -and $null -ne $config.Hours) { [int]$config.Hours } else { 1 }
$savedMins  = if ($config -and $null -ne $config.Minutes) { [int]$config.Minutes } else { 0 }

$font     = New-Object System.Drawing.Font('Segoe UI', 10)
$boldFont = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)

function New-Label($text, $x, $y, $w = 0, $h = 0) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    if ($w) { $l.Size = New-Object System.Drawing.Size($w, $h) } else { $l.AutoSize = $true }
    $form.Controls.Add($l)
    return $l
}
function New-Button($text, $x, $y, $w, $h) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $form.Controls.Add($b)
    return $b
}

$form = New-Object System.Windows.Forms.Form
$form.Text = $AppName
$form.ClientSize = New-Object System.Drawing.Size(440, 660)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = $font

$status = New-Label '' 16 12 408 76
$status.Font = $boldFont

$sitesLabel = New-Label 'Websites to block (one per line):' 16 94

$sitesBox = New-Object System.Windows.Forms.TextBox
$sitesBox.Multiline = $true
$sitesBox.ScrollBars = 'Vertical'
$sitesBox.AcceptsReturn = $true
$sitesBox.Location = New-Object System.Drawing.Point(16, 118)
$sitesBox.Size = New-Object System.Drawing.Size(408, 230)
$sitesBox.Text = ($savedSites -join "`r`n")
$form.Controls.Add($sitesBox)

New-Label 'Block for:' 16 364 | Out-Null
$hours = New-Object System.Windows.Forms.NumericUpDown
$hours.Location = New-Object System.Drawing.Point(96, 361)
$hours.Size = New-Object System.Drawing.Size(64, 26)
$hours.Minimum = 0; $hours.Maximum = 720
$hours.Value = [Math]::Min([Math]::Max($savedHours, 0), 720)
$form.Controls.Add($hours)
New-Label 'hours' 164 364 | Out-Null
$mins = New-Object System.Windows.Forms.NumericUpDown
$mins.Location = New-Object System.Drawing.Point(220, 361)
$mins.Size = New-Object System.Drawing.Size(64, 26)
$mins.Minimum = 0; $mins.Maximum = 59; $mins.Increment = 5
$mins.Value = [Math]::Min([Math]::Max($savedMins, 0), 59)
$form.Controls.Add($mins)
New-Label 'minutes' 288 364 | Out-Null

$startBtn = New-Button 'Start blocking' 16 402 408 44
$startBtn.Font = $boldFont

$note = New-Label ("Blocks every browser and app. A session started here can be extended or given " +
                   "more sites, but not shortened or cancelled - rebooting won't end it.") 16 454 408 44
$note.ForeColor = [System.Drawing.Color]::DimGray

$sep = New-Object System.Windows.Forms.Label
$sep.BorderStyle = 'Fixed3D'
$sep.Location = New-Object System.Drawing.Point(16, 508)
$sep.Size = New-Object System.Drawing.Size(408, 2)
$form.Controls.Add($sep)

$linkLabel = New-Label '' 16 518 408 70
$linkBtn = New-Button '' 16 600 200 40
$syncBtn = New-Button 'Sync now' 224 600 200 40

function Update-Ui {
    $eff = Get-EffectiveBlock
    if ($eff.Active.Count) {
        $left = $eff.EndUtc - [DateTime]::UtcNow
        $status.ForeColor = [System.Drawing.Color]::Firebrick
        $names = ($eff.Active | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', '
        $status.Text = "BLOCKING $($eff.Sites.Count) site(s)`n$(Format-Remaining $left) left - until $($eff.EndUtc.ToLocalTime().ToString('g'))`n$names"
    } else {
        $status.ForeColor = [System.Drawing.Color]::SeaGreen
        $nextText = if ($eff.Next) { "`nNext: $($eff.Next.Name) at $($eff.Next.StartUtc.ToLocalTime().ToString('g'))" } else { '' }
        $status.Text = "Not blocking.$nextText"
    }
    $local = Get-Session
    if ($local -and $local.Active) {
        $startBtn.Text = 'Add sites / extend this PC''s session'
        $sitesLabel.Text = 'Blocked by this PC''s session (add lines to block more):'
    } else {
        $startBtn.Text = 'Start blocking'
        $sitesLabel.Text = 'Websites to block (one per line):'
    }

    $link = Get-Link
    if ($link) {
        $synced = Get-Synced
        $when = if ([int64]$synced.LastSyncUnix -gt 0) {
            $ago = (Get-NowUnix) - [int64]$synced.LastSyncUnix
            if ($ago -lt 90) { 'just now' } elseif ($ago -lt 3600) { "$([int]($ago / 60)) min ago" } else { "$([int]($ago / 3600)) h ago" }
        } else { 'not yet' }
        $err = if ($synced.Error) { "`nLast try failed: $($synced.Error)" } else { '' }
        $name = if ($synced.DeviceName) { $synced.DeviceName } else { $link.Name }
        $linkLabel.ForeColor = if ($synced.Error) { [System.Drawing.Color]::DarkOrange } else { [System.Drawing.Color]::DimGray }
        $linkLabel.Text = "Linked to $($link.Account) as '$name'.`nSynced $when with $($link.Server)$err"
        $linkBtn.Text = 'Open web app'
        $syncBtn.Enabled = $true
    } else {
        $linkLabel.ForeColor = [System.Drawing.Color]::DimGray
        $linkLabel.Text = "Not linked. Link this PC to the web app to block it from your phone or on a schedule."
        $linkBtn.Text = 'Link to web account...'
        $syncBtn.Enabled = $false
    }
    return $eff
}

$initialLocal = Get-Session
if ($initialLocal -and $initialLocal.Active) { $sitesBox.Text = ($initialLocal.Sites -join "`r`n") }
$script:lastDomainCount = (Update-Ui).Domains.Count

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
        Update-Ui | Out-Null
        [System.Windows.Forms.MessageBox]::Show(
            "Blocking is on.`n`nTabs that are already open may keep working until you restart the browser, " +
            "because browsers reuse open connections.", $AppName, 'OK', 'Information') | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Could not start blocking:`n`n$($_.Exception.Message)",
            $AppName, 'OK', 'Error') | Out-Null
    } finally { $form.Cursor = 'Default' }
})

$linkBtn.Add_Click({
    $link = Get-Link
    if ($link) { Start-Process $link.Server; return }
    $url = [Microsoft.VisualBasic.Interaction]::InputBox(
        "Web app address (shown on the Devices page, under 'Linking code'):", $AppName, 'https://')
    if (-not $url -or $url -eq 'https://') { return }
    $linkCode = [Microsoft.VisualBasic.Interaction]::InputBox('Linking code (like ABCD-EFGH):', $AppName, '')
    if (-not $linkCode) { return }
    try {
        $form.Cursor = 'WaitCursor'
        $r = Connect-Account $url $linkCode
        Update-Ui | Out-Null
        [System.Windows.Forms.MessageBox]::Show("Linked to $($r.account) as '$($r.name)'.", $AppName, 'OK', 'Information') | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Linking failed:`n`n$(Get-ApiError $_)", $AppName, 'OK', 'Error') | Out-Null
    } finally { $form.Cursor = 'Default' }
})

$syncBtn.Add_Click({
    try {
        $form.Cursor = 'WaitCursor'
        Invoke-Sync -Force | Out-Null
        $script:lastDomainCount = (Invoke-Enforce).Domains.Count
    } finally { $form.Cursor = 'Default' }
    Update-Ui | Out-Null
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$script:ticks = 0
$timer.Add_Tick({
    $script:ticks++
    $eff = Update-Ui
    # Apply changes (a block starting or ending) right away instead of waiting for the task.
    if ($eff.Domains.Count -ne $script:lastDomainCount -or ($script:ticks % 30) -eq 0) {
        try { $script:lastDomainCount = (Invoke-Enforce).Domains.Count } catch { }
    }
})
$timer.Start()

[void]$form.ShowDialog()
$timer.Stop()
