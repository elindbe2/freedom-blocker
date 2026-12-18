import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { createApp } from "../server/index.js";
import { Store } from "../server/store.js";
import { normalizeDomain, parseDomains } from "../server/domains.js";

test("domain normalizing", () => {
  assert.equal(normalizeDomain("https://www.Reddit.com/r/foo?x=1"), "reddit.com");
  assert.equal(normalizeDomain("*.x.com"), "x.com");
  assert.equal(normalizeDomain("user@site.org:8080/a"), "site.org");
  assert.equal(normalizeDomain("news.ycombinator.com"), "news.ycombinator.com");
  assert.equal(normalizeDomain("not a domain"), null);
  assert.deepEqual(parseDomains("a.com, b.com\nbad!\n# comment\nA.com"), { domains: ["a.com", "b.com"], invalid: ["bad!"] });
});

async function start() {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "fb-"));
  const store = await new Store({ dataDir: dir }).init();
  const { app } = await createApp({ store });
  const server = app.listen(0);
  await new Promise((r) => server.once("listening", r));
  const base = `http://127.0.0.1:${server.address().port}`;
  let cookie = "";
  const call = async (method, url, body, headers = {}) => {
    const res = await fetch(base + url, {
      method,
      headers: { "Content-Type": "application/json", ...(cookie ? { Cookie: cookie } : {}), ...headers },
      body: body === undefined ? (method === "GET" ? undefined : "{}") : JSON.stringify(body),
    });
    const set = res.headers.get("set-cookie");
    if (set) cookie = set.split(";")[0];
    const json = res.headers.get("content-type")?.includes("json") ? await res.json() : await res.arrayBuffer();
    return { status: res.status, json };
  };
  return { base, call, store, dir, close: () => server.close(), setCookie: (c) => (cookie = c) };
}

test("full flow: sign up, lists, locked session, device link and sync", async (t) => {
  const s = await start();
  t.after(s.close);

  assert.equal((await s.call("GET", "/api/config")).json.signupOpen, true);
  const signup = await s.call("POST", "/api/signup", { email: "Me@Example.com", password: "hunter22!", timezone: "America/Chicago" });
  assert.equal(signup.status, 200);
  assert.equal(signup.json.user.email, "me@example.com");
  assert.ok(signup.json.lists.length >= 3);
  // Only the first account can sign up unless ALLOW_SIGNUP=true
  assert.equal((await s.call("GET", "/api/config")).json.signupOpen, false);

  // Cross-site and non-JSON writes are refused
  assert.equal((await s.call("POST", "/api/lists", { name: "x" }, { Origin: "https://evil.example" })).status, 403);

  const list = await s.call("POST", "/api/lists", { name: "Mine", domains: "https://www.reddit.com/r/x\nyoutube.com\nnope!" });
  assert.deepEqual(list.json.invalid, ["nope!"]);
  const mine = list.json.lists.find((l) => l.name === "Mine");
  assert.deepEqual(mine.domains, ["reddit.com", "youtube.com"]);

  // Add a device and link it with the code
  const dev = await s.call("POST", "/api/devices", { name: "Laptop" });
  const code = (await s.call("POST", `/api/devices/${dev.json.deviceId}/code`)).json.code;
  assert.match(code, /^[A-Z2-9]{4}-[A-Z2-9]{4}$/);
  const pair = await s.call("POST", "/api/device/pair", { code: code.toLowerCase(), hostname: "LAPTOP-1" });
  assert.equal(pair.status, 200);
  assert.ok(pair.json.token);
  assert.equal((await s.call("POST", "/api/device/pair", { code })).status, 404, "a code works once");

  const auth = { Authorization: `Bearer ${pair.json.token}` };
  let sync = await s.call("POST", "/api/device/sync", { blockingCount: 0, version: "2.0" }, auth);
  assert.equal(sync.status, 200);
  assert.deepEqual(sync.json.blocks, []);

  // Locked session reaches the device and can't be cancelled
  const sess = await s.call("POST", "/api/sessions", { listIds: [mine.id], sites: "extra.com", minutes: 30, locked: true });
  assert.equal(sess.status, 200);
  const block = sess.json.active[0];
  assert.deepEqual(block.sites, ["extra.com", "reddit.com", "youtube.com"]);
  sync = await s.call("POST", "/api/device/sync", {}, auth);
  assert.equal(sync.json.blocks.length, 1);
  assert.equal(sync.json.blocks[0].locked, true);
  assert.ok(sync.json.blocks[0].endUnix - sync.json.now >= 29 * 60);
  assert.equal((await s.call("POST", `/api/sessions/${block.id}/cancel`)).status, 409);
  assert.equal((await s.call("POST", `/api/sessions/${block.id}/extend`, { minutes: 15 })).status, 200);
  assert.equal((await s.call("DELETE", `/api/devices/${dev.json.deviceId}`)).status, 409, "device can't be removed during a locked block");

  // Unlocked sessions can be stopped
  const free = await s.call("POST", "/api/sessions", { sites: "free.com", minutes: 10 });
  const freeBlock = free.json.active.find((b) => b.sites.includes("free.com"));
  assert.equal((await s.call("POST", `/api/sessions/${freeBlock.id}/cancel`)).status, 200);

  // Schedules
  const sch = await s.call("POST", "/api/schedules", { name: "Work", days: [1, 2, 3, 4, 5], start: "09:00", end: "17:00", listIds: [mine.id] });
  assert.equal(sch.status, 200);
  assert.equal(sch.json.schedules.length, 1);
  assert.equal((await s.call("POST", "/api/schedules", { days: [], start: "09:00", end: "10:00", listIds: [mine.id] })).status, 400);

  // Downloads are zips with the pairing file inside
  const zip = await s.call("GET", `/api/devices/${dev.json.deviceId}/download`);
  assert.equal(zip.status, 200);
  const bytes = Buffer.from(zip.json);
  assert.equal(bytes.subarray(0, 2).toString(), "PK");
  assert.ok(bytes.includes(Buffer.from("FreedomBlocker/pairing.json")));
  assert.ok(bytes.includes(Buffer.from("FreedomBlocker/FreedomBlocker.ps1")));

  // Bad device token
  assert.equal((await s.call("POST", "/api/device/sync", {}, { Authorization: "Bearer nope" })).status, 401);

  // Data persisted to disk survives a restart
  await s.store.saving;
  const reloaded = await new Store({ dataDir: s.dir }).init();
  const u = Object.values(reloaded.users)[0];
  assert.equal(u.email, "me@example.com");
  assert.equal(u.devices[0].hostname, "LAPTOP-1");

  // Logging out, wrong password
  await s.call("POST", "/api/logout");
  s.setCookie("");
  assert.equal((await s.call("GET", "/api/me")).status, 401);
  assert.equal((await s.call("POST", "/api/login", { email: "me@example.com", password: "wrong" })).status, 401);
  assert.equal((await s.call("POST", "/api/login", { email: "me@example.com", password: "hunter22!" })).status, 200);
});
