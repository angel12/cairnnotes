"use strict";
const $ = (selector) => document.querySelector(selector);
const root = $("#root"),
  modal = $("dialog"),
  notice = $("#notice");
const esc = (s) =>
  String(s ?? "").replace(
    /[&<>"']/g,
    (c) =>
      ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[
        c
      ],
  );
const paths = {
  Monitoring: "M3 3v18h18M7 15l4-6 4 3 6-8",
  Overview: "M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  Shares: "M2 7V5a1 1 0 0 1 1-1h6l3 3h9v13H2zM2 10h19",
  Users:
    "M15 21v-2a5 5 0 0 0-5-5H7a5 5 0 0 0-5 5v2M12 7a4 4 0 1 1-8 0 4 4 0 1 1 8 0M16 4q6 3 0 7M18 15q4 1 4 6",
  Backups: "M4 9a9 9 0 1 1 0 6M4 4v5h5M12 7v6l3 2",
  Retention: "M4 5h16M6 5v15h12V5M9 5V2h6v3M10 10v6M14 10v6",
  Storage:
    "M3 6a9 3 0 1 0 18 0 9 3 0 1 0-18 0v12a9 3 0 1 0 18 0V6M3 12a9 3 0 1 0 18 0",
  Refresh:
    "M4 9a8 8 0 0 1 15-1l2 2m0-6v6h-6M20 15a8 8 0 0 1-15 1l-2-2m0 6v-6h6",
  Exit: "M10 4H4v16h6M9 12h12m-5-5 5 5-5 5",
  Add: "M12 4v16M4 12h16",
  Close: "M6 6l12 12M6 18 18 6",
  Live: "M2 12h5l3-8 4 16 3-8h5",
  "Sign-ins": "M7 2h10v20H7zM11 18h2",
};
const icon = (k) =>
  `<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" stroke-linecap="round"><path d="${paths[k]}"/></svg>`;
const brand = $("#brand").innerHTML;
let data,
  page = "Overview",
  selected,
  owner,
  report,
  plan,
  policyRevision = 0,
  busy = false,
  timer;
let invite = location.hash.startsWith("#invite=") ? location.hash.slice(8) : "";
if (location.hash) history.replaceState(null, "", location.pathname);
function notify(message, error = false) {
  clearTimeout(timer);
  notice.hidden = false;
  notice.className = error ? "error" : "";
  notice.textContent = message;
  timer = setTimeout(() => (notice.hidden = true), 5500);
}
async function request(url, body, headers, method = body ? "POST" : "GET") {
  const r = await fetch(url, {
    method,
    cache: "no-store",
    redirect: "error",
    headers: { "Content-Type": "application/json", ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (!r.ok) {
    if (
      r.status === 401 &&
      (data?.me || body?.action === "state") &&
      url === "api"
    ) {
      modal.close();
      reset();
      login(false);
    }
    throw Error(
      {
        400: "Check the fields and try again.",
        401: "Sign in again with a valid email and password.",
        403: "Access denied. Check your credentials and permissions.",
        409: "This change conflicts with existing data. Refresh and check your changes.",
        412: "Membership changed. Refresh before trying again.",
        429: "Too many attempts. Wait up to 15 minutes and try again.",
        503: "Server is busy. Try again shortly.",
      }[r.status] ||
        "Operation failed. Check the server logs and file permissions.",
    );
  }
  return r.status === 204 ? null : r.json();
}
const api = (action, args = {}) =>
  request("api", { ...args, action }, { "X-Cairn-Console": "1" });
function reset() {
  recoveryBrowser = null;
  data = owner = report = plan = selected = null;
  page = "Overview";
  modal.replaceChildren();
}
const date = (t) =>
  t
    ? new Date(t * 1000).toLocaleString(undefined, {
        month: "short",
        day: "numeric",
        year: "numeric",
        hour: "numeric",
        minute: "2-digit",
      })
    : "—";
function size(n) {
  const k = Math.min(4, Math.floor(Math.log2(Math.max(n, 1)) / 10));
  return (
    (n / 1024 ** k).toLocaleString(undefined, { maximumFractionDigits: 1 }) +
    " " +
    ["B", "KiB", "MiB", "GiB", "TiB"][k]
  );
}
const sub = (s) => `<small>${esc(s)}</small>`;
const badge = (s, cls = "") => `<span class="badge ${cls}">${esc(s)}</span>`;
const btn = (action, label, cls = "", id = "", symbol = "") =>
  `<button type="button" class="${cls}" data-action="${action}" data-id="${esc(id)}">${symbol ? icon(symbol) : ""}${esc(label)}</button>`;
const field = (key, label, type = "text", value = "", attr = "", maxLength = 256) =>
  `<label>${label}<input required name="${key}" type="${type}" value="${esc(value)}" maxlength="${maxLength}" ${attr}></label>`;
const pairingField = (label) =>
  field("code", label, "password", "", "autocomplete=off", 4096);
const check = (key, label, on, required = false) =>
  `<label class="check"><input type="checkbox" name="${key}" ${on ? "checked" : ""} ${required ? "required" : ""}>${label}</label>`;
const pass = () =>
  field(
    "password",
    "Password · 5 characters minimum",
    "password",
    "",
    "minlength=5 autocomplete=new-password",
  ) +
  field(
    "repeat",
    "Confirm password",
    "password",
    "",
    "autocomplete=new-password",
  );
const profile = (u) =>
  field("name", "Display name", "text", u?.name) +
  field("email", "Email", "email", u?.email, "autocomplete=username");
const form = (action, html, submit, cls = "primary", id = "") =>
  `<form data-action="${action}" data-id="${esc(id)}">${html}<button class="${cls}">${esc(submit)}</button></form>`;
function dialog(title, html) {
  modal.innerHTML = `<div class="bar"><h2 id="title">${esc(title)}</h2>${btn("close", "Close", "link", "", "Close")}</div>${html}`;
  if (!modal.open) modal.showModal();
  modal.querySelector("input,textarea,select")?.focus();
}
modal.onclose = () => {
  if (!modal.open) modal.replaceChildren();
};
function login(setup) {
  const title = setup ? "Create administrator" : "Sign in";
  root.innerHTML = `<div class="login"><div class="hero">${brand}<h1>Sync server<br>console</h1>${$("#landscape").innerHTML}</div>
 <main class="entry"><div class="overline">${esc(location.host)}</div><h1>${title}</h1><p>${setup ? "Use the setup key from your server operator." : invite ? "Sign in to accept your shared folder." : "Use your Cairn server account."}</p>
 ${form(setup ? "setup" : "login", setup ? field("key", "Setup key", "password", "", "autocomplete=off") + profile() + pass() : field("email", "Email", "email", "", "autocomplete=username") + field("password", "Password", "password", "", "autocomplete=current-password"), title)}</main></div>`;
}
function title(name, desc, buttons = "") {
  return `<div class="bar"><div><h1>${esc(name)}</h1><p>${esc(desc)}</p></div><div class="actions">${buttons}</div></div>`;
}
const panel = (label, body, action = "") =>
  `<section><div class="bar pad"><h2>${esc(label)}</h2>${action}</div>${body}</section>`;
const table = (cols, rows, empty = "No records yet.") =>
  rows.length
    ? `<div class="scroll"><table><thead><tr>${cols.map((c) => `<th>${c}</th>`).join("")}</tr></thead><tbody>${rows.map((row) => `<tr>${row.map((c) => `<td>${c}</td>`).join("")}</tr>`).join("")}</tbody></table></div>`
    : `<div class="empty"><span class="symbol">${icon(page)}</span>${esc(empty)}</div>`;
const search = (label) =>
  `<input type="search" aria-label="Search ${label}" placeholder="Search ${label}…">`;
document.oninput = (e) => {
  if (e.target.type === "search")
    e.target
      .closest("section")
      .querySelectorAll("tbody tr")
      .forEach(
        (r) =>
          (r.hidden = !r.textContent
            .toLowerCase()
            .includes(e.target.value.toLowerCase())),
      );
};
const cards = (items) =>
  `<div class="grid">${items.map(([symbol, label, value, caption]) => `<div class="card"><div class="row"><span class="symbol">${icon(symbol)}</span>${esc(label)}</div><strong>${esc(value)}</strong>${sub(caption)}</div>`).join("")}</div>`;
const shareName = (s) => s.name || s.share.slice(0, 12) + "…";
const shareById = (id) => data.shares.find((s) => s.share === id);
const account = (id) => data?.users?.find((u) => u.id === id);
const payload = (s) => s.op_bytes + s.live_bytes;
const total = (f) => data.shares.reduce((n, s) => n + f(s), 0);
const controls = () =>
  btn("pair", "Link device") +
  (data.me.admin ? btn("newShare", "New share", "primary", "", "Add") : "");
function shareTable(recent = false) {
  const payloadTotal = Math.max(1, total(payload));
  const list = [...data.shares].sort(
    (a, b) => (b.activity || 0) - (a.activity || 0),
  );
  return panel(
    recent ? "Recent shares" : "All shares",
    table(
      ["Share", "Type", "Storage", "Last active", ""],
      list
        .slice(0, recent ? 5 : list.length)
        .map((s) => [
          btn("share", shareName(s), "link", s.share) + sub(s.share),
          badge(
            s.kind,
            s.kind === "folder"
              ? ""
              : s.kind === "private"
                ? "neutral"
                : "warn",
          ),
          size(payload(s)) +
            `<progress aria-label="Share of payload" max="${payloadTotal}" value="${payload(s)}"></progress>`,
          date(s.activity),
          btn("share", "Manage", "", s.share),
        ]),
      "Create a shared folder or link an existing device.",
    ),
    recent ? btn("nav", "View all →", "link", "Shares") : search("shares"),
  );
}
function overview() {
  const d = data.database;
  return (
    title(
      "Overview",
      "Storage and activity across your sync server.",
      controls(),
    ) +
    cards([
      [
        "Storage",
        "Database",
        size(d.file_bytes),
        size(total(payload)) + " encrypted payload",
      ],
      [
        "Shares",
        "Shares",
        data.shares.length,
        data.shares.filter((s) => s.kind === "folder").length +
          " shared folders",
      ],
      [
        "Users",
        "Users",
        data.users.length,
        data.users.filter((u) => u.blocked).length + " blocked",
      ],
      [
        "Live",
        "Live rooms",
        total((s) => s.rooms),
        total((s) => s.live_ops).toLocaleString() + " saved edits",
      ],
    ]) +
    shareTable(true) +
    panel(
      "Recovery",
      `<div class="pad">Latest server backup${sub(date(data.backups[0]?.at))}</div>`,
      btn("nav", "Manage backups →", "link", "Backups"),
    )
  );
}
function users() {
  return (
    title(
      "Users",
      "Manage accounts and their linked devices.",
      btn("create", "Add user", "primary", "", "Add"),
    ) +
    panel(
      "Server accounts",
      table(
        ["Name", "Access", "Status", "Devices", ""],
        data.users.map((u) => [
          btn("user", u.name, "link", u.id) + sub(u.email),
          u.admin ? "Administrator" : "Member",
          badge(u.blocked ? "Blocked" : "Active", u.blocked ? "warn" : ""),
          data.devices.filter((d) => d.user === u.id).length,
          btn("user", "Manage", "", u.id),
        ]),
      ),
      search("users"),
    )
  );
}
// Native app sessions. Revoking one stops its linked member and device
// credentials at once. Owner credentials are kept so a folder is not orphaned.
function sessionTable(list, showUser) {
  return table(
    [
      "Device",
      ...(showUser ? ["Account"] : []),
      "Signed in",
      "Last active",
      "Status",
      "",
    ],
    list.map((s) => [
      esc(s.label) + sub(s.platform),
      ...(showUser ? [esc(account(s.user)?.name || "Removed account")] : []),
      date(s.created),
      date(s.seen),
      badge(
        s.active ? "Active" : s.revoked ? "Revoked" : "Signed out",
        s.active ? "" : "warn",
      ),
      s.active ? btn("revokeSession", "Revoke", "danger", s.id) : "",
    ]),
    "No app sign-ins yet.",
  );
}
function signins() {
  return (
    title(
      "Sign-ins",
      data.me.admin
        ? "Cairn apps signed in to server accounts."
        : "Cairn apps signed in to your account.",
    ) + panel("App sessions", sessionTable(data.sessions, data.me.admin))
  );
}
function userDetail(u) {
  const self = u.id === data.me.id;
  return (
    btn("nav", "← Users", "link", "Users") +
    title(
      u.name,
      u.email,
      btn("edit", "Edit profile", "", u.id) +
        btn("password", "Reset password", "", u.id) +
        (self
          ? ""
          : btn("block", u.blocked ? "Unblock" : "Block", "", u.id) +
            btn("delete", "Delete", "danger", u.id)),
    ) +
    panel(
      "Linked devices",
      table(
        ["Share", "Credential", "Role", "Last active", ""],
        data.devices
          .filter((d) => d.user === u.id)
          .map((d) => [
            esc(shareName(shareById(d.share))),
            esc(d.label || d.source) + sub(d.hash.slice(0, 12)),
            esc(d.role),
            date(d.last_seen),
            btn("share", "Manage", "", d.share),
          ]),
        "Assign a device from its share page.",
      ),
    ) +
    panel(
      "App sign-ins",
      sessionTable(
        data.sessions.filter((s) => s.user === u.id),
        false,
      ),
    )
  );
}
function shareDetail(s) {
  const devices = data.devices.filter((d) => d.share === s.share),
    folder = s.kind === "folder";
  const inherited = devices.find((d) => d.inherited);
  const rows = devices.map((d) => {
    const u = account(d.user);
    return [
      esc(d.label || d.source) +
        sub(d.hash
          ? d.hash.slice(0, 16) + (d.expires ? " · Unused until " + date(d.expires) : "")
          : "Expires " + date(d.expires)),
      badge(d.source === "owner" ? "owner" : d.role),
      !d.hash
        ? "Pending"
        : !data.me.admin
          ? "You"
          : u
            ? esc(u.name) + (u.blocked ? sub("Blocked") : "")
            : d.user
              ? "Deleted · blocked"
              : "Unlinked",
      date(d.last_seen) + sub("Cursor " + (d.cursor ?? "—")),
      `<div class="actions">${data.me.admin && d.hash && !d.pending ? btn("assign", "Assign", "", d.hash) : ""}${data.me.admin && ["grant", "paired"].includes(d.source) ? btn(d.source === "paired" ? "revokePairing" : "revoke", "Revoke", "danger", d.hash) : ""}</div>`,
    ];
  });
  return (
    btn("nav", "← Shares", "link", "Shares") +
    title(
      shareName(s),
      s.share,
      (data.me.admin ? btn("rename", "Rename") : "") +
        (data.me.admin && s.kind === "private" &&
        devices.some((d) => d.source === "grant" && d.role === "editor")
          ? btn("privatePair", "Pair another device", "primary")
          : "") +
        (inherited
          ? btn(
              "inherit",
              inherited.pending ? "Recover owner code" : "Get owner code",
              "primary",
              s.share,
            )
          : "") +
        (folder &&
        !inherited?.pending &&
        (data.me.admin || devices.some((d) => d.source === "owner"))
          ? owner
            ? btn("lock", "Lock controls")
            : btn("unlock", "Owner controls", "primary")
          : ""),
    ) +
    cards([
      ["Storage", "Payload", size(payload(s)), s.ops + " snapshots"],
      ["Live", "Live rooms", s.rooms, size(s.live_bytes) + " saved edits"],
      ["Backups", "Last sequence", s.head, s.checkpoints + " checkpoints"],
    ]) +
    (s.roster && !owner
      ? panel(
          "Folder members",
          table(
            ["Account", "Role"],
            s.roster.map((m) => [
              esc(m.name || "Unlinked device"),
              badge(m.role),
            ]),
          ),
        )
      : "") +
    (owner
      ? panel(
          "Folder members · epoch " + report.epoch,
          table(
            ["Device", "Status", "Role", ""],
            report.members.map((m) => [
              esc(m.label),
              m.pending
                ? (m.expires * 1000 <= Date.now() ? "Expired" : "Invited") +
                  sub(date(m.expires))
                : "Joined",
              esc(m.role),
              `<div class="actions">${btn("role", m.role === "viewer" ? "Make editor" : "Make viewer", "", m.id)}${btn("remove", "Remove", "danger", m.id)}</div>`,
            ]),
            "Invite someone to this folder.",
          ),
          btn("invite", "Invite member", "primary", "", "Add"),
        )
      : "") +
    panel(
      data.me.admin ? "Device access" : "Your devices",
      table(["Credential", "Role", "Account", "Last active", ""], rows),
    )
  );
}
function backups() {
  return (
    title(
      "Backups",
      "Create and verify recovery copies on the server.",
      btn("backup", "Create backup", "primary", "", "Add"),
    ) +
    panel(
      "Server copies",
      table(
        ["File", "Created", "Database size", ""],
        data.backups.map((b) => [
          esc(b.name),
          date(b.at),
          size(b.bytes),
          btn("verify", "Verify", "", b.name),
        ]),
        "No backups in this directory.",
      ),
    ) +
    `<p>Keep an off-server copy of the database, grants and manifest. Restore from the server command line.</p>`
  );
}
function clearPlan() {
  plan = null;
  $("#plan")?.replaceChildren();
}
function retention() {
  const p = plan?.policy || data.policy;
  const days = (key, label, value, min) =>
    field(key, label, "number", value, `min="${min}" max="36500"`);
  const review = plan
    ? panel(
        "Proposed removals",
        table(
          ["Share", "Category", "Target", "Size"],
          plan.items.map((i) => [
            esc(i.share),
            esc(i.kind),
            esc(i.target) + sub(i.detail),
            size(i.bytes),
          ]),
          "Nothing eligible for removal.",
        ),
        plan.items.length ? btn("apply", "Review deletion", "danger") : "",
      ) +
      panel(
        "Protected history",
        table(
          ["Share", "Category", "Reason"],
          plan.blocked.map((i) => [esc(i.share), esc(i.kind), esc(i.reason)]),
          "No blocked categories.",
        ),
      )
    : "";
  return (
    title(
      "Retention",
      "Preview a one-time cleanup. Each deletion requires a fresh review.",
    ) +
    panel(
      "Keep history",
      `<div class="pad">${form(
        "plan",
        days(
          "inv",
          "Days after invitation expiry",
          p.expired_invitations.after_days,
          0,
        ) +
          days(
            "retired",
            "Days after room retirement",
            p.retired_live_rooms.after_days,
            7,
          ) +
          days(
            "history",
            "Minimum checkpoint age in days",
            p.snapshot_history.keep_days,
            7,
          ) +
          days(
            "window",
            "Device compatibility window in days",
            p.snapshot_history.capability_window_days,
            1,
          ) +
          check(
            "stale",
            "Include earlier key generations. Unpublished edits could be lost.",
            !!p.unreachable_live_rooms,
          ) +
          days(
            "older",
            "Minimum age for earlier generations in days",
            p.unreachable_live_rooms?.after_days || 30,
            30,
          ),
        "Preview cleanup",
      )}</div>`,
    ) +
    `<div id="plan">${review}</div>`
  );
}
function monitoring() {
  const ops = data.operations;
  const limited = data.shares.filter((s) => s.quota_bytes != null);
  const pressure = limited.filter((s) => payload(s) >= s.quota_bytes * 0.9);
  const usage = table(
    ["Share", "Stored", "Limit", "Used"],
    [...data.shares]
      .sort((a, b) => payload(b) - payload(a))
      .map((s) => {
        const percent = s.quota_bytes
          ? Math.ceil((100 * payload(s)) / s.quota_bytes)
          : null;
        return [
          btn("share", shareName(s), "link", s.share),
          size(payload(s)),
          s.quota_bytes == null ? "Unlimited" : size(s.quota_bytes),
          s.quota_bytes === 0
            ? badge("Writes blocked", "warn")
            : percent == null
              ? "—"
              : badge(percent + "%", percent >= 90 ? "warn" : ""),
        ];
      }),
    "No shares to monitor.",
  );
  const audit = table(
    ["Time", "Event", "Actor", "Share", "Status"],
    ops.audit.map((event) => [
      date(event.at),
      esc(event.action),
      esc(account(event.actor)?.name || event.actor?.slice(0, 12) || "—"),
      event.share === "*"
        ? "Default"
        : esc(shareById(event.share)?.name || event.share?.slice(0, 12) || "—"),
      badge(event.status, event.status >= 400 ? "warn" : ""),
    ]),
    "No activity recorded.",
  );
  return (
    title(
      "Monitoring",
      "Request counters reset on restart. Refresh to see the latest activity.",
    ) +
    cards([
      ["Live", "Requests", ops.requests.toLocaleString(), "Since startup"],
      ["Retention", "Errors", ops.errors.toLocaleString(), "Since startup"],
      [
        "Storage",
        "Default limit",
        ops.quota_bytes == null ? "Unlimited" : size(ops.quota_bytes),
        "Per share",
      ],
      [
        "Storage",
        "Total payload",
        size(ops.payload_bytes),
        ops.total_quota_bytes == null
          ? "No combined limit"
          : (ops.payload_bytes >= ops.total_quota_bytes ? "Limit reached · " : "Limit · ") +
            size(ops.total_quota_bytes),
      ],
      ["Shares", "Near share limit", pressure.length, "At least 90% used"],
    ]) +
    panel("Share storage", usage, search("shares")) +
    panel("Recent audit events", audit, search("events"))
  );
}

function render() {
  const me = data.me,
    nav = me.admin
      ? [
          "Overview",
          "Shares",
          "Users",
          "Sign-ins",
          "Monitoring",
          "Backups",
          "Retention",
        ]
      : ["Shares", "Sign-ins"];
  if (!nav.includes(page)) page = "Shares";
  const content =
    page === "Shares"
      ? shareById(selected)
        ? shareDetail(shareById(selected))
        : title(
            "Shares",
            "Manage encrypted vaults and shared folders.",
            controls(),
          ) + shareTable()
      : page === "Users"
        ? account(selected)
          ? userDetail(account(selected))
          : users()
        : page === "Sign-ins"
          ? signins()
          : page === "Monitoring"
            ? monitoring()
            : page === "Backups"
              ? backups()
              : page === "Retention"
                ? retention()
                : overview();
  root.innerHTML = `<aside>${brand}<nav>${nav.map((k) => btn("nav", k, page === k ? "active" : "", k, k)).join("")}</nav><div class="foot"><div class="profile"><div class="avatar">${esc(me.name[0].toUpperCase())}</div><div>${esc(me.name)}${sub(me.admin ? "Administrator" : "Member")}</div></div>${btn("logout", "Sign out", "", "", "Exit")}</div></aside><main><div class="wrap"><header class="bar"><div class="row"><i class="dot"></i>${esc(location.host)}</div><div class="actions">${btn("password", "Change password", "", me.id)}${btn("refresh", "Refresh", "", "", "Refresh")}</div></header>${content}</div></main>`;
  document.title = page + " · Cairn";
}

// Match SyncPair in apps/apple/Membership.swift. Never send the folder key.
const bytes = (n) => crypto.getRandomValues(new Uint8Array(n));
const hex = (b) =>
  Array.from(new Uint8Array(b), (v) => v.toString(16).padStart(2, "0")).join(
    "",
  );
const utf = (s) => new TextEncoder().encode(s);
const digest = async (s) => hex(await crypto.subtle.digest("SHA-256", utf(s)));
const b64 = (b) => btoa(String.fromCharCode(...new Uint8Array(b)));
const raw = (s) => Uint8Array.from(atob(s), (v) => v.charCodeAt(0));
const encode = (pair) => btoa(JSON.stringify(pair));
function decode(code) {
  try {
    const p = JSON.parse(atob(code.trim().replace(/^cairn-pair:/, "")));
    if (
      typeof p.server === "string" &&
      p.server.replace(/\/$/, "") === location.origin &&
      /^[a-f0-9]{32}$/.test(p.share) &&
      /^[a-f0-9]{64}$/i.test(p.token) &&
      raw(p.key).length === 32 &&
      (!p.invitation ||
        (/^[a-f0-9]{32}$/.test(p.memberID) &&
          p.folderOnly === true &&
          !p.owner))
    )
      return p;
  } catch {}
  throw Error("Enter a valid Cairn pairing code for this server.");
}
const members = (p, body) =>
  request("/v1/shares/" + p.share + "/members", body, {
    Authorization: "Bearer " + p.token,
  });
async function membership(p) {
  const r = await members(p);
  if (
    r.role !== "owner" ||
    !Number.isInteger(r.epoch) ||
    r.epoch < 0 ||
    r.epoch > 1024
  )
    throw Error("An owner code is required.");
  return r;
}
async function derive(p, purpose) {
  const k = await crypto.subtle.importKey("raw", raw(p.key), "HKDF", false, [
    "deriveBits",
  ]);
  return new Uint8Array(
    await crypto.subtle.deriveBits(
      {
        name: "HKDF",
        hash: "SHA-256",
        salt: utf(p.share),
        info: utf("cairn/folder/v1/" + purpose),
      },
      k,
      256,
    ),
  );
}
async function wrap(p, ids, epoch) {
  const material = new Uint8Array(32 * (epoch + 1));
  for (let i = 0; i <= epoch; i++)
    material.set(await derive(p, "epoch/" + i), i * 32);
  const wrapped = {};
  for (const id of ids) {
    const key = await crypto.subtle.importKey(
        "raw",
        await derive(p, "member/" + id),
        "AES-GCM",
        false,
        ["encrypt"],
      ),
      iv = bytes(12);
    const result = await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv,
        additionalData: utf(`cairn/keys/v1/${p.share}/${id}/${epoch}`),
      },
      key,
      material,
    );
    wrapped[id] = b64([...iv, ...new Uint8Array(result)]);
  }
  return wrapped;
}
function showCode(pair, message, qr = "") {
  const code = encode(pair);
  dialog(
    pair.invitation ? "One-time invitation" : "Save your pairing code",
    `<p>${esc(message)}</p>${qr}<br><label>Pairing code<textarea readonly id="code">${esc(code)}</textarea></label><div class="actions">${btn("copy", "Copy code", "primary", "code")}</div>` +
      (pair.invitation
        ? `<br><label>Invitation link<textarea readonly id="url">${esc(location.origin + "/app/#invite=" + code)}</textarea></label><div class="actions">${btn("copy", "Copy link", "", "url")}</div>`
        : ""),
  );
}
const link = (p) => api("link", { share: p.share, token: p.token });
// Each administrator browser holds its own non-exportable recovery key.
// Folder keys are wrapped locally and released only after the server has
// transferred the corresponding grant to this account.
let recoveryBrowser = null;
function idbResult(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}
async function enrollBrowser() {
  const uid = data.me.id;
  const open = indexedDB.open("cairn-ownership", 1);
  open.onupgradeneeded = () => open.result.createObjectStore("keys");
  const db = await idbResult(open);
  let pair;
  try {
    pair = await idbResult(db.transaction("keys").objectStore("keys").get(uid));
    if (!pair) {
      pair = await crypto.subtle.generateKey(
        {
          name: "RSA-OAEP",
          modulusLength: 3072,
          publicExponent: new Uint8Array([1, 0, 1]),
          hash: "SHA-256",
        },
        false,
        ["encrypt", "decrypt"],
      );
      const tx = db.transaction("keys", "readwrite");
      await new Promise((resolve, reject) => {
        tx.oncomplete = resolve;
        tx.onabort = () => reject(tx.error);
        tx.objectStore("keys").add(pair, uid);
      });
    }
  } finally {
    db.close();
  }
  const exported = b64(await crypto.subtle.exportKey("spki", pair.publicKey));
  const { id } = await api("enroll", { public: exported });
  recoveryBrowser = { id, uid, key: pair.privateKey };
}

const wrappingContext = (share, original) => ({
  name: "RSA-OAEP",
  label: utf("cairn/ownership/v1/" + share + "/" + original),
});
async function protectFolder(p) {
  const proof = { share: p.share, token: p.token };
  const { keys, original } = await api("protect", proof);
  const boxes = {};
  for (const [id, spki] of Object.entries(keys)) {
    try {
      const key = await crypto.subtle.importKey(
        "spki",
        raw(spki),
        { name: "RSA-OAEP", hash: "SHA-256" },
        false,
        ["encrypt"],
      );
      if (key.algorithm.modulusLength !== 3072) continue;
      boxes[id] = b64(
        await crypto.subtle.encrypt(
          wrappingContext(p.share, original),
          key,
          raw(p.key),
        ),
      );
    } catch {
      continue;
    }
    if (Object.keys(boxes).length === 40) {
      await api("protect", { ...proof, boxes });
      for (const id of Object.keys(boxes)) delete boxes[id];
    }
  }
  if (Object.keys(boxes).length) await api("protect", { ...proof, boxes });
}

async function recoverFolder(share, code) {
  const info = await api("recoverOwner", {
    share,
    browser: recoveryBrowser?.id,
  });
  let key;
  if (code) {
    const p = decode(code);
    if (
      !p.owner ||
      p.share !== share ||
      ![info.previous, info.original].includes(await digest(p.token))
    ) {
      throw Error(
        "Use a saved owner code from this folder's previous or original owner.",
      );
    }
    key = p.key;
  } else if (info.sealed && recoveryBrowser) {
    try {
      key = b64(
        await crypto.subtle.decrypt(
          wrappingContext(share, info.original),
          recoveryBrowser.key,
          raw(info.sealed),
        ),
      );
    } catch {
      return null;
    }
  } else return null;
  if (raw(key).length !== 32) throw Error("The recovered key is invalid.");
  // A fresh, recipient-only salt keeps the old owner token unusable. Retrying
  // after a lost activation response yields the same credential.
  const p = {
    server: location.origin,
    share,
    key,
    folderOnly: true,
    owner: true,
  };
  p.token = hex(await derive(p, "successor/" + info.salt));
  await api("recoverOwner", {
    share,
    expected: info.current,
    hash: await digest(p.token),
  });
  return p;
}

async function deleteAccount(id, submit) {
  if (!submit) {
    const { folders } = await api("transferPreview", {
      id,
      browser: recoveryBrowser?.id,
    });
    const names = folders.map(
      (f) =>
        shareName(shareById(f.share) || f) +
        (f.ready ? " (ready)" : " (saved owner code required)"),
    );
    return confirmAction(
      "delete",
      id,
      "Delete account",
      "Delete " +
        account(id).name +
        "? " +
        (names.length
          ? "You will inherit these folders and the old owner codes and pending invitations will stop working. " +
            names.join(", ") +
            ". "
          : "No linked folders will transfer. ") +
        "Other linked devices will remain blocked.",
    );
  }
  const { transferred } = await api("delete", { id });
  modal.close();
  let ready = 0;
  for (const share of transferred) {
    try {
      if (await recoverFolder(share)) ready++;
    } catch {
      /* Recovery is retryable from the share page after deletion. */
    }
  }
  await refresh();
  if (!transferred.length) {
    navigate("Users");
    return notify("Account deleted");
  }
  navigate("Shares", transferred.length === 1 ? transferred[0] : null);
  dialog(
    "Ownership transferred",
    "<p>Account deleted. " +
      ready +
      " of " +
      transferred.length +
      " folders are ready in this browser. Save each new owner code before clearing browser data.</p><br>" +
      transferred
        .map(
          (share) =>
            `<div class="bar"><strong>${esc(shareName(shareById(share) || { share }))}</strong>${btn("inherit", "Get owner code", "primary", share)}</div>`,
        )
        .join("<br>"),
  );
}

function navigate(next, id) {
  page = next;
  selected = id;
  owner = report = plan = null;
  render();
  window.scrollTo(0, 0);
}
function confirmAction(action, id, title, description) {
  dialog(
    title,
    form(
      action,
      `<p>${esc(description)}</p>` +
        check("confirm", "I understand this change", false, true),
      title,
      "danger",
      id,
    ),
  );
}
function offerInvite() {
  if (!invite) return;
  const p = decode(invite);
  if (!p.invitation) throw Error("This link is not an invitation.");
  dialog(
    "Join shared folder",
    form(
      "claim",
      `<p>Claim access to ${esc(p.share)} on ${esc(location.host)} and link this device to your account. Save the resulting code in Cairn.</p>`,
      "Accept invitation",
    ),
  );
}
async function refresh(fresh) {
  data = fresh || (await api("state"));
  if (!data.me) {
    const setup = data.setup;
    reset();
    login(setup);
    return;
  }
  data.sessions = (await api("sessions")).sessions;
  if (data.me.admin && recoveryBrowser?.uid !== data.me.id) {
    try {
      await enrollBrowser();
    } catch {
      notify(
        "This browser could not register for automatic recovery. Keep your owner codes.",
        true,
      );
    }
  }
  if (owner) {
    try {
      report = await membership(owner);
    } catch (error) {
      owner = report = null;
      render();
      throw error;
    }
  }
  render();
}
async function act(action, id, f, submit) {
  const u = id && id === data?.me?.id ? data.me : account(id);
  if (submit && f.repeat !== undefined) {
    if (f.password !== f.repeat) throw Error("The passwords do not match.");
    delete f.repeat;
  }
  switch (action) {
    case "setup":
    case "login":
      await refresh(await api(action, f));
      return offerInvite();
    case "logout":
      await api("logout");
      invite = "";
      reset();
      return login(false);
    case "nav":
      return navigate(id);
    case "user":
      return navigate("Users", id);
    case "share":
      return navigate("Shares", id);
    case "refresh":
      clearPlan();
      return refresh();
    case "close":
      invite = "";
      return modal.close();
    case "lock":
      owner = report = null;
      return render();
    case "copy": {
      const el = document.getElementById(id);
      el.select();
      await navigator.clipboard.writeText(el.value);

      el
        .closest("label")
        .nextElementSibling.querySelector("button").textContent = "Copied";
      return;
    }
    case "create":
    case "edit":
      if (!submit)
        return dialog(
          u ? "Edit profile" : "Add user",
          form(
            action,
            profile(u) +
              (u ? "" : pass()) +
              check("admin", "Administrator", u?.admin),
            u ? "Save changes" : "Create account",
            "primary",
            id,
          ),
        );
      await api(action, { ...f, id, admin: !!f.admin });
      break;
    case "password":
      if (!submit)
        return dialog(
          id === data.me.id ? "Change password" : "Reset password",
          form(
            action,
            `<p>Sign ${esc(u.name)} out of all web sessions.</p>` +
              (id === data.me.id
                ? field(
                    "current",
                    "Current password",
                    "password",
                    "",
                    "autocomplete=current-password",
                  )
                : "") +
              pass(),
            "Save password",
            "primary",
            id,
          ),
        );
      await api(action, {
        id,
        password: f.password,
        ...(id === data.me.id ? { current: f.current } : {}),
      });
      break;
    case "delete":
      return deleteAccount(id, submit);
    case "block": {
      if (!submit)
        return confirmAction(
          action,
          id,
          u.blocked ? "Unblock account" : "Block account",
          u.name +
            " · " +
            (u.blocked
              ? "Restore sign-in and linked device access."
              : "Stop sign-in and linked device access. Unlinked devices and existing local copies are unaffected."),
        );
      await api(action, { id, blocked: !u.blocked });
      break;
    }
    case "revokeSession": {
      if (!submit)
        return confirmAction(
          action,
          id,
          "Revoke app session",
          "Sign this app out now and stop its linked device credentials. Owner credentials stay active; transfer ownership to replace them.",
        );
      const r = await api(action, { session: id });
      if (r.retained.length)
        notify(
          "Owner credentials were kept for " +
            r.retained.length +
            " folder(s).",
        );
      break;
    }
    case "inherit": {
      const p = await recoverFolder(id, f.code);
      if (!p)
        return dialog(
          "Recover folder key",
          form(
            "inherit",
            "<p>Ownership has transferred. This browser has no encrypted copy. Use an enrolled browser or enter the previous owner's saved code. Its old token stays revoked.</p>" +
              pairingField("Saved owner code"),
            "Get owner code",
            "primary",
            id,
          ),
        );
      showCode(
        p,
        "Save this replacement owner code securely. Use it in Cairn to connect as the new owner.",
      );
      await protectFolder(p).catch(() =>
        notify("Save this code. Other browsers could not be enrolled.", true),
      );
      await refresh();
      navigate("Shares", id);
      report = await membership(p);
      owner = p;
      render();
      return;
    }
    case "assign":
      if (!submit)
        return dialog(
          "Assign device",
          form(
            action,
            `<p>Reassigning a blocked device restores its access. This does not transfer its encryption key.</p><label>Account<select name="user" required><option value="">Select account</option>${data.users
              .filter((u) => !u.blocked)
              .map(
                (u) => `<option value="${esc(u.id)}">${esc(u.email)}</option>`,
              )
              .join("")}</select></label>`,
            "Assign",
            "primary",
            id,
          ),
        );
      await api("link", { share: selected, hash: id, user: f.user });
      break;
    case "revokePairing":
    case "revoke":
      if (!submit) {
        const paired = action === "revokePairing";
        return confirmAction(
          action,
          id,
          paired ? "Revoke paired device" : "Revoke device",
          paired
            ? "Remove this device’s access to the vault. Other devices keep their access."
            : "Remove this grant from the server. Update the pairing inventory before exporting grants again.",
        );
      }
      await api(action, { share: selected, hash: id });
      break;
    case "rename":
      if (!submit)
        return dialog(
          "Rename share",
          form(
            action,
            field("name", "Console name", "text", shareById(selected).name),
            "Save",
          ),
        );
      await api(action, { share: selected, name: f.name });
      break;
    case "newShare": {
      if (!submit)
        return dialog(
          "New shared folder",
          form(
            action,
            field("name", "Folder name") +
              sub(
                "Save the owner code. Enrolled administrator browsers receive encrypted recovery copies for ownership transfer on account deletion.",
              ),
            "Create share",
          ),
        );
      const p = {
        server: location.origin,
        share: hex(bytes(16)),
        token: hex(bytes(32)),
        key: b64(bytes(32)),
        folderOnly: true,
        owner: true,
      };
      const hash = await digest(p.token);
      showCode(
        p,
        "Creation pending. Keep this code if the response is lost and check whether the share exists.",
      );
      await api(action, { name: f.name, share: p.share, hash });
      await protectFolder(p).catch(() =>
        notify(
          "Folder created without automatic recovery. Save your owner code and reopen owner controls.",
          true,
        ),
      );
      showCode(
        p,
        "Keep this owner code safe. Paste it into Cairn to pair your folder, or unlock owner controls here.",
      );
      await refresh();
      return navigate("Shares", p.share);
    }
    case "privatePair": {
      if (!submit)
        return dialog("Pair another device", form(action,
          pairingField("Existing whole-vault editor pairing code") +
            sub("Use an administrator-issued code for this vault. Its encryption key stays in this browser."),
          "Generate pairing code"));
      const parent = decode(f.code);
      if (parent.share !== selected || parent.folderOnly || parent.owner || parent.invitation)
        throw Error("Use the whole-vault editor code for the selected vault.");
      const device = {
        server: parent.server, share: parent.share, key: parent.key, token: hex(bytes(32)),
      };
      const qr = qrcode(0, "M");
      qr.addData("cairn-pair:" + encode(device));
      qr.make();
      const graphic = qr.createSvgTag({cellSize: 4, title: "Whole-vault pairing QR code"});
      await request("/v1/shares/" + device.share + "/private-devices/" + await digest(device.token),
        null, {Authorization: "Bearer " + parent.token}, "PUT");
      showCode(device, "Scan in Cairn or transfer the code privately. It grants read and write access to this vault. " +
        "Use it within 24 hours: an unused code then stops working.",
        '<div class="pairing-qr">' + graphic + '</div>');
      return refresh();
    }
    case "pair":
    case "unlock": {
      if (!submit)
        return dialog(
          action === "pair" ? "Link device" : "Unlock owner controls",
          form(
            action,
            pairingField(
              action === "pair" ? "Pairing or invitation code" : "Owner pairing code",
            ) +
              sub(
                "The raw key stays in this browser. For owner codes, encrypted recovery copies are prepared for enrolled administrator browsers on account deletion.",
              ),
            action === "pair" ? "Continue" : "Unlock",
          ),
        );
      const p = decode(f.code);
      if (action === "unlock") {
        if (!p.owner || p.share !== selected)
          throw Error("Use the owner code for this folder.");
        report = await membership(p);
        await protectFolder(p);
        owner = p;
        modal.close();
        return render();
      }
      if (p.invitation) {
        invite = encode(p);
        return offerInvite();
      }
      await link(p);
      if (p.owner) await protectFolder(p);
      modal.close();
      await refresh();
      return navigate("Shares", p.share);
    }
    case "claim": {
      const p = decode(invite),
        claimed = {
          server: p.server,
          share: p.share,
          token: hex(bytes(32)),
          key: p.key,
          memberID: p.memberID,
          folderOnly: true,
        };
      showCode(
        claimed,
        "Claim pending. Keep this code if the response is lost and try linking it again.",
      );
      await members(p, {
        action: "claim",
        id: p.memberID,
        device: await digest(claimed.token),
      });
      invite = "";
      showCode(
        claimed,
        "Invitation accepted. Save this code now and paste it into Cairn. If linking fails, use Link device with this code.",
      );
      await link(claimed);
      await refresh();
      return navigate("Shares", p.share);
    }
    case "invite": {
      if (!submit)
        return dialog(
          "Invite member",
          form(
            action,
            field("label", "Device label", "text", "", "", 100) +
              '<label>Access<select name="role"><option value="viewer">Viewer</option><option value="editor">Editor</option></select></label>' +
              field(
                "hours",
                "Expires after (hours)",
                "number",
                24,
                "min=1 max=720",
              ),
            "Create invitation",
          ),
        );
      const memberID = hex(bytes(16)),
        token = hex(bytes(32));
      const p = {
        server: location.origin,
        share: selected,
        memberID,
        token,
        key: b64(await derive(owner, "member/" + memberID)),
        folderOnly: true,
        invitation: true,
      };
      await members(owner, {
        action,
        id: memberID,
        version: report.version,
        label: f.label,
        role: f.role,
        lifetime_hours: Number(f.hours),
        ticket: await digest(token),
        wrapped: await wrap(owner, [memberID], report.epoch),
      });
      showCode(
        p,
        `Send privately. Use the code in Cairn or the link with a web account. Single use, valid for ${f.hours} hours.`,
      );
      return refresh();
    }
    case "role": {
      const m = report.members.find((m) => m.id === id);
      const role = m.role === "viewer" ? "editor" : "viewer";
      if (!submit)
        return dialog(
          "Change role",
          form(
            action,
            `<p>Make ${esc(m.label)} a${role === "editor" ? "n" : ""} ${role}?</p>`,
            "Change role",
            "primary",
            id,
          ),
        );
      await members(owner, { action, id, version: report.version, role });
      break;
    }
    case "remove":
      if (!submit)
        return confirmAction(
          action,
          id,
          "Remove member",
          "Revoke access and rotate the folder key. Existing copies stay on the device.",
        );
      await members(owner, {
        action: "revoke",
        id,
        version: report.version,
        wrapped: await wrap(
          owner,
          report.members.map((m) => m.id).filter((mid) => mid !== id),
          report.epoch + 1,
        ),
      });
      break;
    case "backup":
      await api("backup");
      break;
    case "verify": {
      const r = await api("verify", { file: id });
      return notify("Backup verified · " + r.shares + (r.shares === 1 ? " share" : " shares"));
    }
    case "plan": {
      const revision = policyRevision;
      const preview = await api("plan", {
        policy: {
          expired_invitations: { after_days: +f.inv },
          retired_live_rooms: { after_days: +f.retired },
          snapshot_history: {
            keep_days: +f.history,
            capability_window_days: +f.window,
          },
          unreachable_live_rooms: f.stale ? { after_days: +f.older } : null,
        },
      });
      if (revision !== policyRevision) return;
      plan = preview;
      render();
      return $("#plan").scrollIntoView();
    }
    case "apply":
      if (!submit)
        return confirmAction(
          action,
          "",
          "Back up and delete",
          `Remove ${plan.items.length} reviewed items after creating a verified backup. Review code ${plan.digest}.`,
        );
      await api("apply", { policy: plan.policy, digest: plan.digest });
      clearPlan();
      break;
    default:
      throw Error("Unknown command");
  }
  modal.close();
  if ((action === "password" || action === "edit") && id === data.me.id) {
    reset();
    login(false);
    return notify("Account updated. Sign in again.");
  }
  await refresh();
  notify("Changes saved");
}
async function run(fn, el) {
  if (busy) return;
  notice.hidden = true;
  busy = true;
  document.body.setAttribute("aria-busy", "true");
  el?.setAttribute("disabled", "");
  document.querySelectorAll(".error:not(#notice)").forEach((n) => n.remove());
  try {
    await fn();
  } catch (e) {
    if (modal.open || $(".entry")) {
      const error = document.createElement("div");
      error.className = "error";
      error.role = "alert";
      error.textContent = e.message;
      (modal.open ? modal : $(".entry")).append(error);
    } else {
      if (!data?.me) root.innerHTML = btn("refresh", "Retry connection");
      notify(e.message, true);
    }
  } finally {
    busy = false;
    document.body.removeAttribute("aria-busy");
    el?.removeAttribute("disabled");
  }
}
document.onclick = (e) => {
  const b = e.target.closest("button[data-action]");
  if (b) run(() => act(b.dataset.action, b.dataset.id, {}, false), b);
};
document.onsubmit = (e) => {
  e.preventDefault();
  const f = e.target;
  run(
    () =>
      act(
        f.dataset.action,
        f.dataset.id,
        Object.fromEntries(new FormData(f)),
        true,
      ),
    e.submitter,
  );
};
modal.oncancel = (e) => {
  if (busy) e.preventDefault();
  else invite = "";
};
document.addEventListener("input", (e) => {
  if (!e.target.closest('form[data-action="plan"]')) return;
  policyRevision++;
  clearPlan();
});
run(async () => {
  await refresh();
  if (data?.me) offerInvite();
});
