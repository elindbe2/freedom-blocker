import test from "node:test";
import assert from "node:assert/strict";
import { zonedToUtc, scheduleOccurrences, blocksFor, scheduleLockedNow, listLockedNow } from "../server/schedule.js";

const iso = (ms) => new Date(ms).toISOString();
const NY = "America/New_York";

test("wall clock to UTC, including DST edges", () => {
  assert.equal(iso(zonedToUtc(2026, 12, 18, 9, 0, NY)), "2026-12-18T14:00:00.000Z");
  assert.equal(iso(zonedToUtc(2026, 7, 1, 9, 0, NY)), "2026-07-01T13:00:00.000Z");
  // 2:30 doesn't exist on spring-forward day: resolves to 3:30 EDT
  assert.equal(iso(zonedToUtc(2026, 3, 8, 2, 30, NY)), "2026-03-08T07:30:00.000Z");
  // 1:30 happens twice on fall-back day: the first (EDT) one
  assert.equal(iso(zonedToUtc(2026, 11, 1, 1, 30, NY)), "2026-11-01T05:30:00.000Z");
  assert.equal(iso(zonedToUtc(2026, 1, 1, 0, 0, "Asia/Tokyo")), "2025-12-31T15:00:00.000Z");
});

test("weekday schedule occurrences", () => {
  const fri10am = Date.UTC(2026, 11, 18, 15, 0); // Friday 10:00 in New York
  const occ = scheduleOccurrences({ days: [1, 2, 3, 4, 5], start: "09:00", end: "12:00" }, NY, fri10am, fri10am + 3 * 86400_000);
  assert.deepEqual(
    occ.map((o) => [iso(o.startMs), iso(o.endMs)]),
    [
      ["2026-12-18T14:00:00.000Z", "2026-12-18T17:00:00.000Z"],
      ["2026-12-21T14:00:00.000Z", "2026-12-21T17:00:00.000Z"],
    ],
  );
});

test("overnight schedule runs into the next day", () => {
  const fri10am = Date.UTC(2026, 11, 18, 15, 0);
  const occ = scheduleOccurrences({ days: [5], start: "22:00", end: "06:00" }, NY, fri10am, fri10am + 86400_000);
  assert.deepEqual(occ.map((o) => [iso(o.startMs), iso(o.endMs)]), [["2026-12-19T03:00:00.000Z", "2026-12-19T11:00:00.000Z"]]);
});

test("blocks for a device combine sessions and schedules, and respect device targets", () => {
  const now = Date.UTC(2026, 11, 18, 15, 0);
  const user = {
    timezone: NY,
    lists: [{ id: "L1", name: "Social", domains: ["x.com", "reddit.com"] }],
    sessions: [
      { id: "s1", sites: ["youtube.com"], startMs: now - 60_000, endMs: now + 3600_000, locked: true, deviceIds: null },
      { id: "s2", sites: ["a.com"], startMs: now - 60_000, endMs: now + 3600_000, deviceIds: ["other"] },
      { id: "s3", sites: ["b.com"], startMs: now - 7200_000, endMs: now - 3600_000 },
      { id: "s4", sites: ["c.com"], startMs: now - 60_000, endMs: now + 3600_000, cancelledMs: now },
    ],
    schedules: [
      { id: "sch", name: "Mornings", days: [1, 2, 3, 4, 5], start: "09:00", end: "12:00", listIds: ["L1"], locked: true, enabled: true },
    ],
  };
  const blocks = blocksFor(user, "dev1", now);
  assert.deepEqual(blocks.map((b) => b.id).sort(), ["s1", `sch@${Date.UTC(2026, 11, 18, 14, 0)}`].sort());
  const sched = blocks.find((b) => b.kind === "schedule");
  assert.deepEqual(sched.sites, ["reddit.com", "x.com"]);
  assert.equal(scheduleLockedNow(user, user.schedules[0], now), true);
  assert.equal(listLockedNow(user, "L1", now), true);
  assert.equal(listLockedNow(user, "L1", now + 3 * 3600_000), false);
});
