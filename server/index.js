import express from "express";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { execSync } from "node:child_process";
import { zipSync, strToU8 } from "fflate";
import { Store } from "./store.js";
import {
  newId,
  sha256,
  hashPassword,
  verifyPassword,
  signSession,
  readSession,
  parseCookies,
  pairingCode,
} from "./auth.js";
import { parseDomains, PRESET_LISTS } from "./domains.js";
import {
  blocksFor,
  activeBlocks,
  isValidTimeZone,
  parseHHMM,
  scheduleLockedNow,
  listLockedNow,
  deviceLockedNow,
} from "./schedule.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, "..");

const VERSION = (() => {
  const fromEnv = process.env.RENDER_GIT_COMMIT || process.env.SOURCE_COMMIT;
  if (fromEnv) return fromEnv.slice(0, 7);
  try {
    return execSync("git log -1 --format=%h", { cwd: __dirname, stdio: ["ignore", "pipe", "ignore"] }).toString().trim() || "unknown";
  } catch {
    return "unknown";
  }
})();

const POLL_SECONDS = Math.max(30, Number(process.env.POLL_SECONDS) || 60);
const MAX_MINUTES = 30 * 24 * 60;
const COOKIE = "fb_session";

export async function createApp({ store } = {}) {
  store ??= await new Store({ databaseUrl: process.env.DATABASE_URL, dataDir: process.env.DATA_DIR }).init();
  if (!process.env.SESSION_SECRET && !store.meta.secret) {
    store.meta.secret = newId(32);
    await store.save();
  }
  const secret = process.env.SESSION_SECRET || store.meta.secret;

  const app = express();
  app.disable("x-powered-by");
  app.set("trust proxy", 1);

  // ---------------------------------------------------------------- helpers
  const hits = new Map();
  function rateLimit(max, windowMs) {
    return (req, res, next) => {
      const key = `${req.route?.path || req.path}|${req.ip}`;
      const now = Date.now();
      const rec = hits.get(key) || { n: 0, t: now };
      if (now - rec.t > windowMs) Object.assign(rec, { n: 0, t: now });
      rec.n++;
      hits.set(key, rec);
      if (rec.n > max) return res.status(429).json({ error: "Too many tries. Wait a minute and try again." });
      next();
    };
  }
  setInterval(() => {
    const cutoff = Date.now() - 10 * 60 * 1000;
    for (const [k, v] of hits) if (v.t < cutoff) hits.delete(k);
  }, 60 * 1000).unref();

  class HttpError extends Error {
    constructor(status, message) {
      super(message);
      this.status = status;
    }
  }
  const fail = (status, message) => {
    throw new HttpError(status, message);
  };

  const users = () => Object.values(store.users);
  const findUserByEmail = (email) => users().find((u) => u.email === email);
  const signupOpen = () => users().length === 0 || process.env.ALLOW_SIGNUP === "true";

  function setLoginCookie(req, res, user) {
    const value = signSession(secret, user.id, user.stamp);
    res.setHeader(
      "Set-Cookie",
      `${COOKIE}=${value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${30 * 86400}${req.secure ? "; Secure" : ""}`,
    );
  }

  function requireUser(req, res, next) {
    const s = readSession(secret, parseCookies(req.headers.cookie)[COOKIE]);
    const user = s && store.users[s.userId];
    if (!user || user.stamp !== s.stamp) return res.status(401).json({ error: "Please log in." });
    req.user = user;
    next();
  }

  function requireDevice(req, res, next) {
    const m = /^Bearer\s+(\S+)$/i.exec(req.headers.authorization || "");
    if (m) {
      const hash = sha256(m[1]);
      for (const user of users()) {
        const device = user.devices.find((d) => d.tokenHash === hash);
        if (device) {
          req.user = user;
          req.device = device;
          return next();
        }
      }
    }
    res.status(401).json({ error: "Unknown device. Link it again from the web app." });
  }

  const byId = (arr, id, what) => arr.find((x) => x.id === id) || fail(404, `${what} not found.`);
  const str = (v, max = 80) => String(v ?? "").trim().slice(0, max);

  function cleanIds(ids, pool) {
    if (ids == null) return null;
    if (!Array.isArray(ids)) fail(400, "Expected a list of ids.");
    const valid = new Set(pool.map((x) => x.id));
    const out = [...new Set(ids.map(String))].filter((id) => valid.has(id));
    return out;
  }

  const toUnix = (ms) => Math.floor(ms / 1000);

  function deviceView(user, d, now) {
    return {
      id: d.id,
      name: d.name,
      linked: !!d.tokenHash,
      hostname: d.hostname || null,
      os: d.os || null,
      clientVersion: d.clientVersion || null,
      lastSeenMs: d.lastSeenMs || null,
      online: !!d.lastSeenMs && now - d.lastSeenMs < POLL_SECONDS * 3 * 1000,
      blockingCount: d.blockingCount ?? null,
      locked: deviceLockedNow(user, d.id, now),
      createdMs: d.createdMs,
    };
  }

  function meView(user) {
    const now = Date.now();
    return {
      now,
      version: VERSION,
      pollSeconds: POLL_SECONDS,
      user: { email: user.email, timezone: user.timezone },
      lists: user.lists.map((l) => ({ ...l, locked: listLockedNow(user, l.id, now) })),
      devices: user.devices.map((d) => deviceView(user, d, now)),
      schedules: user.schedules.map((s) => ({ ...s, lockedNow: scheduleLockedNow(user, s, now) })),
      active: activeBlocks(user, null, now),
      upcoming: blocksFor(user, null, now, 7 * 86400_000).filter((b) => b.startMs > now),
      presets: PRESET_LISTS,
    };
  }

  function pruneSessions(user) {
    const now = Date.now();
    const old = user.sessions.filter((s) => s.cancelledMs || s.endMs < now);
    if (old.length > 50) {
      const drop = new Set(old.sort((a, b) => b.endMs - a.endMs).slice(50).map((s) => s.id));
      user.sessions = user.sessions.filter((s) => !drop.has(s.id));
    }
  }

  // ---------------------------------------------------------------- middleware
  app.use("/api", express.json({ limit: "256kb" }));

  // Cookie-authenticated writes must be JSON from this site, which a cross-site form can't send.
  app.use("/api", (req, res, next) => {
    if (req.method === "GET" || req.path.startsWith("/device/")) return next();
    const origin = req.headers.origin;
    if (origin) {
      try {
        if (new URL(origin).host !== req.headers.host) return res.status(403).json({ error: "Cross-site request refused." });
      } catch {
        return res.status(403).json({ error: "Cross-site request refused." });
      }
    }
    if (!req.is("application/json")) return res.status(415).json({ error: "Send JSON." });
    next();
  });

  app.get("/healthz", (req, res) => res.type("text").send(`ok ${VERSION}`));

  // ---------------------------------------------------------------- accounts
  app.get("/api/config", (req, res) => res.json({ signupOpen: signupOpen(), version: VERSION }));

  app.post("/api/signup", rateLimit(10, 60_000), async (req, res) => {
    if (!signupOpen()) fail(403, "Sign-ups are closed on this server.");
    const email = str(req.body?.email, 200).toLowerCase();
    const password = String(req.body?.password ?? "");
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) fail(400, "Enter a valid email address.");
    if (password.length < 8) fail(400, "Use a password of at least 8 characters.");
    if (findUserByEmail(email)) fail(409, "That email already has an account. Log in instead.");
    const tz = isValidTimeZone(req.body?.timezone) ? String(req.body.timezone) : "UTC";
    const user = {
      id: newId(),
      email,
      passHash: await hashPassword(password),
      stamp: newId(6),
      createdMs: Date.now(),
      timezone: tz,
      lists: PRESET_LISTS.map((p) => ({ id: newId(), name: p.name, domains: [...p.domains].sort() })),
      devices: [],
      sessions: [],
      schedules: [],
    };
    store.users[user.id] = user;
    await store.save();
    setLoginCookie(req, res, user);
    res.json(meView(user));
  });

  app.post("/api/login", rateLimit(10, 60_000), async (req, res) => {
    const email = str(req.body?.email, 200).toLowerCase();
    const user = findUserByEmail(email);
    const ok = await verifyPassword(req.body?.password, user?.passHash || "scrypt:00:00");
    if (!user || !ok) fail(401, "Wrong email or password.");
    setLoginCookie(req, res, user);
    res.json(meView(user));
  });

  app.post("/api/logout", (req, res) => {
    res.setHeader("Set-Cookie", `${COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0`);
    res.json({ ok: true });
  });

  app.get("/api/me", requireUser, (req, res) => res.json(meView(req.user)));

  app.patch("/api/me", requireUser, async (req, res) => {
    if (req.body?.timezone !== undefined) {
      if (!isValidTimeZone(req.body.timezone)) fail(400, "Unknown time zone.");
      req.user.timezone = String(req.body.timezone);
    }
    await store.save();
    res.json(meView(req.user));
  });

  app.post("/api/me/password", requireUser, rateLimit(10, 60_000), async (req, res) => {
    if (!(await verifyPassword(req.body?.current, req.user.passHash))) fail(403, "Current password is wrong.");
    const next = String(req.body?.next ?? "");
    if (next.length < 8) fail(400, "Use a password of at least 8 characters.");
    req.user.passHash = await hashPassword(next);
    req.user.stamp = newId(6); // logs out other browsers
    await store.save();
    setLoginCookie(req, res, req.user);
    res.json({ ok: true });
  });

  // ---------------------------------------------------------------- block lists
  function readList(body) {
    const name = str(body?.name) || "Untitled list";
    const { domains, invalid } = parseDomains(body?.domains);
    return { name, domains, invalid };
  }

  app.post("/api/lists", requireUser, async (req, res) => {
    if (req.user.lists.length >= 50) fail(400, "That's a lot of lists. Delete one first.");
    const { name, domains, invalid } = readList(req.body);
    const list = { id: newId(), name, domains };
    req.user.lists.push(list);
    await store.save();
    res.json({ ...meView(req.user), invalid });
  });

  app.put("/api/lists/:id", requireUser, async (req, res) => {
    const list = byId(req.user.lists, req.params.id, "List");
    const { name, domains, invalid } = readList(req.body);
    if (listLockedNow(req.user, list.id, Date.now())) {
      const removed = list.domains.filter((d) => !domains.includes(d));
      if (removed.length) fail(409, `A locked schedule is using this list, so sites can't be removed until it ends (${removed.join(", ")}).`);
    }
    list.name = name;
    list.domains = domains;
    await store.save();
    res.json({ ...meView(req.user), invalid });
  });

  app.delete("/api/lists/:id", requireUser, async (req, res) => {
    const list = byId(req.user.lists, req.params.id, "List");
    if (listLockedNow(req.user, list.id, Date.now())) fail(409, "A locked schedule is using this list right now.");
    req.user.lists = req.user.lists.filter((l) => l !== list);
    for (const s of req.user.schedules) s.listIds = s.listIds.filter((id) => id !== list.id);
    await store.save();
    res.json(meView(req.user));
  });

  // ---------------------------------------------------------------- sessions
  app.post("/api/sessions", requireUser, async (req, res) => {
    const user = req.user;
    const listIds = cleanIds(req.body?.listIds || [], user.lists);
    const extra = parseDomains(req.body?.sites || "").domains;
    const sites = [...new Set([...user.lists.filter((l) => listIds.includes(l.id)).flatMap((l) => l.domains), ...extra])].sort();
    if (!sites.length) fail(400, "Pick at least one list or add a site.");
    const minutes = Math.round(Number(req.body?.minutes));
    if (!(minutes >= 1 && minutes <= MAX_MINUTES)) fail(400, "Pick a length between 1 minute and 30 days.");
    const deviceIds = cleanIds(req.body?.deviceIds, user.devices);
    const now = Date.now();
    let startMs = now;
    if (req.body?.startMs != null) {
      startMs = Math.max(now, Number(req.body.startMs));
      if (!Number.isFinite(startMs) || startMs > now + 30 * 86400_000) fail(400, "Start time must be within 30 days.");
    }
    const session = {
      id: newId(),
      name: str(req.body?.name) || user.lists.filter((l) => listIds.includes(l.id)).map((l) => l.name).join(" + ") || "Custom",
      sites,
      listIds,
      deviceIds: deviceIds?.length ? deviceIds : null,
      startMs,
      endMs: startMs + minutes * 60_000,
      locked: !!req.body?.locked,
      createdMs: now,
      cancelledMs: null,
    };
    user.sessions.push(session);
    pruneSessions(user);
    await store.save();
    res.json(meView(user));
  });

  app.post("/api/sessions/:id/extend", requireUser, async (req, res) => {
    const s = byId(req.user.sessions, req.params.id, "Session");
    const minutes = Math.round(Number(req.body?.minutes));
    if (!(minutes >= 1 && minutes <= MAX_MINUTES)) fail(400, "Pick between 1 minute and 30 days.");
    if (s.cancelledMs || s.endMs <= Date.now()) fail(409, "That session has already ended.");
    s.endMs += minutes * 60_000;
    await store.save();
    res.json(meView(req.user));
  });

  app.post("/api/sessions/:id/cancel", requireUser, async (req, res) => {
    const s = byId(req.user.sessions, req.params.id, "Session");
    if (s.locked && s.endMs > Date.now()) fail(409, "This session is locked. It ends on its own when time runs out.");
    s.cancelledMs = Date.now();
    await store.save();
    res.json(meView(req.user));
  });

  // ---------------------------------------------------------------- schedules
  function readSchedule(user, body) {
    const days = [...new Set((Array.isArray(body?.days) ? body.days : []).map(Number))].filter((d) => d >= 0 && d <= 6).sort();
    if (!days.length) fail(400, "Pick at least one day.");
    if (!parseHHMM(body?.start) || !parseHHMM(body?.end)) fail(400, "Times must look like 09:00.");
    if (body.start === body.end) fail(400, "Start and end can't be the same time.");
    const listIds = cleanIds(body?.listIds || [], user.lists);
    if (!listIds.length) fail(400, "Pick at least one list.");
    const deviceIds = cleanIds(body?.deviceIds, user.devices);
    return {
      name: str(body?.name) || "Schedule",
      days,
      start: body.start,
      end: body.end,
      listIds,
      deviceIds: deviceIds?.length ? deviceIds : null,
      locked: !!body?.locked,
      enabled: body?.enabled !== false,
    };
  }

  app.post("/api/schedules", requireUser, async (req, res) => {
    if (req.user.schedules.length >= 50) fail(400, "Too many schedules.");
    req.user.schedules.push({ id: newId(), ...readSchedule(req.user, req.body) });
    await store.save();
    res.json(meView(req.user));
  });

  app.put("/api/schedules/:id", requireUser, async (req, res) => {
    const s = byId(req.user.schedules, req.params.id, "Schedule");
    if (scheduleLockedNow(req.user, s, Date.now())) fail(409, "This schedule is locked and running. Change it after it ends.");
    Object.assign(s, readSchedule(req.user, req.body));
    await store.save();
    res.json(meView(req.user));
  });

  app.delete("/api/schedules/:id", requireUser, async (req, res) => {
    const s = byId(req.user.schedules, req.params.id, "Schedule");
    if (scheduleLockedNow(req.user, s, Date.now())) fail(409, "This schedule is locked and running. Delete it after it ends.");
    req.user.schedules = req.user.schedules.filter((x) => x !== s);
    await store.save();
    res.json(meView(req.user));
  });

  // ---------------------------------------------------------------- devices (dashboard side)
  app.post("/api/devices", requireUser, async (req, res) => {
    if (req.user.devices.length >= 20) fail(400, "Too many devices.");
    const device = { id: newId(), name: str(req.body?.name, 60) || "My Windows PC", tokenHash: null, createdMs: Date.now() };
    req.user.devices.push(device);
    await store.save();
    res.json({ ...meView(req.user), deviceId: device.id });
  });

  app.put("/api/devices/:id", requireUser, async (req, res) => {
    const d = byId(req.user.devices, req.params.id, "Device");
    d.name = str(req.body?.name, 60) || d.name;
    await store.save();
    res.json(meView(req.user));
  });

  app.delete("/api/devices/:id", requireUser, async (req, res) => {
    const d = byId(req.user.devices, req.params.id, "Device");
    if (deviceLockedNow(req.user, d.id, Date.now())) fail(409, "A locked block is running on this device. Remove it after it ends.");
    req.user.devices = req.user.devices.filter((x) => x !== d);
    await store.save();
    res.json(meView(req.user));
  });

  // Issues a fresh 24-hour linking code, for typing into the Windows app by hand.
  app.post("/api/devices/:id/code", requireUser, async (req, res) => {
    const d = byId(req.user.devices, req.params.id, "Device");
    d.pairing = { code: pairingCode(), expiresMs: Date.now() + 86400_000 };
    await store.save();
    res.json({ code: d.pairing.code, expiresMs: d.pairing.expiresMs, server: publicUrl(req) });
  });

  function publicUrl(req) {
    return (process.env.PUBLIC_URL || `${req.protocol}://${req.get("host")}`).replace(/\/+$/, "");
  }

  // The Windows app as a zip, with a linking code inside so it connects on first run.
  app.get("/api/devices/:id/download", requireUser, async (req, res) => {
    const d = byId(req.user.devices, req.params.id, "Device");
    d.pairing = { code: pairingCode(), expiresMs: Date.now() + 86400_000 };
    await store.save();
    res.setHeader("Content-Type", "application/zip");
    res.setHeader("Content-Disposition", 'attachment; filename="FreedomBlocker.zip"');
    res.send(Buffer.from(windowsZip({ server: publicUrl(req), code: d.pairing.code })));
  });

  // ---------------------------------------------------------------- device API (Windows app)
  app.post("/api/device/pair", rateLimit(10, 60_000), async (req, res) => {
    const code = str(req.body?.code, 20).toUpperCase().replace(/[^A-Z0-9]/g, "");
    const now = Date.now();
    let found;
    for (const user of users()) {
      const device = user.devices.find((d) => d.pairing && d.pairing.expiresMs > now && d.pairing.code.replace("-", "") === code);
      if (device) found = { user, device };
    }
    if (!code || !found) fail(404, "That code is wrong or expired. Get a new one from the web app.");
    const token = newId(32);
    const { user, device } = found;
    device.tokenHash = sha256(token);
    device.pairing = null;
    device.hostname = str(req.body?.hostname, 100) || null;
    device.os = str(req.body?.os, 100) || null;
    device.lastSeenMs = now;
    await store.save();
    res.json({ token, deviceId: device.id, name: device.name, account: user.email, pollSeconds: POLL_SECONDS });
  });

  app.post("/api/device/sync", rateLimit(60, 60_000), requireDevice, async (req, res) => {
    const { user, device } = req;
    const now = Date.now();
    device.lastSeenMs = now;
    if (req.body?.hostname) device.hostname = str(req.body.hostname, 100);
    if (req.body?.version) device.clientVersion = str(req.body.version, 40);
    if (req.body?.blockingCount != null) device.blockingCount = Math.max(0, Math.round(Number(req.body.blockingCount)) || 0);
    store.save().catch(() => {}); // last-seen is not worth failing a sync over
    res.json({
      now: toUnix(now),
      pollSeconds: POLL_SECONDS,
      device: { id: device.id, name: device.name },
      blocks: blocksFor(user, device.id, now).map((b) => ({
        id: b.id,
        name: b.name,
        startUnix: toUnix(b.startMs),
        endUnix: Math.ceil(b.endMs / 1000),
        locked: b.locked,
        sites: b.sites,
      })),
    });
  });

  app.get("/download/windows.zip", (req, res) => {
    res.setHeader("Content-Type", "application/zip");
    res.setHeader("Content-Disposition", 'attachment; filename="FreedomBlocker.zip"');
    res.send(Buffer.from(windowsZip(null)));
  });

  // ---------------------------------------------------------------- errors, static
  app.use("/api", (req, res) => res.status(404).json({ error: "Not found." }));
  app.use((err, req, res, next) => {
    if (err instanceof HttpError) return res.status(err.status).json({ error: err.message });
    if (err.type === "entity.parse.failed") return res.status(400).json({ error: "Bad JSON." });
    console.error(err);
    res.status(500).json({ error: "Something went wrong on the server." });
  });

  app.use(express.static(path.join(ROOT, "public"), { maxAge: "5m" }));
  app.get(/^\/(?!api\/).*/, (req, res) => res.sendFile(path.join(ROOT, "public", "index.html")));

  return { app, store };
}

function windowsZip(pairing) {
  const dir = path.join(ROOT, "windows");
  const files = {};
  for (const name of fs.readdirSync(dir)) files[`FreedomBlocker/${name}`] = fs.readFileSync(path.join(dir, name));
  if (pairing) files["FreedomBlocker/pairing.json"] = strToU8(JSON.stringify(pairing));
  files["FreedomBlocker/READ ME FIRST.txt"] = strToU8(
    [
      "Freedom Blocker for Windows",
      "",
      "1. Move this FreedomBlocker folder somewhere permanent, e.g. C:\\Tools\\FreedomBlocker",
      "2. Double-click \"Freedom Blocker.bat\" and say Yes to the admin prompt.",
      pairing
        ? "3. It links to your account by itself. Start sessions from the web app or from the window."
        : "3. Click \"Link to web account\" and enter the server address and code from the web app.",
      "",
    ].join("\r\n"),
  );
  return zipSync(files, { level: 6 });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { app, store } = await createApp();
  const port = Number(process.env.PORT) || 3000;
  app.listen(port, () => console.log(`Freedom Blocker ${VERSION} on http://localhost:${port} (data: ${store.backend.describe()})`));
}
