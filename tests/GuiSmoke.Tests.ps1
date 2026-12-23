# Builds the real window from windows/FreedomBlocker.ps1 against stand-in WinForms classes
# (WinFormsStubs.cs) and clicks through it, plus the bookmark-link path. Any OS, PowerShell 7:
#   pwsh -NoProfile -File tests/GuiSmoke.Tests.ps1
# It catches mistakes the logic tests can't: bad property names, variable clashes, broken handlers.
$ErrorActionPreference = 'Stop'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("fb-gui-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path "$tmp/pd", "$tmp/sr/System32/drivers/etc" -Force | Out-Null
Set-Content "$tmp/sr/System32/drivers/etc/hosts" '127.0.0.1 localhost'

$src = Get-Content (Join-Path $PSScriptRoot '../windows/FreedomBlocker.ps1') -Raw
$stubs = (Resolve-Path (Join-Path $PSScriptRoot 'WinFormsStubs.cs')).Path
$src = $src.Replace('System.Windows.Forms.', 'FbStub.').Replace('System.Drawing.Font', 'FbStub.Font')
$src = [regex]::Replace($src, '(?m)^\s*Add-Type -AssemblyName \S+\s*$', '')
$src = $src.Replace("`$ErrorActionPreference = 'Stop'", "`$ErrorActionPreference = 'Stop'`nAdd-Type -Path '$stubs' -ReferencedAssemblies System.Drawing.Primitives, System.Collections, System.Console")
# Windows-only pieces: admin check, scheduled task, registry, DNS flush.
$fakes = @'
if ($false) {
function Install-Enforcer { $script:taskInstalled = $true }
function Uninstall-Enforcer { $script:taskInstalled = $false }
function Get-ScheduledTask { if ($script:taskInstalled) { 'task' } }
function Register-UrlProtocol { }
function Clear-DnsCaches { }
'@
$src = $src.Replace("if (-not (Test-IsAdmin)) {", $fakes.Replace("if (`$false) {", "") + "`nif (`$false) {")

$clicks = @'
$script:guiFailed = 0
function T($name, $cond) { if ($cond) { "PASS $name" } else { "FAIL $name"; $script:guiFailed++ } }
$MB = [FbStub.MessageBox]
T 'window built with preset lists' ($blockLists.Items.Count -eq 5 -and $listsBox.Items.Count -eq 5 -and $tabs.TabPages.Count -eq 3)
T 'one list ticked by default' (@(Get-CheckedIds $blockLists (Get-ListIds)).Count -eq 1)
T 'status says not blocking' ($statusLabel.Text -like 'Not blocking*')
T 'running list empty' ($activeBox.Items.Count -eq 1 -and $activeBox.Items[0] -eq '(nothing)')

$lockedBox.Checked = $false; $hours.Value = 0; $mins.Value = 2
$startBtn.PerformClick()
T 'Start blocking starts a session' (@((Get-EffectiveBlock).Active).Count -eq 1)
T 'status says blocking' ($statusLabel.Text -like 'BLOCKING*')
T 'running list shows it' ($activeBox.Items.Count -eq 1 -and $activeBox.Items[0] -ne '(nothing)')
$activeBox.SelectedIndex = 0
T 'Stop enabled for unlocked session' $stopBtn.Enabled
$before = (Get-EffectiveBlock).EndLocal
$plus15Btn.PerformClick()
T '+15 min extends' (((Get-EffectiveBlock).EndLocal - $before).TotalMinutes -ge 14.9)
$stopBtn.PerformClick()
T 'Stop ends it' (@((Get-EffectiveBlock).Active).Count -eq 0 -and $activeBox.Items[0] -eq '(nothing)')

$lockedBox.Checked = $true
$startBtn.PerformClick()
$activeBox.SelectedIndex = 0
T 'Stop disabled for locked session' (-not $stopBtn.Enabled -and $plus60Btn.Enabled)

$extraBox.Text = 'example.com'
$bookmarkBtn.PerformClick()
T 'Copy as bookmark copies a start link' ([FbStub.Clipboard]::Text -like 'freedomblocker://start?lists=*&sites=example.com&minutes=2&locked=1')

$newListBtn.PerformClick()
$listName.Text = 'Test list'; $listSites.Text = "a.com`r`nbad!!`r`nhttps://www.b.com/x"
$saveListBtn.PerformClick()
T 'New list saved and selected' ($listsBox.Items.Count -eq 6 -and $listsBox.SelectedIndex -eq 5 -and $listSites.Text -eq "a.com`r`nb.com")
T 'invalid line reported' ($MB::Shown[-1] -like '*bad!!*')
T 'new list offered on Block tab' ($blockLists.Items.Count -eq 6)
$listsBox.SelectedIndex = 0
T 'selecting a list loads it' ($listName.Text -eq $script:cfg.Lists[0].Name)
$listsBox.SelectedIndex = 5
$delListBtn.PerformClick()
T 'Delete removes the list' ($listsBox.Items.Count -eq 5)

$newSchedBtn.PerformClick()
$schedName.Text = 'Mornings'
$schedLists.SetItemChecked(1, $true)
$saveSchedBtn.PerformClick()
T 'New schedule saved' ($schedBox.Items.Count -eq 1 -and $schedBox.SelectedIndex -eq 0)
$schedBox.SelectedIndex = -1; $schedBox.SelectedIndex = 0
T 'selecting a schedule loads it' ($schedName.Text -eq 'Mornings' -and $fromPicker.Value.ToString('HH:mm') -eq '09:00')
$delSchedBtn.PerformClick()
T 'Delete removes the schedule' ($schedBox.Items.Count -eq 0)

for ($i = 0; $i -lt 31; $i++) { $timer.FireTick() }
T 'clock ticks without errors' $true
$bad = @($MB::Shown | Where-Object { $_ -like 'Error:*' -or ($_ -like 'Warning:*' -and $_ -notlike '*bad!!*') })
T 'no unexpected error boxes' ($bad.Count -eq 0)
if ($script:guiFailed) { exit 1 }
'@
$src = $src.Replace('[void]$form.ShowDialog()', $clicks + "`n[void]`$form.ShowDialog()")
$gen = Join-Path $tmp 'FreedomBlocker.gen.ps1'
Set-Content -Path $gen -Value $src -Encoding UTF8

$env:ProgramData = "$tmp/pd"; $env:SystemRoot = "$tmp/sr"
$failed = 0
& pwsh -NoProfile -File $gen
if ($LASTEXITCODE) { "FAIL window run (exit $LASTEXITCODE)"; $failed++ }

# Bookmark links: a start link blocks without opening the window; a stop link is refused.
Remove-Item "$tmp/pd/FreedomBlocker/sessions.json" -ErrorAction SilentlyContinue
& pwsh -NoProfile -File $gen -Url 'freedomblocker://start?lists=News&minutes=5' | Out-Null
$s = Get-Content "$tmp/pd/FreedomBlocker/sessions.json" -Raw | ConvertFrom-Json
if ($LASTEXITCODE -eq 0 -and @($s.Sessions).Count -eq 1 -and $s.Sessions[0].Name -eq 'News') { 'PASS start link starts a session' } else { 'FAIL start link'; $failed++ }
& pwsh -NoProfile -File $gen -Url 'freedomblocker://stop' | Out-Null
if ($LASTEXITCODE -eq 1) { 'PASS stop link refused' } else { 'FAIL stop link'; $failed++ }

Remove-Item $tmp -Recurse -Force
if ($failed) { "$failed failed"; exit 1 } else { 'All passed.' }
