/// The phone page: one document, no build step, no CDN. Module text only ever reaches the DOM through
/// `textContent` and `setAttribute`.
let homepageHTML = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>Menu Services</title>
<style>
:root {
  --bg: #f4f4f6; --card: #fff; --fg: #1c1c1e; --dim: #6e6e73; --line: #e3e3e8; --accent: #0a64d8;
  --ok: #26a249; --work: #1f7aec; --bad: #d92d20; --idle: #9a9aa0; --btn: #eceef2;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #000; --card: #1c1c1e; --fg: #f2f2f7; --dim: #98989f; --line: #2c2c2e; --accent: #4c9bff;
    --ok: #32d35f; --work: #4c9bff; --bad: #ff5a4f; --idle: #7c7c82; --btn: #2c2c2e;
  }
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.35 -apple-system, system-ui, sans-serif; }
main { max-width: 640px; margin: 0 auto; padding: 12px 12px 40px; }
h1 { font-size: 20px; margin: 8px 4px 12px; }
#offline { display: none; background: var(--bad); color: #fff; font-size: 13px; padding: 4px 10px; border-radius: 8px; margin-bottom: 8px; }
.row { background: var(--card); border: 1px solid var(--line); border-radius: 12px; margin-bottom: 8px; overflow: hidden; }
.hd { display: flex; align-items: center; gap: 10px; padding: 12px; min-height: 48px; cursor: pointer; -webkit-tap-highlight-color: transparent; }
.dot { flex: none; width: 10px; height: 10px; border-radius: 50%; background: var(--c); border: 2px solid var(--c); }
.dot.hollow { background: transparent; }
.ic { flex: none; width: 22px; height: 22px; background: currentColor; -webkit-mask: center / contain no-repeat; mask: center / contain no-repeat; }
.txt { flex: 1; min-width: 0; }
.name { font-weight: 600; }
.head { color: var(--dim); font-size: 14px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
a { color: var(--accent); }
a.open { flex: none; background: var(--btn); border-radius: 8px; padding: 6px 12px; text-decoration: none; font-weight: 600; font-size: 14px; }
.detail { display: none; padding: 0 12px 12px 44px; border-top: 1px solid var(--line); }
.row.open .detail { display: block; }
.detail p { margin: 8px 0 0; font-size: 14px; color: var(--dim); overflow-wrap: anywhere; }
.links, .btns { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 10px; align-items: center; }
button, .links a, .btns a { font: inherit; font-size: 14px; color: var(--fg); background: var(--btn); border: 0; border-radius: 8px; padding: 8px 14px; min-height: 40px; text-decoration: none; display: inline-flex; align-items: center; }
.links a { color: var(--accent); }
button:disabled { opacity: .4; }
.acct { background: var(--card); border: 1px solid var(--line); border-radius: 12px; margin-bottom: 8px; padding: 12px; }
.acct .top { display: flex; align-items: center; gap: 10px; }
.acct p { margin: 10px 0 0; font-size: 14px; }
.acct .otc { font: 600 22px ui-monospace, monospace; letter-spacing: 1px; user-select: all; -webkit-user-select: all; }
.acct form { display: flex; gap: 8px; margin-top: 10px; }
.acct input { flex: 1; min-width: 0; font: inherit; color: var(--fg); background: var(--bg); border: 1px solid var(--line); border-radius: 8px; padding: 8px; }
.fb { font-size: 13px; color: var(--dim); }
.fb.ok { color: var(--ok); } .fb.bad { color: var(--bad); }
</style>
</head>
<body>
<main>
<h1>Menu Services</h1>
<div id="offline">offline - retrying</div>
<div id="accounts"></div>
<div id="list"></div>
</main>
<script>
"use strict";
var listEl = document.getElementById("list"), offlineEl = document.getElementById("offline");
var expanded = {}, fb = {}, pending = {}, last = "", mods = [];
var COLORS = { ok: "--ok", working: "--work", error: "--bad", stuck: "--bad" };
var HOLLOW = { stuck: 1, paused: 1 };

function el(tag, cls, text) {
  var e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}
function safeURL(u) { return !/^[\s\u0000-\u001f]*(javascript|data|vbscript):/i.test(u); }
function anchor(text, url) {
  var a = el("a", null, text);
  if (safeURL(url)) a.setAttribute("href", url);
  a.setAttribute("target", "_blank");
  a.setAttribute("rel", "noopener");
  return a;
}
function setFb(key, text, cls) { fb[key] = { text: text, cls: cls }; render(true); }

function api(method, path, data) {
  return fetch(path, { method: method, headers: method === "POST" ? { "Content-Type": "application/json" } : {}, body: method === "POST" ? JSON.stringify(data || {}) : undefined })
    .then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) {
        if (!r.ok) throw new Error(j.error || ("HTTP " + r.status));
        return j;
      });
    });
}
function control(m, what) {
  var key = m.id + ":" + what;
  setFb(key, "running…", "");
  api("POST", "/api/modules/" + m.id + "/" + what).then(function () {
    setFb(key, "✓", "ok");
    poll();
  }, function (e) { setFb(key, "✗ " + e.message, "bad"); });
}
function runAction(m, a) {
  var key = m.id + ":a" + a.index;
  var prev = a.last ? a.last.at : null;
  setFb(key, "running…", "");
  api("POST", "/api/modules/" + m.id + "/actions/" + a.index, { title: a.title }).then(function (j) {
    if (j.state === "running") { pending[key] = { id: m.id, index: a.index, prev: prev }; poll(); }
    else setFb(key, "✓", "ok");
  }, function (e) { setFb(key, "✗ " + e.message, "bad"); });
}
// An exec finishes later: it is done once the module reports a run newer than the one seen at tap time.
// (Compared against the Mac's own earlier timestamp, so a skewed phone clock cannot matter.)
function resolvePending() {
  Object.keys(pending).forEach(function (key) {
    var p = pending[key], m = mods.filter(function (x) { return x.id === p.id; })[0];
    var a = m && m.actions.filter(function (x) { return x.index === p.index; })[0];
    if (!a) { delete pending[key]; delete fb[key]; return; }
    var l = a.last;
    if (l && l.state !== "running" && (p.prev == null || l.at > p.prev)) {
      delete pending[key];
      fb[key] = l.state === "ok" ? { text: "✓", cls: "ok" } : { text: "✗ " + (l.detail || "failed"), cls: "bad" };
    }
  });
}

function fbSpan(key) {
  var f = fb[key];
  return f ? el("span", "fb " + f.cls, f.text) : null;
}
function button(label, disabled, fn, key) {
  var b = el("button", null, label);
  b.setAttribute("type", "button");
  if (disabled) b.disabled = true;
  b.addEventListener("click", function (ev) { ev.stopPropagation(); fn(); });
  var wrap = el("span");
  wrap.style.display = "inline-flex"; wrap.style.alignItems = "center"; wrap.style.gap = "8px";
  wrap.appendChild(b);
  var f = fbSpan(key);
  if (f) wrap.appendChild(f);
  return wrap;
}

function row(m) {
  var r = el("div", "row" + (expanded[m.id] ? " open" : ""));
  var hd = el("div", "hd");
  hd.setAttribute("role", "button");
  hd.setAttribute("tabindex", "0");
  hd.setAttribute("aria-expanded", expanded[m.id] ? "true" : "false");
  var dot = el("span", "dot" + (HOLLOW[m.health] ? " hollow" : ""));
  dot.style.setProperty("--c", "var(" + (COLORS[m.health] || "--idle") + ")");
  dot.setAttribute("title", m.health);
  var ic = el("span", "ic");
  var u = "url(/icon/" + m.id + ")";
  ic.style.webkitMaskImage = u; ic.style.maskImage = u;
  var txt = el("div", "txt");
  txt.appendChild(el("div", "name", m.name));
  txt.appendChild(el("div", "head", m.paused ? "paused" : (m.headline || m.health)));
  hd.appendChild(dot); hd.appendChild(ic); hd.appendChild(txt);
  if (m.open) {
    var o = anchor("Open", m.open);
    o.className = "open";
    o.addEventListener("click", function (ev) { ev.stopPropagation(); });
    hd.appendChild(o);
  }
  function toggle() { expanded[m.id] = !expanded[m.id]; render(true); }
  hd.addEventListener("click", toggle);
  hd.addEventListener("keydown", function (ev) { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); toggle(); } });
  r.appendChild(hd);

  var d = el("div", "detail");
  m.lines.forEach(function (l) { d.appendChild(el("p", null, l)); });
  if (m.links.length) {
    var ls = el("div", "links");
    m.links.forEach(function (l) { ls.appendChild(anchor(l.title, l.url)); });
    d.appendChild(ls);
  }
  var bs = el("div", "btns");
  m.actions.forEach(function (a) {
    if (a.kind === "link") { bs.appendChild(anchor(a.title, a.url)); return; }
    bs.appendChild(button(a.title, m.paused, function () { runAction(m, a); }, m.id + ":a" + a.index));
  });
  bs.appendChild(button(m.paused ? "Resume" : "Pause", false, function () { control(m, m.paused ? "resume" : "pause"); }, m.id + ":" + (m.paused ? "resume" : "pause")));
  bs.appendChild(button("Restart", false, function () { control(m, "restart"); }, m.id + ":restart"));
  d.appendChild(bs);
  r.appendChild(d);
  return r;
}

function render(force) {
  var sig = JSON.stringify(mods) + JSON.stringify(expanded) + JSON.stringify(fb);
  if (!force && sig === last) return;
  last = sig;
  var frag = document.createDocumentFragment();
  mods.forEach(function (m) { frag.appendChild(row(m)); });
  if (!mods.length) frag.appendChild(el("p", "fb", "No modules installed"));
  listEl.replaceChildren(frag);
}

// Accounts have their own container, redrawn only when they change, so polling never clears a half-typed code.
var acctEl = document.getElementById("accounts"), acctLast = "", acctErr = {};
function acctPost(a, what, data) {
  delete acctErr[a.id];
  api("POST", "/api/accounts/" + a.id + "/" + what, data).then(poll, function (e) { acctErr[a.id] = e.message; acctLast = ""; poll(); });
}
function acctRow(a) {
  var r = el("div", "acct"), top = el("div", "top"), txt = el("div", "txt"), dot = el("span", "dot");
  dot.style.setProperty("--c", "var(" + (a.signedIn ? "--ok" : a.waiting ? "--bad" : "--idle") + ")");
  txt.appendChild(el("div", "name", a.name));
  txt.appendChild(el("div", "head", (a.login ? "signing in…" : a.text) + (a.waiting ? " · " + a.waiting + " waiting" : "")));
  top.appendChild(dot); top.appendChild(txt);
  top.appendChild(a.login ? button("Cancel", false, function () { acctPost(a, "cancel"); }, "")
    : button(a.signedIn ? "Sign in again" : "Sign in", false, function () { acctPost(a, "login"); }, ""));
  r.appendChild(top);
  if (a.login) {
    if (!a.login.url) r.appendChild(el("p", "fb", "Getting the sign-in link…"));
    else {
      var p = el("p"); p.appendChild(anchor("1. Open the sign-in page", a.login.url)); r.appendChild(p);
      if (a.login.code) { r.appendChild(el("p", null, "2. Enter this code there:")); r.appendChild(el("p", "otc", a.login.code)); }
      if (a.login.wantsCode) {
        r.appendChild(el("p", null, "2. Paste the code the page gives you:"));
        var f = el("form"), i = el("input"), b = el("button", null, "Finish");
        i.setAttribute("aria-label", a.name + " sign-in code"); i.setAttribute("autocomplete", "off");
        i.setAttribute("autocapitalize", "off"); i.setAttribute("spellcheck", "false");
        f.addEventListener("submit", function (ev) { ev.preventDefault(); if (i.value.trim()) acctPost(a, "code", { code: i.value }); });
        f.appendChild(i); f.appendChild(b); r.appendChild(f);
      }
    }
  }
  var err = acctErr[a.id] || (!a.login && a.failure);
  if (err) r.appendChild(el("p", "fb bad", err));
  return r;
}
function renderAccounts(as) {
  var sig = JSON.stringify(as);
  if (sig === acctLast) return;
  acctLast = sig;
  var frag = document.createDocumentFragment();
  as.forEach(function (a) { frag.appendChild(acctRow(a)); });
  acctEl.replaceChildren(frag);
}

var timer = null, inflight = false;
function poll() {
  if (inflight) return;
  inflight = true;
  api("GET", "/api/state").then(function (j) {
    mods = j.modules || [];
    offlineEl.style.display = "none";
    resolvePending();
    render(false);
    renderAccounts(j.accounts || []);
  }, function () { offlineEl.style.display = "block"; }).then(function () { inflight = false; });
}
function start() { if (!timer) { poll(); timer = setInterval(poll, 2000); } }
function stop() { clearInterval(timer); timer = null; }
document.addEventListener("visibilitychange", function () { if (document.hidden) stop(); else start(); });
start();
</script>
</body>
</html>
"""#
