# Freedom Blocker

Blocks the websites you choose, in every browser on a Windows PC, for as long as you choose. When you
open a blocked site you get your own list instead: **Things to do besides YouTube**.

It's one program with a web page for its controls. No account, no server, nothing sent anywhere.

## Install

1. Download [FreedomBlocker-Setup.exe](https://github.com/elindbe2/freedom-blocker/releases/latest/download/FreedomBlocker-Setup.exe)
   and run it (Windows 10 or 11).
2. Windows may say it "protected your PC", because the program isn't signed. Choose **More info**, then **Run anyway**.
3. Press **OK**, then **Yes** when Windows asks for permission.

Your browser opens the page at <http://localhost:7373/>. Bookmark it, or use the shortcut on the desktop or
Start menu. Add `?minutes=30` to the address for a bookmark that has a length already picked.

If you had the earlier PowerShell version, installing this one removes it.

## Use

- Pick a length and press **Start blocking**. Tick **Lock it** if you don't want to be able to stop early.
- **Sites to block** starts with YouTube on. Switch on others or add your own. While a block is running you
  can add sites but not take them off.
- **Things to do besides YouTube** is yours to edit. An entry can have a link. **Pick one for me** chooses.

## Good to know

- If a blocked site is already open, its connections are closed when the block starts. A video that's
  already playing comes from different servers, so it can play to the end, but the next one won't load.
- Starting a block can interrupt other Google services for a moment, because they share servers with YouTube.
  Apps that use UDP port 443, such as some VPNs, can lose up to 45 seconds.
- Firefox blocks straight away too, but it's slower to notice than Chrome and Edge. If YouTube was open in it,
  expect error pages for up to about five minutes before your list shows, and a similar wait after a block.
  Closing and reopening Firefox skips the wait.
- If Firefox is open while you install this or add a site, close it and open it again. The page reminds you.
- It blocks the site's main address plus `www.`, `m.` and the other addresses known for the big sites. The
  Windows hosts file has no wildcards, so for a site with unusual subdomains, add those too.
- A VPN or proxy that looks up addresses itself can get round it.
- A locked block survives restarts, clock changes, editing the hosts file and killing the program. You're
  still the administrator of your own PC, so it's a strong speed bump rather than a prison.

## What it changes on the PC

- A Windows service, `FreedomBlocker`, that starts with Windows.
- A marked section in the hosts file while a block is running. Everything else in the file is left alone.
- An extra address, 192.0.2.66, on the PC's internal loopback connection while a block is running and for 16
  minutes after. It's reserved for documentation, so no website uses it. Your list is served from there.
- Temporary Windows Firewall rules at the start of a block, so browsers can't carry on over a connection or
  address they already had. One lasts 45 seconds. The other only affects Firefox and lasts 16 minutes.
- A Firefox policy that keeps the sites on your list out of its Secure DNS, which could otherwise skip a block.
  Firefox's settings will say your browser is "managed by your organization". That's only this.
- A certificate in Windows' trusted list, so that browsers accept your list at `https://www.youtube.com`.
  It's made on your PC, it's limited to the sites on your list, and the key that signed it is thrown away at
  once, so it can't be used to vouch for anything else. Turn off **Show my list in place of blocked sites** to
  remove it. Sites are still blocked, but you see the browser's error page.
- While a site is blocked, requests for it reach this program instead. It answers with your list and doesn't
  store or log them.
- Files in `C:\Program Files\FreedomBlocker` and `C:\ProgramData\FreedomBlocker`.

## Remove

Windows Settings, Apps, Freedom Blocker, Uninstall. This waits for a locked block to finish. If you
must remove it during one, press Windows+R, paste this and press Enter:

```
"C:\Program Files\FreedomBlocker\FreedomBlocker.exe" uninstall --force
```

If a block won't end, whichever version started it, run
[Unblock.bat](https://github.com/elindbe2/freedom-blocker/releases/latest/download/Unblock.bat). It ends the block, removes the
app and says what it found.

## Build and test

`./build.sh` makes `dist/FreedomBlocker.exe` from Linux, a Mac or Windows; it needs only Go.
`go run .` on Linux or a Mac serves the page against a throwaway hosts file, for working on the design.

Every push is tested on a real Windows machine by GitHub Actions: installing with a double-click, blocking in
Chrome, Edge and Firefox, trying to get round a locked block, a Defender scan, and uninstalling.

The starting list is `defaults/things.json`. A `defaults/things.local.json` next to it is used instead if
there is one, and is never committed.
