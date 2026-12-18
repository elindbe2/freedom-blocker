# Freedom Blocker

Block distracting websites on your computers for as long as you choose, from a web
dashboard, in the spirit of Freedom.to. Start a session from your phone, set recurring
schedules ("weekdays 9 to 12"), and lock them so you can't back out.

Two parts:

- **Web app** (`server/`, `public/`): accounts, block lists, sessions, schedules, devices.
  Node + Express, plain JS front end, deploys to Render like SpeakUp.
- **Windows app** (`windows/`): does the actual blocking through the Windows hosts file, so
  it covers **every browser and app**. Switching browsers doesn't get around it. It checks in
  with the web app every minute, and also works on its own without an account.

A web page can't block sites on a computer by itself. That's why Freedom has device apps too,
and why this does.

## Features

- Block lists (starts with Social media, News, Video, Forums, Shopping; edit freely)
- Sessions: block now for 25 min to 30 days, on all devices or chosen ones, with extra one-off sites
- Recurring schedules in your time zone, including overnight ones
- **Locked mode:** a locked session can be extended but not stopped. A locked schedule can't
  be edited, turned off or deleted while it's running. A device can't be removed during a
  locked block.
- Each site also blocks `www.`, `m.`, `old.` and similar subdomains, plus sister domains for
  the big ones (x.com and twitter.com, youtube.com and youtu.be, reddit.com and redd.it, ...)
- **Fails closed:** the PC caches the next 24 hours of blocks. Offline, it keeps blocking. If
  the server loses its data or the device is unlinked, locked blocks still run to the end.
- Block times are judged by the server's clock, so changing the PC's clock doesn't end a block early.
- Installable to the phone home screen (PWA)

## Run it locally

```bash
npm install
npm start          # http://localhost:3000
npm test
```

The first account to sign up is the owner. After that sign-ups are closed unless
`ALLOW_SIGNUP=true`.

## Hosting on Render

1. In Render: **New → Blueprint**, pick this repo. `render.yaml` sets up the service.
2. **Storage (important).** Render's free web services have no permanent disk, so the default
   `data/data.json` is wiped on every deploy and restart. Set `DATABASE_URL` to a Postgres
   database so accounts and lists last:
   - [Neon](https://neon.tech) free tier works well. Create a project and paste its connection
     string into `DATABASE_URL`.
   - Render's own free Postgres works too, but it expires after 30 days.
   - Or use a paid Render plan with a disk and set `DATA_DIR` to the disk's mount path.

   Even if the data is lost, linked PCs keep enforcing locked blocks until they end.
3. Open the site, create your account, then go to **Devices → Add Windows PC**.

**Free-plan hours.** Linked PCs check in every `POLL_SECONDS` (default 60), which keeps the
service awake around the clock: about 744 of the workspace's 750 free hours a month. That
allowance is shared with SpeakUp and any other free services. Options:

- Upgrade this one service to Starter ($7/month): always on, no limits to worry about.
- Or raise `POLL_SECONDS` (e.g. `1800`) so it can sleep. Schedules still start on time, since
  PCs cache them a day ahead. A session started from the web just takes up to that long to
  reach the PC, plus about a minute for the server to wake up.

| Variable | Default | What it does |
| --- | --- | --- |
| `DATABASE_URL` | none | Postgres connection string. Without it, data goes in `DATA_DIR/data.json` |
| `DATA_DIR` | `./data` | Where the JSON data file goes if there's no database |
| `SESSION_SECRET` | generated | Signs login cookies (the blueprint generates one) |
| `POLL_SECONDS` | `60` | How often PCs check in (minimum 30) |
| `ALLOW_SIGNUP` | off | `true` lets more people create accounts |
| `PUBLIC_URL` | request host | Address baked into Windows downloads, if it differs |

## Windows app

From the web app: **Devices → Add Windows PC → download**. Unzip, move the folder somewhere
permanent (e.g. `C:\Tools\FreedomBlocker`), and double-click **`Freedom Blocker.bat`**. The
download contains a one-time code, so the PC links itself to your account. To link by hand:
**Linking code** in the web app, then **Link to web account** in the window, or run:

```powershell
powershell -ExecutionPolicy Bypass -File FreedomBlocker.ps1 -Link -Server https://your-app.onrender.com -Code ABCD-EFGH
```

The window also starts local sessions without an account, and shows what's blocked and why.
Run `FreedomBlocker.ps1 -Status` for the same information in a terminal.

How it blocks:

- Blocked domains point at `0.0.0.0` / `::` in `C:\Windows\System32\drivers\etc\hosts`, inside
  a marked section. Windows and all major browsers read this file before DNS, even with
  "Secure DNS" turned on.
- A scheduled task, `FreedomBlockerEnforcer`, runs as SYSTEM every minute and at boot. It syncs
  with the web app, then puts the block back if it was edited out. If the task is deleted,
  opening the app re-creates it.
- Tabs that are already open can keep working for a minute or two until the browser drops its
  open connections. Restarting the browser makes the block immediate.
- Files live in `C:\ProgramData\FreedomBlocker`.

### Limits, honestly

This is friction, not a prison. You're an administrator on your own laptop, so you can always
get around it with enough effort. That's true of Freedom too.

- The hosts file has no wildcards, so an unusual subdomain isn't blocked unless you add it.
- VPNs, Tor and browser VPN or proxy features that do their own DNS skip the hosts file.
- An admin can delete the task, or edit files in `C:\ProgramData\FreedomBlocker`.
- Windows Defender occasionally flags hosts-file edits for very popular domains. If it does,
  allow the change in Windows Security.

`windows/Emergency Uninstall.bat` (run as administrator) ends everything and removes the app.
It makes you type a sentence first, on purpose.
