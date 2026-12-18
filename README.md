# Freedom Blocker

A small Windows website blocker in the spirit of Freedom.to. Pick a list of sites and a
duration, press **Start**, and they're blocked in **every browser and app** until the timer
runs out. Switching browsers, rebooting or editing the hosts file won't end a session early.

No install, no account, no subscription: one PowerShell script that ships with Windows.

## Use it

1. Download or clone this folder somewhere permanent, e.g. `C:\Tools\FreedomBlocker`.
2. Double-click **`Freedom Blocker.bat`** and accept the admin prompt.
3. Edit the site list (one per line; `reddit.com`, `https://www.youtube.com/...`, anything works).
4. Set hours and minutes, then click **Start blocking**.

While a session runs, open the app again to see the time left. You can **add sites** or
**extend** the session, but you can't shorten or cancel it.

Restart your browser after starting: tabs already open can keep working for a minute or two
because browsers reuse open connections.

Check from a terminal with `powershell -File FreedomBlocker.ps1 -Status`.

## How it works

- **Hosts file.** Blocked domains are pointed at `0.0.0.0` / `::` in
  `C:\Windows\System32\drivers\etc\hosts`, inside a clearly marked section. Windows and
  every browser (Chrome, Edge, Firefox, Brave, Opera) check this file before DNS, even
  with "Secure DNS" / DNS-over-HTTPS turned on.
- **Enforcer task.** A scheduled task, `FreedomBlockerEnforcer`, runs as SYSTEM every
  minute, at boot and at logon. It puts the block back if it was edited out, and when
  the time is up it removes the block and deletes itself.
- **Variants.** For each site it also blocks `www.`, `m.`, `mobile.`, `old.` and other
  common subdomains, plus sister domains for the big ones (x.com ⇄ twitter.com,
  youtube.com → youtu.be, reddit.com → redd.it, facebook.com → messenger.com, ...).
  The list is `$Aliases` at the top of `FreedomBlocker.ps1`.

Files live in `C:\ProgramData\FreedomBlocker` (`session.json`, `config.json`, `enforcer.log`).

## Limits, honestly

This is friction, not a prison. You're an administrator on your own laptop, so you can
always get around it with enough effort, which is true of Freedom too.

- The hosts file has no wildcards, so an unusual subdomain (`foo.reddit.com`) isn't blocked
  unless you add it.
- A VPN or a browser proxy extension that does its own DNS (some VPNs, Tor, Opera's
  built-in VPN) skips the hosts file.
- An admin can delete the scheduled task or edit `session.json`. If the task goes missing,
  opening the app puts it back.
- Windows Defender occasionally flags hosts-file edits for very popular domains. If it
  does, allow the change in Windows Security.

## Emergency exit

`Emergency Uninstall.bat` (run as administrator) ends any session and removes everything.
It makes you type a sentence first, on purpose.
