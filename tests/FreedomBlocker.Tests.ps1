# Logic tests for windows/FreedomBlocker.ps1 (no window, no admin, any OS):
#   pwsh -NoProfile -File tests/FreedomBlocker.Tests.ps1
# Loads the script's functions into a temp folder and fakes the scheduled task and DNS flush.
$ErrorActionPreference = 'Stop'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("fb-test-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path "$tmp/pd/FreedomBlocker", "$tmp/sr" -Force | Out-Null
$e=$null;$t=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../windows/FreedomBlocker.ps1'),[ref]$t,[ref]$e)
if ($e.Count) { throw "Parse errors: $($e -join '; ')" }
$env:ProgramData="$tmp/pd"; $env:SystemRoot="$tmp/sr"
# Functions, plus the constants assigned before the first entry point (if ($Enforce) ...).
$firstIf = ($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] } | Select-Object -First 1).Extent.StartLineNumber
foreach($s in $ast.EndBlock.Statements){
    if ($s -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
        ($s -is [System.Management.Automation.Language.AssignmentStatementAst] -and $s.Extent.StartLineNumber -lt $firstIf)) {
        . ([scriptblock]::Create($s.Extent.Text))
    }
}
$HostsPath="$tmp/hosts"; "127.0.0.1 localhost" | Set-Content $HostsPath
$script:failed = 0
$script:task = $false
function Install-Enforcer { $script:task = $true }; function Uninstall-Enforcer { $script:task = $false }
function Get-ScheduledTask { if ($script:task) { 'task' } }; function Clear-DnsCaches {}
function Check($name, $cond) { if ($cond) { "PASS $name" } else { "FAIL $name"; $script:failed++ } }
function Throws($sb) { try { & $sb; $false } catch { $true } }

# --- version 1 migration
$wall = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
'{"Sites":["reddit.com","x.com"],"Hours":2,"Minutes":5}' | Set-Content "$AppDir/config.json"
"{`"EndUnix`": $($wall + 600), `"Sites`": [`"reddit.com`"]}" | Set-Content "$AppDir/session.json"
$cfg = Get-Config
Check 'v1 list kept as My sites + presets' ($cfg.Lists[0].Name -eq 'My sites' -and $cfg.Lists.Count -eq 6 -and ($cfg.Lists[0].Sites -join ',') -eq 'reddit.com,x.com')
Check 'v1 hours kept' ($cfg.Hours -eq 2 -and $cfg.Minutes -eq 5)
$eff = Invoke-Enforce
Check 'v1 locked session still blocks' ($eff.Active.Count -eq 1 -and $eff.Active[0].Locked -and $eff.Sites -contains 'reddit.com')
Check 'v1 session file migrated' (-not (Test-Path "$AppDir/session.json") -and (Test-Path "$AppDir/sessions.json"))
Check 'hosts written' ((Get-Content $HostsPath) -contains '0.0.0.0 www.reddit.com')
Check 'locked v1 session cannot be stopped' (Throws { Update-Session 'v1' 0 -Stop })
Save-Config $cfg; Remove-Item "$AppDir/sessions.json"

# --- sessions
$cfg = Get-Config
$social = ($cfg.Lists | ? Name -eq 'Social media').Id
$forums = ($cfg.Lists | ? Name -eq 'Forums').Id
Start-BlockSession @($social) 'https://example.org/x, bad!!' 30 $false
$eff = Get-EffectiveBlock
Check 'session active with list + extra site' ($eff.Active.Count -eq 1 -and $eff.Sites -contains 'example.org' -and $eff.Sites -contains 'tiktok.com')
Check 'task installed' $script:task
$id = $eff.Active[0].Id
$end0 = (Get-Sessions)[0].EndUnix
Update-Session $id 15
Check 'extend adds 15 min' (((Get-Sessions)[0].EndUnix - $end0) -eq 900)
Update-Session $id 0 -Stop
$eff = Invoke-Enforce
Check 'unlocked stop ends it' ($eff.Active.Count -eq 0 -and -not ((Get-Content $HostsPath) -match 'tiktok'))
Sync-Enforcer
Check 'task removed when nothing left' (-not $script:task)
Start-BlockSession @($forums) '' 10 $true
Check 'locked stop refused' (Throws { Update-Session (Get-EffectiveBlock).Active[0].Id 0 -Stop })
Check 'no lists and no sites refused' (Throws { Start-BlockSession @() '' 10 $false })
Remove-Item "$AppDir/sessions.json"; Invoke-Enforce | Out-Null

# --- schedules
$now = Get-Date
$start = $now.AddHours(-1).ToString('HH:mm'); $end = $now.AddHours(1).ToString('HH:mm')
$sid = Save-BlockSchedule $null 'Now' @(0,1,2,3,4,5,6) $start $end @($forums) $true $true
$eff = Invoke-Enforce
Check 'running schedule blocks' ($eff.Active.Count -eq 1 -and $eff.Active[0].Kind -eq 'Schedule' -and $eff.Sites -contains 'reddit.com')
Check 'locked running schedule cannot be edited' (Throws { Save-BlockSchedule $sid 'x' @(1) '09:00' '10:00' @($forums) $false $false })
Check 'locked running schedule cannot be deleted' (Throws { Remove-BlockSchedule $sid })
$f = (Get-Config).Lists | ? Id -eq $forums
Check 'list in locked schedule cannot lose sites' (Throws { Save-BlockList $forums 'Forums' 'reddit.com' })
$r = Save-BlockList $forums 'Forums' ((@($f.Sites) + 'lobste.rs', 'not a site') -join "`n")
Check 'list in locked schedule can gain sites, invalid reported' ((Get-EffectiveBlock).Sites -contains 'lobste.rs' -and $r.Invalid -contains 'not a site')
Check 'list in locked schedule cannot be deleted' (Throws { Remove-BlockList $forums })
Check 'schedule keeps task needed' (Test-NeedsEnforcer (Get-TrustedNowUnix))

# unlocked schedule later today -> Next; overnight window math
$cfg = Get-Config; $cfg.Schedules = @(); Save-Config $cfg
$later = $now.AddHours(2).ToString('HH:mm'); $later2 = $now.AddHours(3).ToString('HH:mm')
$sid2 = Save-BlockSchedule $null 'Later' @(0,1,2,3,4,5,6) $later $later2 @($social) $false $true
$eff = Invoke-Enforce
Check 'future schedule not active, shown as next' ($eff.Active.Count -eq 0 -and $eff.Next.Name -eq 'Later')
$w = @(Get-ScheduleWindows ([pscustomobject]@{ Days = @(5); Start = '22:00'; End = '06:00' }) ([DateTime]'2026-12-19T02:00') 0)
Check 'overnight Friday 22:00-06:00 covers Sat 02:00' ($w.Count -eq 1 -and $w[0].Start -eq [DateTime]'2026-12-18T22:00' -and $w[0].End -eq [DateTime]'2026-12-19T06:00')
Check 'unlocked schedule can be deleted' (-not (Throws { Remove-BlockSchedule $sid2 }))
Check 'bad schedule input refused' ((Throws { Save-BlockSchedule $null 'x' @() '09:00' '10:00' @($social) $false $true }) -and (Throws { Save-BlockSchedule $null 'x' @(1) '09:00' '09:00' @($social) $false $true }))

# --- tamper-resistant clock
$wall = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $tick = Get-UptimeMs
"{`"BaseUnix`": $($wall - 7200), `"BaseTick`": $($tick - 3600000), `"RebasedUnix`": $($wall - 7200), `"LastUnix`": 0}" | Set-Content $ClockFile
$tr = Get-TrustedNowUnix
Check 'clock moved forward 1h is ignored' ([Math]::Abs(($wall - 3600) - $tr) -le 2)
"{`"BaseUnix`": $($wall + 500), `"BaseTick`": $($tick + 99999999), `"RebasedUnix`": 0, `"LastUnix`": $($wall + 500)}" | Set-Content $ClockFile
Check 'after reboot, time never goes backwards' ((Get-TrustedNowUnix) -eq ($wall + 500))
"{`"BaseUnix`": $($wall - 3610), `"BaseTick`": $($tick - 3600000), `"RebasedUnix`": $($wall - 7200), `"LastUnix`": 0}" | Set-Content $ClockFile
$tr = Get-TrustedNowUnix
Check 'small drift absorbed hourly' ([Math]::Abs($wall - $tr) -le 1 -and [int64](Read-Json $ClockFile).RebasedUnix -ge $wall - 1)
# --- bookmark links
$cfg = Get-Config
$p = ConvertFrom-BookmarkUrl 'freedomblocker://start?lists=social%20media,Forums&hours=1&minutes=30&locked=1' $cfg
Check 'link: lists by name (any case), length, locked' ($p.Action -eq 'start' -and $p.ListNames.Count -eq 2 -and $p.Minutes -eq 90 -and $p.Locked)
$p = ConvertFrom-BookmarkUrl 'FreedomBlocker:start/?sites=reddit.com+x.com&minutes=25' $cfg
Check 'link: Firefox-style form, sites only, unlocked' ($p.Sites -eq 'reddit.com x.com' -and $p.Minutes -eq 25 -and -not $p.Locked -and $p.ListIds.Count -eq 0)
Check 'link: open' ((ConvertFrom-BookmarkUrl 'freedomblocker://open' $cfg).Action -eq 'open')
Check 'link: lists=all' ((ConvertFrom-BookmarkUrl 'freedomblocker://start?lists=all&hours=2' $cfg).ListIds.Count -eq $cfg.Lists.Count)
Check 'link: no stop action' (Throws { ConvertFrom-BookmarkUrl 'freedomblocker://stop' $cfg })
Check 'link: unknown list refused' (Throws { ConvertFrom-BookmarkUrl 'freedomblocker://start?lists=Nope&hours=1' $cfg })
Check 'link: missing length refused' (Throws { ConvertFrom-BookmarkUrl 'freedomblocker://start?lists=News' $cfg })
Check 'link: nothing to block refused' (Throws { ConvertFrom-BookmarkUrl 'freedomblocker://start?hours=1' $cfg })
Check 'link: other schemes refused' (Throws { ConvertFrom-BookmarkUrl 'https://evil.example/?lists=all' $cfg })
$link = New-BookmarkUrl @('Social media', 'Video & streaming') 'https://www.example.com/x' 90 $true
Check 'link: built link is escaped' ($link -eq 'freedomblocker://start?lists=Social%20media%2CVideo%20%26%20streaming&sites=example.com&hours=1&minutes=30&locked=1')
$round = ConvertFrom-BookmarkUrl $link $cfg
Check 'link: built link round-trips' ($round.ListNames.Count -eq 2 -and $round.Sites -eq 'example.com' -and $round.Minutes -eq 90 -and $round.Locked)

Remove-Item $tmp -Recurse -Force
if ($script:failed) { "$script:failed failed"; exit 1 } else { 'All passed.' }
