// Turns a user's sessions and recurring schedules into concrete time windows
// ("blocks") that a device should enforce.

const DAY = 24 * 60 * 60 * 1000;

const partsFmt = new Map();
function formatter(tz) {
  let f = partsFmt.get(tz);
  if (!f) {
    f = new Intl.DateTimeFormat("en-US", {
      timeZone: tz,
      hourCycle: "h23",
      year: "numeric",
      month: "numeric",
      day: "numeric",
      hour: "numeric",
      minute: "numeric",
      second: "numeric",
      weekday: "short",
    });
    partsFmt.set(tz, f);
  }
  return f;
}

const WEEKDAYS = { Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6 };

export function isValidTimeZone(tz) {
  try {
    formatter(String(tz));
    return true;
  } catch {
    return false;
  }
}

// Wall-clock parts of a UTC instant in a time zone.
export function zonedParts(utcMs, tz) {
  const p = {};
  for (const { type, value } of formatter(tz).formatToParts(new Date(utcMs))) p[type] = value;
  return {
    year: +p.year,
    month: +p.month,
    day: +p.day,
    hour: +p.hour,
    minute: +p.minute,
    second: +p.second,
    weekday: WEEKDAYS[p.weekday],
  };
}

function offsetMs(utcMs, tz) {
  const p = zonedParts(utcMs, tz);
  const asUtc = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second);
  return asUtc - Math.floor(utcMs / 1000) * 1000;
}

// UTC instant of a wall-clock time in a time zone. Times skipped by a DST jump
// resolve to just after the jump; repeated times resolve to the first one.
export function zonedToUtc(year, month, day, hour, minute, tz) {
  const guess = Date.UTC(year, month - 1, day, hour, minute);
  let t = guess - offsetMs(guess, tz);
  const t2 = guess - offsetMs(t, tz);
  if (t2 !== t) t = Math.max(t, t2); // only differs inside a DST gap
  return t;
}

export function parseHHMM(s) {
  const m = /^([01]?\d|2[0-3]):([0-5]\d)$/.exec(String(s ?? "").trim());
  return m ? { hour: +m[1], minute: +m[2] } : null;
}

// Every occurrence of a weekly schedule that overlaps [fromMs, toMs).
export function scheduleOccurrences(schedule, tz, fromMs, toMs) {
  const start = parseHHMM(schedule.start);
  const end = parseHHMM(schedule.end);
  if (!start || !end || !schedule.days?.length) return [];
  const overnight = end.hour * 60 + end.minute <= start.hour * 60 + start.minute;
  const out = [];
  // Walk local calendar days from the day before `from` to the day after `to`.
  for (let t = fromMs - DAY; t < toMs + DAY; t += DAY) {
    const d = zonedParts(t, tz);
    if (!schedule.days.includes(d.weekday)) continue;
    const s = zonedToUtc(d.year, d.month, d.day, start.hour, start.minute, tz);
    const endDate = new Date(Date.UTC(d.year, d.month - 1, d.day + (overnight ? 1 : 0)));
    const e = zonedToUtc(
      endDate.getUTCFullYear(),
      endDate.getUTCMonth() + 1,
      endDate.getUTCDate(),
      end.hour,
      end.minute,
      tz,
    );
    if (e > fromMs && s < toMs && !out.some((o) => o.startMs === s)) out.push({ startMs: s, endMs: e });
  }
  return out.sort((a, b) => a.startMs - b.startMs);
}

export function sitesForLists(user, listIds) {
  const set = new Set();
  for (const list of user.lists || []) {
    if (listIds?.includes(list.id)) for (const d of list.domains) set.add(d);
  }
  return [...set].sort();
}

function targets(item, deviceId) {
  return !item.deviceIds || item.deviceIds.length === 0 || deviceId == null || item.deviceIds.includes(deviceId);
}

// Blocks that are running now or start within `horizonMs`, for one device (or all
// devices when deviceId is null). Upcoming ones are included so a device that goes
// offline still starts its scheduled blocks on time.
export function blocksFor(user, deviceId, nowMs, horizonMs = DAY) {
  const blocks = [];
  for (const s of user.sessions || []) {
    if (s.cancelledMs || s.endMs <= nowMs || s.startMs >= nowMs + horizonMs || !targets(s, deviceId)) continue;
    blocks.push({
      id: s.id,
      kind: "session",
      name: s.name || "Session",
      startMs: s.startMs,
      endMs: s.endMs,
      locked: !!s.locked,
      sites: s.sites,
      deviceIds: s.deviceIds || null,
    });
  }
  const tz = user.timezone || "UTC";
  for (const sch of user.schedules || []) {
    if (!sch.enabled || !targets(sch, deviceId)) continue;
    const sites = sitesForLists(user, sch.listIds);
    if (!sites.length) continue;
    for (const o of scheduleOccurrences(sch, tz, nowMs, nowMs + horizonMs)) {
      blocks.push({
        id: `${sch.id}@${o.startMs}`,
        kind: "schedule",
        scheduleId: sch.id,
        name: sch.name || "Schedule",
        startMs: o.startMs,
        endMs: o.endMs,
        locked: !!sch.locked,
        sites,
        deviceIds: sch.deviceIds || null,
      });
    }
  }
  return blocks.sort((a, b) => a.startMs - b.startMs);
}

export function activeBlocks(user, deviceId, nowMs) {
  return blocksFor(user, deviceId, nowMs, 1).filter((b) => b.startMs <= nowMs && b.endMs > nowMs);
}

// A locked schedule can't be edited, disabled or deleted while it is running.
export function scheduleLockedNow(user, schedule, nowMs) {
  if (!schedule.locked || !schedule.enabled) return false;
  return scheduleOccurrences(schedule, user.timezone || "UTC", nowMs, nowMs + 1).some(
    (o) => o.startMs <= nowMs && o.endMs > nowMs,
  );
}

// A list feeding a running locked schedule can gain sites but not lose them.
export function listLockedNow(user, listId, nowMs) {
  return (user.schedules || []).some((s) => s.listIds?.includes(listId) && scheduleLockedNow(user, s, nowMs));
}

// A device can't be removed while a locked block applies to it.
export function deviceLockedNow(user, deviceId, nowMs) {
  return activeBlocks(user, deviceId, nowMs).some((b) => b.locked);
}
