# Freedom Blocker

A website blocker for Windows in the spirit of Freedom.to. It blocks sites in **every browser
and app**, for a set time or on a schedule, and with locked mode you can't back out.
Everything runs and is stored on your PC: no account, no server, no subscription.

## Features

- **Block lists:** comes with Social media, News, Video & streaming, Forums and Shopping; edit
  them or make your own
- **Sessions:** block one or more lists (plus any extra sites) for a few minutes up to 30 days.
  Extend a running session with +15 min or +1 hour.
- **Schedules:** recurring blocks like "weekdays 09:00 to 12:00", including overnight ones
  ("22:00 to 06:00")
- **Locked mode:**
  - A locked session can be extended but not stopped.
  - A locked schedule can't be edited, turned off or deleted while it's running.
  - The lists it uses can gain sites but not lose them while it runs.
- **Hard to get around:**
  - Works in every browser, because it blocks through Windows itself.
  - Rebooting doesn't end a block, and the hosts file is put back if you edit it.
  - Setting the Windows clock forward doesn't end a block early.
- Each site also blocks `www.`, `m.`, `old.` and similar subdomains, plus sister domains for
  the big ones (x.com and twitter.com, youtube.com and youtu.be, reddit.com and redd.it, ...)

## Install

1. Download this repo: **Code → Download ZIP** on GitHub. Before unzipping, right-click the
   zip → **Properties** → tick **Unblock** if it's there.
2. Move the `windows` folder somewhere permanent, e.g. `C:\Tools\FreedomBlocker`.
3. Double-click **`Freedom Blocker.bat`** and say Yes to the admin prompt.

The window has three tabs:

- **Block:** what's running now, and starting a session.
- **Lists:** your block lists.
- **Schedules:** recurring blocks.

If no window appears, run **`Troubleshoot.bat`** instead. It opens the app from a visible
PowerShell window that stays open, so any error can be read. Errors are also logged to
`C:\ProgramData\FreedomBlocker\FreedomBlocker-error.log`.

Restart your browser after a block starts: tabs that are already open can keep working for a
minute or two because browsers reuse open connections.

## Bookmarks

Freedom Blocker can be started from browser bookmarks in Chrome, Edge or Firefox. It registers
`freedomblocker://` links with Windows the first time you open the window.

- **Open the window:** make a bookmark whose URL is `freedomblocker://open`.
- **Start a preset block in one click:** on the Block tab, tick the lists and set the length and
  Locked, then click **Copy as bookmark**. Add a bookmark and paste the copied link as its URL.
  For example:

  ```
  freedomblocker://start?lists=Social%20media,Forums&hours=1&locked=1
  freedomblocker://start?lists=all&hours=4
  freedomblocker://start?sites=reddit.com,x.com&minutes=25
  ```

  Options: `lists` (names from the Lists tab, comma-separated, or `all`), `sites`, `hours`,
  `minutes`, `locked=1`.

The first time you click one, the browser asks whether to open Freedom Blocker: tick
**Always allow**. Windows then shows its admin prompt, and Freedom Blocker asks you to confirm
before it starts blocking, so a website can't start a block without you knowing. Links can only
open the app or start a block, never stop one.

For a summary in a terminal: `powershell -ExecutionPolicy Bypass -File FreedomBlocker.ps1 -Status`

## How it works

- Blocked domains point at `0.0.0.0` / `::` in `C:\Windows\System32\drivers\etc\hosts`, inside a
  marked section. Windows and all major browsers (Chrome, Edge, Firefox, Brave, Opera) read this
  file before DNS, even with "Secure DNS" turned on.
- A scheduled task, `FreedomBlockerEnforcer`, runs as SYSTEM every minute and at boot and logon.
  It applies whatever is due and undoes edits to the hosts file. It removes itself when no
  session is left to finish and no schedule is on. If it's deleted while needed, opening the
  app puts it back.
- Block times run on Windows' uptime counter, which the clock setting doesn't touch. Small
  differences from normal clock syncing are absorbed at most once an hour. After a reboot the
  clock is trusted again, but time never moves backwards.
- Data lives in `C:\ProgramData\FreedomBlocker`:
  - `config.json`: lists and schedules
  - `sessions.json`: sessions
  - `enforcer.log`: a log of what the task did

  Settings from the first version (one site list and a running session) are picked up automatically.

## Limits, honestly

This is friction, not a prison. You're an administrator on your own laptop, so you can always
get around it with enough effort. That's true of Freedom too.

- The hosts file has no wildcards, so an unusual subdomain isn't blocked unless you add it.
- VPNs, Tor and browser VPN or proxy features that do their own DNS skip the hosts file.
- An admin can delete the task or edit the files in `C:\ProgramData\FreedomBlocker`.
- Setting the clock forward and then rebooting does get past the clock protection.
- Windows Defender occasionally flags hosts-file edits for very popular domains. If it does,
  allow the change in Windows Security.

`Emergency Uninstall.bat` (run as administrator) ends everything and removes the app. It makes
you type a sentence first, on purpose.

## Tests

Both test suites run on any OS with PowerShell 7:

```bash
pwsh -NoProfile -File tests/FreedomBlocker.Tests.ps1   # blocking, schedules, locks, clock, links
pwsh -NoProfile -File tests/GuiSmoke.Tests.ps1         # builds the window with stand-in WinForms classes and clicks through it
```
