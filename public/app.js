// Freedom Blocker dashboard: plain JS, no build step.
const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
const app = $("#app");
const nav = $("#nav");
const dialog = $("#dialog");

let data = null; // last /api/me response
let tab = location.hash.slice(1) || "now";
let clockSkew = 0; // server time - browser time
let editing = null; // { kind: "list" | "schedule", id | "new" }

const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const DURATIONS = [
  [25, "25 min"],
  [60, "1 hour"],
  [120, "2 hours"],
  [240, "4 hours"],
  [480, "8 hours"],
  [1440, "1 day"],
];
let chosenMinutes = 60;

// ------------------------------------------------------------------ utils
const esc = (s) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
const now = () => Date.now() + clockSkew;

function fmtLeft(ms) {
  if (ms < 0) ms = 0;
  const s = Math.floor(ms / 1000);
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (d) return `${d}d ${h}h ${String(m).padStart(2, "0")}m`;
  return `${h}:${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}`;
}
function fmtTime(ms) {
  const d = new Date(ms);
  const sameDay = new Date(now()).toDateString() === d.toDateString();
  return sameDay
    ? d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })
    : d.toLocaleString([], { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
}
function fmtAgo(ms) {
  const s = Math.round((now() - ms) / 1000);
  if (s < 90) return "just now";
  if (s < 3600) return `${Math.round(s / 60)} min ago`;
  if (s < 86400) return `${Math.round(s / 3600)} h ago`;
  return `${Math.round(s / 86400)} days ago`;
}
function fmtMinutes(min) {
  if (min % 1440 === 0) return `${min / 1440} day${min === 1440 ? "" : "s"}`;
  if (min >= 60) return `${Math.floor(min / 60)} h${min % 60 ? ` ${min % 60} min` : ""}`;
  return `${min} min`;
}
function daysLabel(days) {
  const k = days.join(",");
  if (k === "1,2,3,4,5") return "Weekdays";
  if (k === "0,6") return "Weekends";
  if (days.length === 7) return "Every day";
  return days.map((d) => DAYS[d]).join(", ");
}
function toast(msg, isError = false) {
  const t = $("#toast");
  t.textContent = msg;
  t.className = `toast${isError ? " error" : ""}`;
  t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => (t.hidden = true), isError ? 6000 : 3000);
}

async function api(method, url, body) {
  const res = await fetch(url, {
    method,
    headers: body !== undefined || method !== "GET" ? { "Content-Type": "application/json" } : {},
    body: body !== undefined ? JSON.stringify(body) : method !== "GET" ? "{}" : undefined,
    credentials: "same-origin",
  });
  let json = {};
  try {
    json = await res.json();
  } catch {}
  if (res.status === 401 && url !== "/api/login") {
    data = null;
    renderAuth();
    throw new Error(json.error || "Please log in.");
  }
  if (!res.ok) throw new Error(json.error || `Request failed (${res.status})`);
  return json;
}

// Run an API call that returns the full state, then re-render.
async function act(method, url, body, okMsg) {
  try {
    const r = await api(method, url, body);
    if (r.now) setData(r);
    if (okMsg) toast(okMsg);
    if (r.invalid?.length) toast(`Skipped (not domains): ${r.invalid.join(", ")}`, true);
    return r;
  } catch (e) {
    toast(e.message, true);
    return null;
  }
}

function setData(r) {
  data = r;
  clockSkew = r.now - Date.now();
  render();
}

// ------------------------------------------------------------------ auth
async function renderAuth(mode) {
  nav.hidden = true;
  let cfg = { signupOpen: false };
  try {
    cfg = await api("GET", "/api/config");
  } catch {}
  mode ??= cfg.signupOpen ? "signup" : "login";
  const isSignup = mode === "signup";
  app.innerHTML = `
    <div class="auth card">
      <h1>${isSignup ? "Create your account" : "Log in"}</h1>
      <p class="muted tagline">Block distracting sites on all your devices, for as long as you choose.</p>
      <form id="authForm" class="stack">
        <label class="field"><span>Email</span><input type="email" name="email" autocomplete="email" required></label>
        <label class="field"><span>Password</span><input type="password" name="password" minlength="${isSignup ? 8 : 1}"
          autocomplete="${isSignup ? "new-password" : "current-password"}" required></label>
        <button class="btn primary big" type="submit">${isSignup ? "Create account" : "Log in"}</button>
      </form>
      ${
        cfg.signupOpen
          ? `<p class="small center muted">${isSignup ? "Have an account?" : "New here?"}
             <a href="#" id="swap">${isSignup ? "Log in" : "Create an account"}</a></p>`
          : ""
      }
    </div>`;
  $("#swap")?.addEventListener("click", (e) => {
    e.preventDefault();
    renderAuth(isSignup ? "login" : "signup");
  });
  $("#authForm").addEventListener("submit", async (e) => {
    e.preventDefault();
    const f = new FormData(e.target);
    try {
      const r = await api("POST", isSignup ? "/api/signup" : "/api/login", {
        email: f.get("email"),
        password: f.get("password"),
        timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      });
      setData(r);
    } catch (err) {
      toast(err.message, true);
    }
  });
}

// ------------------------------------------------------------------ main render
function render() {
  if (!data) return renderAuth();
  nav.hidden = false;
  for (const b of $$("button", nav)) b.classList.toggle("active", b.dataset.tab === tab);
  const views = { now: viewNow, lists: viewLists, schedules: viewSchedules, devices: viewDevices, settings: viewSettings };
  // Keep what's typed in the start form across re-renders.
  const keep = captureForm();
  app.innerHTML = (views[tab] || viewNow)();
  restoreForm(keep);
  bind();
  tick();
}

function captureForm() {
  const f = $("#startForm");
  if (!f) return null;
  return {
    lists: $$("input[name=list]:checked", f).map((i) => i.value),
    sites: $("[name=sites]", f)?.value,
    devices: $$("input[name=device]:checked", f).map((i) => i.value),
    locked: $("[name=locked]", f)?.checked,
  };
}
function restoreForm(k) {
  const f = $("#startForm");
  if (!k || !f) return;
  for (const i of $$("input[name=list]", f)) i.checked = k.lists.includes(i.value);
  for (const i of $$("input[name=device]", f)) i.checked = k.devices.includes(i.value);
  if (k.sites != null) $("[name=sites]", f).value = k.sites;
  $("[name=locked]", f).checked = !!k.locked;
}

function deviceNames(ids) {
  if (!ids?.length) return "All devices";
  return ids.map((id) => data.devices.find((d) => d.id === id)?.name || "Removed device").join(", ");
}

function blockCard(b) {
  const isSession = b.kind === "session";
  return `
    <div class="card blocking">
      <div class="row between">
        <div class="grow">
          <h3>${esc(b.name)} ${b.locked ? '<span class="badge lock">Locked</span>' : ""}
            ${isSession ? "" : '<span class="badge">Schedule</span>'}</h3>
          <div class="small muted">${b.sites.length} sites · ${esc(deviceNames(b.deviceIds))} · until ${fmtTime(b.endMs)}</div>
        </div>
        <div class="countdown" data-until="${b.endMs}">${fmtLeft(b.endMs - now())}</div>
      </div>
      <p class="sites">${esc(b.sites.slice(0, 30).join(", "))}${b.sites.length > 30 ? `, +${b.sites.length - 30} more` : ""}</p>
      ${
        isSession
          ? `<div class="row">
              <button class="btn small" data-extend="${b.id}" data-min="15">+15 min</button>
              <button class="btn small" data-extend="${b.id}" data-min="60">+1 hour</button>
              ${b.locked ? "" : `<button class="btn small danger" data-cancel="${b.id}">Stop now</button>`}
            </div>`
          : ""
      }
    </div>`;
}

function viewNow() {
  const active = data.active;
  const linked = data.devices.filter((d) => d.linked);
  const upcoming = data.upcoming.slice(0, 8);
  return `
    ${
      linked.length === 0
        ? `<div class="card warn">
            <h3>Link a computer first</h3>
            <p class="small muted">The web app sets the rules; the Freedom Blocker app on your computer does the blocking,
            in every browser. It takes about a minute.</p>
            <button class="btn primary" data-goto="devices">Set up a Windows PC</button>
          </div>`
        : ""
    }
    ${active.length ? `<h2>Blocking now</h2>${active.map(blockCard).join("")}` : ""}

    <div class="card">
      <h2>${active.length ? "Start another session" : "Start a session"}</h2>
      <form id="startForm" class="stack">
        <div>
          <div class="small muted" style="margin-bottom:6px">Block lists</div>
          <div class="chips">
            ${data.lists
              .map(
                (l, i) => `<label class="chip"><input type="checkbox" name="list" value="${l.id}" ${i === 0 ? "checked" : ""}>
                  ${esc(l.name)} <span class="count">${l.domains.length}</span></label>`,
              )
              .join("")}
          </div>
        </div>
        <label class="field"><span>Extra sites for this session (optional)</span>
          <input type="text" name="sites" placeholder="example.com, another.com"></label>
        <div>
          <div class="small muted" style="margin-bottom:6px">How long</div>
          <div class="chips" id="durations">
            ${DURATIONS.map(
              ([m, label]) => `<label class="chip"><input type="radio" name="dur" value="${m}" ${m === chosenMinutes ? "checked" : ""}>${label}</label>`,
            ).join("")}
            <label class="chip"><input type="radio" name="dur" value="custom" ${
              DURATIONS.some(([m]) => m === chosenMinutes) ? "" : "checked"
            }>Custom</label>
          </div>
          <div class="row" id="customDur" style="margin-top:10px" ${DURATIONS.some(([m]) => m === chosenMinutes) ? "hidden" : ""}>
            <input type="number" name="h" min="0" max="720" value="${Math.floor(chosenMinutes / 60)}"> hours
            <input type="number" name="m" min="0" max="59" value="${chosenMinutes % 60}"> minutes
          </div>
        </div>
        ${
          data.devices.length > 1
            ? `<div>
                <div class="small muted" style="margin-bottom:6px">Devices (none picked = all)</div>
                <div class="chips">${data.devices
                  .map((d) => `<label class="chip"><input type="checkbox" name="device" value="${d.id}">${esc(d.name)}</label>`)
                  .join("")}</div>
              </div>`
            : ""
        }
        <label class="row small"><input type="checkbox" name="locked">
          <span><b>Locked</b>: can't be stopped early, only extended.</span></label>
        <button class="btn primary big" type="submit">Start blocking</button>
      </form>
    </div>

    ${
      upcoming.length
        ? `<div class="card"><h2>Coming up</h2>
            ${upcoming
              .map(
                (b) => `<div class="list-item row between">
                  <div><b>${esc(b.name)}</b> ${b.locked ? '<span class="badge lock">Locked</span>' : ""}
                    <div class="small muted">${b.sites.length} sites · ${esc(deviceNames(b.deviceIds))}</div></div>
                  <div class="small">${fmtTime(b.startMs)} – ${fmtTime(b.endMs)}</div>
                </div>`,
              )
              .join("")}
          </div>`
        : ""
    }`;
}

function viewLists() {
  const list = (l) => {
    if (editing?.kind === "list" && editing.id === l.id) return listForm(l);
    return `<div class="list-item">
      <div class="row between">
        <div class="grow"><h3>${esc(l.name)} ${l.locked ? '<span class="badge lock">In a locked schedule</span>' : ""}</h3>
          <div class="sites">${l.domains.length ? esc(l.domains.join(", ")) : "<i>Empty</i>"}</div></div>
        <button class="btn small" data-edit-list="${l.id}">Edit</button>
      </div></div>`;
  };
  return `
    <div class="row between" style="margin-bottom:12px">
      <h1>Block lists</h1>
      <button class="btn primary" data-edit-list="new">New list</button>
    </div>
    <p class="muted small">Lists are reused by sessions and schedules. Each site also blocks its www., m. and
      other common versions, plus sister sites for the big ones (x.com and twitter.com, youtube.com and youtu.be…).</p>
    ${editing?.kind === "list" && editing.id === "new" ? `<div class="card">${listForm(null)}</div>` : ""}
    <div class="card">${data.lists.length ? data.lists.map(list).join("") : '<p class="muted">No lists yet.</p>'}</div>`;
}

function listForm(l) {
  return `<form id="listForm" class="stack list-item" data-id="${l?.id || "new"}">
    <label class="field"><span>Name</span><input type="text" name="name" value="${esc(l?.name || "")}" placeholder="e.g. Social media" required></label>
    <label class="field"><span>Sites, one per line</span><textarea name="domains" rows="8" placeholder="reddit.com&#10;youtube.com">${esc(
      (l?.domains || []).join("\n"),
    )}</textarea></label>
    ${l?.locked ? '<p class="small muted">A locked schedule is running with this list: you can add sites but not remove them.</p>' : ""}
    <div class="row">
      <button class="btn primary" type="submit">Save</button>
      <button class="btn" type="button" data-cancel-edit>Cancel</button>
      ${l ? `<button class="btn danger" type="button" data-delete-list="${l.id}" style="margin-left:auto">Delete</button>` : ""}
    </div>
  </form>`;
}

function viewSchedules() {
  const sch = (s) => {
    if (editing?.kind === "schedule" && editing.id === s.id) return scheduleForm(s);
    const lists = s.listIds.map((id) => data.lists.find((l) => l.id === id)?.name).filter(Boolean);
    return `<div class="list-item">
      <div class="row between">
        <div class="grow">
          <h3>${esc(s.name)}
            ${s.enabled ? "" : '<span class="badge off">Off</span>'}
            ${s.locked ? '<span class="badge lock">Locked</span>' : ""}
            ${s.lockedNow ? '<span class="badge lock">Running</span>' : ""}</h3>
          <div class="small muted">${daysLabel(s.days)} · ${esc(s.start)}–${esc(s.end)} · ${esc(lists.join(", ") || "No lists")}
            · ${esc(deviceNames(s.deviceIds))}</div>
        </div>
        <button class="btn small" data-edit-schedule="${s.id}" ${s.lockedNow ? "disabled title='Locked while running'" : ""}>Edit</button>
      </div></div>`;
  };
  return `
    <div class="row between" style="margin-bottom:12px">
      <h1>Schedules</h1>
      <button class="btn primary" data-edit-schedule="new">New schedule</button>
    </div>
    <p class="muted small">Recurring blocks, e.g. weekdays 9:00–12:00. Times are in ${esc(data.user.timezone)}
      (change in Settings). An end time earlier than the start runs overnight.</p>
    ${editing?.kind === "schedule" && editing.id === "new" ? `<div class="card">${scheduleForm(null)}</div>` : ""}
    <div class="card">${data.schedules.length ? data.schedules.map(sch).join("") : '<p class="muted">No schedules yet.</p>'}</div>`;
}

function scheduleForm(s) {
  const days = s?.days || [1, 2, 3, 4, 5];
  return `<form id="scheduleForm" class="stack list-item" data-id="${s?.id || "new"}">
    <label class="field"><span>Name</span><input type="text" name="name" value="${esc(s?.name || "Focus time")}" required></label>
    <div><div class="small muted" style="margin-bottom:6px">Days</div>
      <div class="chips">${DAYS.map(
        (d, i) => `<label class="chip"><input type="checkbox" name="day" value="${i}" ${days.includes(i) ? "checked" : ""}>${d}</label>`,
      ).join("")}</div></div>
    <div class="row">
      <label class="field"><span>From</span><input type="time" name="start" value="${esc(s?.start || "09:00")}" required></label>
      <label class="field"><span>To</span><input type="time" name="end" value="${esc(s?.end || "12:00")}" required></label>
    </div>
    <div><div class="small muted" style="margin-bottom:6px">Lists</div>
      <div class="chips">${data.lists
        .map(
          (l, i) =>
            `<label class="chip"><input type="checkbox" name="list" value="${l.id}" ${
              s ? (s.listIds.includes(l.id) ? "checked" : "") : i === 0 ? "checked" : ""
            }>${esc(l.name)}</label>`,
        )
        .join("")}</div></div>
    ${
      data.devices.length > 1
        ? `<div><div class="small muted" style="margin-bottom:6px">Devices (none picked = all)</div>
            <div class="chips">${data.devices
              .map(
                (d) =>
                  `<label class="chip"><input type="checkbox" name="device" value="${d.id}" ${
                    s?.deviceIds?.includes(d.id) ? "checked" : ""
                  }>${esc(d.name)}</label>`,
              )
              .join("")}</div></div>`
        : ""
    }
    <label class="row small"><input type="checkbox" name="locked" ${s?.locked ? "checked" : ""}>
      <span><b>Locked</b>: while it's running it can't be edited, turned off or deleted.</span></label>
    <label class="row small"><input type="checkbox" name="enabled" ${s?.enabled === false ? "" : "checked"}> <span>On</span></label>
    <div class="row">
      <button class="btn primary" type="submit">Save</button>
      <button class="btn" type="button" data-cancel-edit>Cancel</button>
      ${s ? `<button class="btn danger" type="button" data-delete-schedule="${s.id}" style="margin-left:auto">Delete</button>` : ""}
    </div>
  </form>`;
}

function viewDevices() {
  const dev = (d) => {
    const status = !d.linked
      ? '<span class="badge off">Not linked yet</span>'
      : d.online
        ? '<span class="badge ok">Online</span>'
        : `<span class="badge off">Last seen ${d.lastSeenMs ? fmtAgo(d.lastSeenMs) : "never"}</span>`;
    return `<div class="list-item">
      <div class="row between">
        <div class="grow">
          <h3>${esc(d.name)} ${status} ${d.locked ? '<span class="badge lock">Locked block running</span>' : ""}</h3>
          <div class="small muted">${
            d.linked
              ? `${esc(d.hostname || "")}${d.clientVersion ? ` · app ${esc(d.clientVersion)}` : ""}${
                  d.blockingCount ? ` · blocking ${d.blockingCount} hostnames` : d.online ? " · not blocking" : ""
                }`
              : "Download the app on that computer to link it."
          }</div>
        </div>
      </div>
      <div class="row" style="margin-top:8px">
        <a class="btn small" href="/api/devices/${d.id}/download">${d.linked ? "Download again" : "Download app"}</a>
        <button class="btn small" data-code="${d.id}">Linking code</button>
        <button class="btn small" data-rename="${d.id}">Rename</button>
        <button class="btn small danger" data-remove-device="${d.id}" ${d.locked ? "disabled" : ""}>Remove</button>
      </div></div>`;
  };
  return `
    <div class="row between" style="margin-bottom:12px">
      <h1>Devices</h1>
      <button class="btn primary" data-add-device>Add Windows PC</button>
    </div>
    <p class="muted small">The Freedom Blocker app blocks sites in every browser and app on the computer, through the
      Windows hosts file. It checks in every ${data.pollSeconds} seconds and keeps blocking from memory if it's offline.</p>
    <div class="card">${data.devices.length ? data.devices.map(dev).join("") : '<p class="muted">No devices yet.</p>'}</div>`;
}

function viewSettings() {
  let zones = [];
  try {
    zones = Intl.supportedValuesOf("timeZone");
  } catch {}
  if (!zones.includes(data.user.timezone)) zones.unshift(data.user.timezone);
  return `
    <h1>Settings</h1>
    <p class="muted">${esc(data.user.email)}</p>
    <div class="card stack">
      <h2>Time zone</h2>
      <p class="small muted">Used for schedules.</p>
      <select id="tz">${zones.map((z) => `<option ${z === data.user.timezone ? "selected" : ""}>${esc(z)}</option>`).join("")}</select>
    </div>
    <form class="card stack" id="pwForm">
      <h2>Change password</h2>
      <label class="field"><span>Current password</span><input type="password" name="current" autocomplete="current-password" required></label>
      <label class="field"><span>New password</span><input type="password" name="next" minlength="8" autocomplete="new-password" required></label>
      <button class="btn" type="submit">Change password</button>
    </form>
    <div class="card"><button class="btn danger" id="logout">Log out</button></div>
    <p class="small muted center">Version ${esc(data.version)}</p>`;
}

// ------------------------------------------------------------------ events
function bind() {
  const start = $("#startForm");
  if (start) {
    start.addEventListener("change", (e) => {
      if (e.target.name === "dur") {
        $("#customDur").hidden = e.target.value !== "custom";
        if (e.target.value !== "custom") chosenMinutes = +e.target.value;
      }
    });
    start.addEventListener("submit", async (e) => {
      e.preventDefault();
      const f = e.target;
      const dur = $("input[name=dur]:checked", f).value;
      const minutes = dur === "custom" ? (+f.h.value || 0) * 60 + (+f.m.value || 0) : +dur;
      if (minutes < 1) return toast("Pick a length of at least 1 minute.", true);
      if (dur === "custom") chosenMinutes = minutes;
      const locked = f.locked.checked;
      if (locked && !confirm(`Lock this session for ${fmtMinutes(minutes)}? You won't be able to stop it early.`)) return;
      const r = await act("POST", "/api/sessions", {
        listIds: $$("input[name=list]:checked", f).map((i) => i.value),
        sites: f.sites.value,
        deviceIds: $$("input[name=device]:checked", f).map((i) => i.value),
        minutes,
        locked,
      }, `Blocking for ${fmtMinutes(minutes)}. Devices pick it up within a minute.`);
      if (r) {
        // The form was re-rendered with the old values kept; clear the one-off ones.
        const nf = $("#startForm");
        if (nf) {
          nf.sites.value = "";
          nf.locked.checked = false;
        }
      }
    });
  }

  for (const b of $$("[data-goto]")) b.addEventListener("click", () => go(b.dataset.goto));
  for (const b of $$("[data-extend]"))
    b.addEventListener("click", () =>
      act("POST", `/api/sessions/${b.dataset.extend}/extend`, { minutes: +b.dataset.min }, `Extended by ${fmtMinutes(+b.dataset.min)}.`),
    );
  for (const b of $$("[data-cancel]"))
    b.addEventListener("click", () => {
      if (confirm("Stop this session now?")) act("POST", `/api/sessions/${b.dataset.cancel}/cancel`, {}, "Session stopped.");
    });

  // Lists
  for (const b of $$("[data-edit-list]"))
    b.addEventListener("click", () => {
      editing = { kind: "list", id: b.dataset.editList };
      render();
      $("#listForm [name=name]")?.focus();
    });
  for (const b of $$("[data-cancel-edit]"))
    b.addEventListener("click", () => {
      editing = null;
      render();
    });
  $("#listForm")?.addEventListener("submit", async (e) => {
    e.preventDefault();
    const f = e.target;
    const id = f.dataset.id;
    const body = { name: f.name.value, domains: f.domains.value };
    const r = await act(id === "new" ? "POST" : "PUT", id === "new" ? "/api/lists" : `/api/lists/${id}`, body, "List saved.");
    if (r) {
      editing = null;
      render();
    }
  });
  for (const b of $$("[data-delete-list]"))
    b.addEventListener("click", async () => {
      if (!confirm("Delete this list?")) return;
      if (await act("DELETE", `/api/lists/${b.dataset.deleteList}`, undefined, "List deleted.")) {
        editing = null;
        render();
      }
    });

  // Schedules
  for (const b of $$("[data-edit-schedule]"))
    b.addEventListener("click", () => {
      editing = { kind: "schedule", id: b.dataset.editSchedule };
      render();
    });
  $("#scheduleForm")?.addEventListener("submit", async (e) => {
    e.preventDefault();
    const f = e.target;
    const id = f.dataset.id;
    const body = {
      name: f.name.value,
      days: $$("input[name=day]:checked", f).map((i) => +i.value),
      start: f.start.value,
      end: f.end.value,
      listIds: $$("input[name=list]:checked", f).map((i) => i.value),
      deviceIds: $$("input[name=device]:checked", f).map((i) => i.value),
      locked: f.locked.checked,
      enabled: f.enabled.checked,
    };
    const r = await act(id === "new" ? "POST" : "PUT", id === "new" ? "/api/schedules" : `/api/schedules/${id}`, body, "Schedule saved.");
    if (r) {
      editing = null;
      render();
    }
  });
  for (const b of $$("[data-delete-schedule]"))
    b.addEventListener("click", async () => {
      if (!confirm("Delete this schedule?")) return;
      if (await act("DELETE", `/api/schedules/${b.dataset.deleteSchedule}`, undefined, "Schedule deleted.")) {
        editing = null;
        render();
      }
    });

  // Devices
  $("[data-add-device]")?.addEventListener("click", addDevice);
  for (const b of $$("[data-code]")) b.addEventListener("click", () => showCode(b.dataset.code));
  for (const b of $$("[data-rename]"))
    b.addEventListener("click", () => {
      const d = data.devices.find((x) => x.id === b.dataset.rename);
      const name = prompt("Device name", d?.name);
      if (name) act("PUT", `/api/devices/${d.id}`, { name }, "Renamed.");
    });
  for (const b of $$("[data-remove-device]"))
    b.addEventListener("click", () => {
      if (confirm("Remove this device? It stops getting new blocks (whatever it's blocking now runs out on its own)."))
        act("DELETE", `/api/devices/${b.dataset.removeDevice}`, undefined, "Device removed.");
    });

  // Settings
  $("#tz")?.addEventListener("change", (e) => act("PATCH", "/api/me", { timezone: e.target.value }, "Time zone saved."));
  $("#pwForm")?.addEventListener("submit", async (e) => {
    e.preventDefault();
    try {
      await api("POST", "/api/me/password", { current: e.target.current.value, next: e.target.next.value });
      e.target.reset();
      toast("Password changed.");
    } catch (err) {
      toast(err.message, true);
    }
  });
  $("#logout")?.addEventListener("click", async () => {
    await api("POST", "/api/logout").catch(() => {});
    data = null;
    renderAuth("login");
  });
}

async function addDevice() {
  const name = prompt("Name this computer", "My laptop");
  if (!name) return;
  const r = await act("POST", "/api/devices", { name });
  if (!r) return;
  dialog.innerHTML = `
    <h2>Set up ${esc(name)}</h2>
    <ol class="steps">
      <li>On that computer, <a class="btn small primary" href="/api/devices/${r.deviceId}/download">download the app</a></li>
      <li>Unzip it and move the <b>FreedomBlocker</b> folder somewhere permanent, like <code>C:\\Tools</code>.</li>
      <li>Double-click <b>Freedom Blocker.bat</b> and say Yes to the admin prompt.</li>
    </ol>
    <p class="small muted">It links itself to your account using a code inside the download (good for 24 hours).
      It shows as Online here once it's connected.</p>
    <div class="row"><button class="btn" data-close>Done</button></div>`;
  dialog.showModal();
  $("[data-close]", dialog).addEventListener("click", () => dialog.close());
}

async function showCode(id) {
  try {
    const r = await api("POST", `/api/devices/${id}/code`);
    dialog.innerHTML = `
      <h2>Linking code</h2>
      <p class="small muted">In the Freedom Blocker window click <b>Link to web account</b> and enter:</p>
      <p>Server: <b>${esc(r.server)}</b></p>
      <p>Code: <code class="code">${esc(r.code)}</code></p>
      <p class="small muted">Works once, for 24 hours. Linking again replaces the old link for this device.</p>
      <div class="row"><button class="btn" data-close>Done</button></div>`;
    dialog.showModal();
    $("[data-close]", dialog).addEventListener("click", () => dialog.close());
  } catch (e) {
    toast(e.message, true);
  }
}

function go(t) {
  tab = t;
  editing = null;
  history.replaceState(null, "", `#${t}`);
  render();
  scrollTo(0, 0);
}
nav.addEventListener("click", (e) => {
  const b = e.target.closest("button[data-tab]");
  if (b) go(b.dataset.tab);
});

// ------------------------------------------------------------------ clock & refresh
function tick() {
  let ended = false;
  for (const el of $$("[data-until]")) {
    const left = +el.dataset.until - now();
    el.textContent = fmtLeft(left);
    if (left <= 0) ended = true;
  }
  if (ended && !tick.refreshing) {
    tick.refreshing = true;
    refresh().finally(() => (tick.refreshing = false));
  }
}
setInterval(tick, 1000);

async function refresh() {
  try {
    const r = await api("GET", "/api/me");
    // Don't wipe a form someone is typing in.
    if (editing || document.activeElement?.matches("input[type=text], textarea, input[type=number]")) {
      data = r;
      clockSkew = r.now - Date.now();
    } else setData(r);
  } catch {}
}
setInterval(() => {
  if (data && document.visibilityState === "visible") refresh();
}, 30_000);

// ------------------------------------------------------------------ start
(async () => {
  try {
    setData(await api("GET", "/api/me"));
  } catch (e) {
    // A 401 already showed the login form; anything else means the server is unreachable.
    if (!data && !/log in/i.test(e.message)) app.innerHTML = `<p class="center muted">Can't reach the server: ${esc(e.message)}</p>`;
  }
})();
