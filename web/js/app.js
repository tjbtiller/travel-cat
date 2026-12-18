/* Travel Cat — app.js
 * Vanilla ES2020, no dependencies, no build step.
 * Talks to the router's CGI bridge (/cgi-bin/tc-api). Falls back to demo data
 * only when the bridge is absent on a dev machine (never on travel.cat).
 *
 * State machine mirrors docs/DESIGN.md §2.3: OFFLINE → ASSOCIATED → PORTAL → ONLINE.
 */
'use strict';

/* ---------- config ---------- */
const API = '/cgi-bin/tc-api';
const POLL_MS = 1500;        // foreground status poll (cheap single-jq state endpoint)
const JOIN_POLL_MS = 1000;   // while joining / saving walkthrough: react as soon as reality changes
const WT_PENDING_MS = 90000; // how long a just-finished walkthrough is protected from stale state
const REAL_HOST = location.hostname === 'travel.cat';

const DNS_PROFILES = [
  { id: 'adguard',    label: 'AdGuard',      blurb: 'Blocks ads & trackers',     recommended: true },
  { id: 'cloudflare', label: 'Cloudflare',   blurb: 'Fast, privacy-focused' },
  { id: 'google',     label: 'Google',       blurb: 'Reliable, big network' },
  { id: 'quad9',      label: 'Quad9',        blurb: 'Blocks malware sites' },
  { id: 'router',     label: "Router's own", blurb: 'Whatever the network gives us' },
];

const TIERS = [
  ['simple',   'Simple',   'The everyday essentials'],
  ['basic',    'Basic',    'Adds the status light & updates'],
  ['advanced', 'Advanced', 'LuCI workshop — needs the side switch'],
];

function freshState() {
  return {
    state: 'OFFLINE', uplink_ssid: null, portal_url: null, joining: null,
    dns_profile: 'adguard', dns_degraded: false, uptime: 0, cat: null,
    display_name: null, hostname: null, tier: 'simple', led_night: false,
    family_name: null, walkthrough_done: false, networks: [],
    update: { available: false, count: 0, running: false },
  };
}

/* ---------- app state ---------- */
const S = {
  demo: false,
  loaded: false,
  connLost: false,
  state: freshState(),
};

/* UI-only state (kept apart from the router's truth) */
const U = {
  sheet: null, lastFocus: null, sheetError: '',
  installing: false, installed: false, installReady: false,
  joining: false, pendingJoin: null, pendingUntil: 0, pendingConfirmed: false,
  joinFailed: null, joinRetry: null, joinPosting: false, joinPostAt: 0,
  scanningUntil: 0,
  netSig: '', wtOpen: false, wtStep: 0, wtResume: false, lastWtFocus: null,
  wtDoneAt: 0, wtPosting: false, wtPostAt: 0,
  rebooting: false, rebootAt: 0, uptimeBefore: 0, sawOffline: false,
  autoChecked: false,
  updateSig: '', updateChecking: false, updateChecked: false, updateErr: '',
  updateCheckToken: 0, adminToken: 0, adminWaiting: false, updateStarting: false,
  sawUpdateRunning: false, checkTimer: 0,
};

/* ---------- mock (pre-hardware demo) ---------- */
const MOCK = {
  state: 'ONLINE', uplink_ssid: 'HomeNet', portal_url: 'https://portal.example.com/login', joining: null,
  dns_profile: 'adguard', dns_degraded: false, uptime: 14400,
  cat: 'Mochi', display_name: 'Mochi', hostname: 'mochi',
  tier: 'simple', led_night: false, family_name: null, walkthrough_done: false,
  networks: [
    { ssid: 'HomeNet', bars: 4, locked: true, current: true },
    { ssid: 'Hilton Honors', bars: 3, locked: true },
    { ssid: 'CoffeeShop_Free', bars: 2, locked: false },
    { ssid: 'Airport_WiFi', bars: 1, locked: true },
  ],
  update: { available: false, count: 0, running: false },
};

function mockApi(op, body) {
  const m = MOCK;
  const b = body || {};
  if (op === 'state') return JSON.parse(JSON.stringify(m));
  if (op === 'dns.set') { if (DNS_PROFILES.some((p) => p.id === b.profile)) m.dns_profile = b.profile; }
  else if (op === 'network.join') {
    m.uplink_ssid = b.ssid; m.state = 'ONLINE'; m.joining = null;
    for (const n of m.networks) n.current = n.ssid === b.ssid;
  } else if (op === 'network.forget') {
    m.networks = m.networks.filter((n) => n.ssid !== b.ssid);
    if (m.uplink_ssid === b.ssid) { m.uplink_ssid = null; m.state = 'OFFLINE'; m.joining = null; }
  } else if (op === 'network.scan') {
    const extra = { ssid: 'Cafe_Free', bars: 2, locked: false };
    if (!m.networks.some((n) => n.ssid === extra.ssid)) m.networks.push(extra);
  } else if (op === 'walkthrough.done') m.walkthrough_done = true;
  else if (op === 'rename') m.family_name = b.family_name || null;
  else if (op === 'tier.set') m.tier = b.tier;
  else if (op === 'led.set') m.led_night = !!b.night;
  else if (op === 'admin.request') return { granted: true };
  else if (op === 'update.check') return { ok: true, queued: true };
  else if (op === 'update.install') {
    m.update.running = true; m.update.available = false;
    setTimeout(() => { m.update.running = false; }, 2500);
    return { ok: true, queued: true };
  } else if (op === 'reboot') {
    setTimeout(() => { m.uptime = 1; }, 1500);
  }
  return { ok: true, queued: true };
}

/* ---------- DOM helpers ---------- */
const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));
function setText(node, text) { if (node && node.textContent !== text) node.textContent = text; }
function setHidden(node, hidden) {
  if (!node) return;
  const on = !!hidden;
  if (node.hasAttribute('hidden') !== on) {
    if (on) node.setAttribute('hidden', '');
    else node.removeAttribute('hidden');
  }
}
function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }

function el(tag, attrs, ...kids) {
  const n = document.createElement(tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      if (v == null || v === false) continue;
      if (k === 'class') n.className = v;
      else if (v === true) n.setAttribute(k, '');
      else n.setAttribute(k, String(v));
    }
  }
  for (const kid of kids.flat()) {
    if (kid == null || kid === false) continue;
    n.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
  }
  return n;
}

function icon(id, cls) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('class', cls || 'icon');
  svg.setAttribute('aria-hidden', 'true');
  const use = document.createElementNS('http://www.w3.org/2000/svg', 'use');
  use.setAttribute('href', '#' + id);
  svg.append(use);
  return svg;
}

const isIOS = () => /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const isAndroid = () => /Android/i.test(navigator.userAgent);
const isTouch = () => {
  if (isIOS()) return true;
  try { return window.matchMedia('(pointer: coarse)').matches; } catch (err) { return false; }
};
const isStandalone = () => {
  try {
    if (window.matchMedia('(display-mode: standalone)').matches) return true;
    if (window.matchMedia('(display-mode: fullscreen)').matches) return true;
  } catch (err) { /* older browsers */ }
  return navigator.standalone === true;
};

/* ---------- visual viewport (iOS keyboard + Safari bars) ----------
 * Fixed overlays otherwise follow the *layout* viewport (100vh / inset:0), which stays
 * full-height when the keyboard opens or Safari's bars show, leaving the top of a
 * centered dialog off-screen with no way to scroll to it. Keep overlays pinned to the
 * real visible rectangle and pull the focused field into view when it resizes. */
let vpRule = null;
function viewportRule() {   // a live CSSOM rule in app.css: no inline style attrs, CSP-clean
  if (vpRule) return vpRule;
  try {
    const sheets = Array.from(document.styleSheets);
    const sheet = sheets.find((s) => {
      try { return Array.from(s.cssRules).some((r) => r.selectorText === ':root'); } catch (err) { return false; }
    }) || sheets.find((s) => (s.href || '').includes('app.css')) || sheets[0];
    if (!sheet) return null;
    const idx = sheet.insertRule(':root { --tc-vvh: 100vh; --tc-vvo: 0px; }', sheet.cssRules.length);
    vpRule = sheet.cssRules[idx];
  } catch (err) { vpRule = null; }
  return vpRule;
}
function syncViewport() {
  const vv = window.visualViewport;
  const h = Math.round(vv && vv.height ? vv.height : window.innerHeight);
  const o = Math.round(vv ? vv.offsetTop : 0);
  const rule = viewportRule();
  if (!rule || !rule.style) return;
  rule.style.setProperty('--tc-vvh', `${Math.max(120, h)}px`);
  rule.style.setProperty('--tc-vvo', `${Math.max(0, o)}px`);
}

function ensureActiveVisible() {
  if (!(U.wtOpen || U.sheet)) return;
  const a = document.activeElement;
  if (!a || a === document.body) return;
  if (!a.closest('#walkthrough, #sheet')) return;
  const scroller = a.closest('#sheet') || (a.closest('#walkthrough') ? $('#walkthrough') : null);
  if (!scroller) return;
  const sr = scroller.getBoundingClientRect();
  const ar = a.getBoundingClientRect();
  const pad = 16;
  if (ar.top < sr.top + pad) scroller.scrollTop -= (sr.top + pad - ar.top);
  else if (ar.bottom > sr.bottom - pad) scroller.scrollTop += (ar.bottom - (sr.bottom - pad));
}

/* Soft keyboard: centre a focused field inside its overlay (iOS pans the visual
 * viewport, never the layout viewport, so the field can land under the keyboard). */
function bringActiveIntoView() {
  if (!(U.wtOpen || U.sheet)) return;
  const a = document.activeElement;
  if (!a || !/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName)) return;
  if (!a.closest('#walkthrough, #sheet')) return;
  let smooth = true;
  try { smooth = !window.matchMedia('(prefers-reduced-motion: reduce)').matches; } catch (err) { /* keep smooth */ }
  try {
    a.scrollIntoView({ block: 'center', inline: 'nearest', behavior: smooth ? 'smooth' : 'auto' });
  } catch (err) {
    try { a.scrollIntoView(); } catch (err2) { /* older engines */ }
  }
}

function followActive() {
  ensureActiveVisible();
  bringActiveIntoView();
}

let vvRaf = 0;
let vvSettle = 0;
function onViewportChange() {
  syncViewport();
  cancelAnimationFrame(vvRaf);
  vvRaf = requestAnimationFrame(followActive);
  clearTimeout(vvSettle);
  vvSettle = setTimeout(followActive, 360); // after the iOS keyboard animation settles
}

/* ---------- durable onboarding state (walkthrough done / join follow-through) ---------- */
let serverWtDone = false;

function wtPending() {
  if (!U.wtDoneAt) return false;
  if (Date.now() - U.wtDoneAt > WT_PENDING_MS) {
    U.wtDoneAt = 0;
    try { localStorage.removeItem('tc-wt-pending'); } catch (err) { /* private mode */ }
    return false;
  }
  return true;
}

function loadWtPending() {
  try {
    const v = Number(localStorage.getItem('tc-wt-pending') || 0);
    if (v && Date.now() - v < WT_PENDING_MS) U.wtDoneAt = v;
    else if (v) localStorage.removeItem('tc-wt-pending');
  } catch (err) { /* storage unavailable */ }
  if (U.wtDoneAt) S.state.walkthrough_done = true; // never flash setup while a finished save is confirming
}

function markWtDoneLocal() {
  sessionStorage.removeItem('tc-wt-dismissed');
  U.wtDoneAt = Date.now();
  U.wtPostAt = 0;
  try { localStorage.setItem('tc-wt-pending', String(U.wtDoneAt)); } catch (err) { /* private mode */ }
  S.state.walkthrough_done = true;
}

async function sendWalkthroughDone() {
  if (U.wtPosting) return;
  U.wtPosting = true;
  U.wtPostAt = Date.now();
  try {
    await api('walkthrough.done', {});
  } catch (err) {
    // keep local completion + retry from tick; never bounce back to setup mid-save
  } finally {
    U.wtPosting = false;
  }
}

async function flushJoinRetry() {
  if (!U.joinRetry || U.joinPosting) return;
  U.joinPosting = true;
  U.joinPostAt = Date.now();
  try {
    await api('network.join', U.joinRetry.body);
    U.joinRetry = null;
  } catch (err) {
    if (err && (err.offline || err.code === 'offline')) return; // keep retrying while the AP is out
    U.joinRetry = null;
    if (U.pendingJoin) {
      U.joinFailed = U.pendingJoin;
      U.pendingJoin = null;
      U.pendingConfirmed = false;
      toast(`Couldn’t start “${U.joinFailed}” — try again.`, 2800);
    }
  } finally {
    U.joinPosting = false;
  }
}

/* ---------- API bridge ---------- */
function enterDemo() {
  if (S.demo) return;
  S.demo = true;
  setHidden($('#demo-chip'), false);
  toast('No router here — showing demo data.', 3200);
}

async function api(op, body) {
  if (S.demo) return mockApi(op, body);
  const opts = op === 'state'
    ? { method: 'GET', cache: 'no-store' }
    : { method: 'POST', cache: 'no-store', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) };
  let res, text;
  try {
    res = await fetch(`${API}?op=${encodeURIComponent(op)}`, opts);
    text = await res.text();
  } catch (err) {
    if (!S.loaded && location.protocol === 'file:') { enterDemo(); return mockApi(op, body); }
    const e = new Error('offline'); e.offline = true; throw e;
  }
  let data = null;
  try { data = JSON.parse(text); } catch (err) { data = null; }
  if (!data) {
    if (op === 'state' && !S.loaded && !REAL_HOST) { enterDemo(); return mockApi('state'); }
    const e = new Error('unreachable'); e.offline = true; throw e;
  }
  if (data.error) {
    const e = new Error(data.error); e.code = data.error; e.data = data; throw e;
  }
  return data;
}

function applyState(st) {
  const incoming = { ...st };
  const serverDone = incoming.walkthrough_done === true;
  serverWtDone = serverDone;
  if (serverDone) {
    if (U.wtDoneAt) {
      U.wtDoneAt = 0;
      try { localStorage.removeItem('tc-wt-pending'); } catch (err) { /* private mode */ }
    }
  } else if (wtPending()) {
    // The save is queued/confirming: keep the local completion, never bounce back to setup.
    incoming.walkthrough_done = true;
  }
  S.state = { ...S.state, ...incoming };
  S.loaded = true;
  S.connLost = false;

  // joins: prefer the engine's joining/uplink truth; keep the local target until it resolves
  const serverJoining = typeof incoming.joining === 'string' && incoming.joining ? incoming.joining : null;
  S.state.joining = serverJoining;
  if (serverJoining) {
    U.pendingJoin = serverJoining;
    U.pendingUntil = Date.now() + 60000;
    U.pendingConfirmed = true;
    U.joinFailed = null;
  } else if (U.pendingJoin) {
    const connected = (S.state.state === 'ONLINE' || S.state.state === 'PORTAL') && S.state.uplink_ssid === U.pendingJoin;
    if (connected) {
      U.pendingJoin = null; U.pendingConfirmed = false; U.joinFailed = null; U.joinRetry = null;
    } else if (U.pendingConfirmed || Date.now() > U.pendingUntil) {
      U.joinFailed = U.pendingJoin;
      U.pendingJoin = null; U.pendingConfirmed = false; U.joinRetry = null;
      toast(`Couldn’t connect to “${U.joinFailed}” yet — check the password and try again.`, 3200);
    }
  }

  if (U.rebooting) {
    const elapsed = Date.now() - U.rebootAt;
    const reset = typeof incoming.uptime === 'number' && incoming.uptime < (U.uptimeBefore || 0);
    if ((U.sawOffline && elapsed > 2500) || (reset && elapsed > 1500) || elapsed > 45000) {
      U.rebooting = false;
      toast('Mochi is back.', 2200);
    }
  }
  if (U.scanningUntil && Date.now() > U.scanningUntil) U.scanningUntil = 0;
}

/* ---------- polling ---------- */
let pollTimer = 0;
let ticking = false;
function pollDelay() {
  return (U.pendingJoin || U.joinRetry || U.wtDoneAt || S.state.joining) ? JOIN_POLL_MS : POLL_MS;
}
function schedulePoll(ms) {
  clearTimeout(pollTimer);
  pollTimer = setTimeout(tick, ms == null ? pollDelay() : ms);
}

async function tick() {
  if (ticking) return;
  if (document.hidden) { schedulePoll(); return; }
  ticking = true;
  try {
    const st = await api('state');
    const wasLost = S.connLost;
    applyState(st);
    if (wasLost && !U.rebooting) toast('Back in touch with Mochi.', 1800);
    // retry a lost/queued completion write until the engine confirms it
    if (!serverWtDone && wtPending() && !U.wtPosting && Date.now() - U.wtPostAt > 1200) sendWalkthroughDone();
    // retry a join POST lost to the AP drop (idempotent on the engine)
    if (U.joinRetry && !U.joinPosting && Date.now() - U.joinPostAt > 1200) flushJoinRetry();
    if (S.state.state === 'ONLINE' && !U.autoChecked) {
      // DESIGN §4.1: release check on PWA open, cached; never auto-installs.
      U.autoChecked = true;
      api('update.check', {}).catch(() => {});
    }
    render();
    maybeOpenWalkthrough();
  } catch (err) {
    if (err && err.offline) {
      S.connLost = true;
      U.sawOffline = true;
      render();
    }
  } finally {
    ticking = false;
    schedulePoll();
  }
}

/* ---------- toast ---------- */
let toastTimer = 0;
function toast(msg, ms) {
  const t = $('#toast');
  setText(t, msg);
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.hidden = true; }, ms || 2600);
}

/* ---------- rendering ---------- */
function tierLabel(tier) {
  const t = TIERS.find((x) => x[0] === tier);
  return t ? t[1] : 'Simple';
}
function dnsLabel(id) {
  const p = DNS_PROFILES.find((x) => x.id === id);
  return p ? p.label : 'AdGuard';
}

function render() {
  const st = S.state;
  renderStatus(st);
  renderHome(st);
  renderNetworks(st);
  renderDns(st);
  renderSettings(st);
  renderInstall();
  renderUpdateBanner(st);
  renderConn();
  renderUpdateSheet();
}

function renderStatus(st) {
  const card = $('#status-card');
  const pill = $('#status-pill');
  const action = $('#status-action');
  const recheck = $('#portal-recheck');
  const actions = $('#status-actions');
  let cls = 'pill pill-offline', pillText = 'Starting…', tone = 'loading';
  let mascot = 'cat-offline', title = 'Waking up…', sub = 'Talking to your cat…';

  if (!S.loaded && !S.demo && !S.connLost && !U.rebooting) {
    // loading defaults
  } else if (U.rebooting) {
    tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'Restarting…'; mascot = 'cat-associated';
    title = 'Back in a moment'; sub = 'Mochi is restarting — this usually takes about 30 seconds.';
  } else if (S.connLost) {
    tone = 'offline'; cls = 'pill pill-offline'; pillText = 'Reconnecting…'; mascot = 'cat-offline';
    title = "Can't reach Mochi"; sub = 'Checking again automatically — hang tight.';
  } else {
    const joinTarget = st.joining || U.pendingJoin || null;
    const joinedNow = joinTarget && (st.state === 'ONLINE' || st.state === 'PORTAL') && st.uplink_ssid === joinTarget;
    if (joinTarget && !joinedNow) {
      tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'Connecting…'; mascot = 'cat-associated';
      title = 'Connecting…'; sub = `Trying “${joinTarget}” — the cat is getting the internet ready.`;
    } else if (st.state === 'ONLINE') {
      tone = 'online'; cls = 'pill pill-online'; pillText = 'Online'; mascot = 'cat-happy'; title = 'Online';
      const who = st.family_name ? `the ${st.family_name}` : 'everyone here';
      sub = st.uplink_ssid ? `Sharing “${st.uplink_ssid}” with ${who}.` : 'Connected and sharing the internet.';
    } else if (st.state === 'PORTAL') {
      tone = 'portal'; cls = 'pill pill-portal'; pillText = 'Sign in needed'; mascot = 'cat-portal';
      title = 'Almost there'; sub = 'This network wants a quick sign-in.';
    } else if (st.state === 'ASSOCIATED') {
      tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'No internet yet'; mascot = 'cat-associated';
      title = 'Connected, but quiet'; sub = `Joined “${st.uplink_ssid || 'a network'}” — waiting for the internet.`;
    } else if (U.joinFailed) {
      tone = 'offline'; cls = 'pill pill-offline'; pillText = 'No network'; mascot = 'cat-portal';
      title = 'Couldn’t connect yet'; sub = `Check the password for “${U.joinFailed}” and try again.`;
    } else {
      tone = 'offline'; cls = 'pill pill-offline'; pillText = 'No network'; mascot = 'cat-offline';
      title = 'Not connected'; sub = 'Pick a network to get Mochi online.';
    }
  }

  if (pill.className !== cls) pill.className = cls;
  setText($('#pill-text'), pillText);
  const use = $('#mascot-use');
  const href = `#${mascot}`;
  if (use.getAttribute('href') !== href) use.setAttribute('href', href);
  if (card.dataset.state !== tone) card.dataset.state = tone;
  setText($('#status-title'), title);
  setText($('#status-sub'), sub);

  const ready = S.loaded && !U.rebooting && !S.connLost;
  const joinTarget = st.joining || U.pendingJoin || null;
  const joining = !!joinTarget && !((st.state === 'ONLINE' || st.state === 'PORTAL') && st.uplink_ssid === joinTarget);
  const isPortal = ready && !joining && st.state === 'PORTAL';
  const isOffline = ready && !joining && st.state === 'OFFLINE';
  setHidden(action, !(isPortal || isOffline));
  if (isPortal) {
    setText(action, 'Finish sign-in');
    action.dataset.act = 'portal';
  } else if (isOffline) {
    setText(action, U.joinFailed ? 'Try again' : 'Pick a network');
    action.dataset.act = 'networks';
  }
  setHidden(recheck, !isPortal);
  setHidden(actions, action.hidden && recheck.hidden);

  const joinNote = $('#join-note');
  const pending = joining && !U.rebooting && !S.connLost;
  setHidden(joinNote, !pending);
  if (pending) setText(joinNote, `Still trying “${joinTarget}” — hang tight, this can take a few seconds…`);
}

function renderHome(st) {
  setText($('#unit-name'), st.display_name || 'Travel Cat');
  setText($('#unit-fineprint'), `${st.display_name || 'Travel Cat'} · travel.cat`);
  const joining = st.joining || U.pendingJoin;
  setText($('#row-net-value'), joinRowValue(joining, st.uplink_ssid));
  setText($('#row-set-value'), tierLabel(st.tier));
}
function joinRowValue(joining, uplink) {
  if (joining && uplink !== joining) return 'Connecting…';
  return uplink || 'None';
}

function renderUpdateBanner(st) {
  const upd = st.update || {};
  const b = $('#update-banner');
  const show = !!(upd.available || upd.running);
  setHidden(b, !show);
  if (!show) return;
  if (upd.running) {
    setText($('#update-banner-title'), 'Updating Mochi…');
    setText($('#update-banner-sub'), 'Tap to watch — keep it plugged in');
  } else {
    const n = Number(upd.count) || 0;
    setText($('#update-banner-title'), 'Update available');
    setText($('#update-banner-sub'), n ? `${n} package${n === 1 ? '' : 's'} ready — tap to review` : 'Tap to review');
  }
}

function renderConn() {
  const b = $('#conn-banner');
  const show = S.connLost || U.rebooting;
  setHidden(b, !show);
  if (show) {
    setText(b, U.rebooting
      ? (S.connLost ? 'Mochi is restarting — back in about 30 seconds…' : 'Restarting Mochi — back in about 30 seconds…')
      : 'Mochi went quiet — trying again…');
  }
}

/* ---------- networks ---------- */
function renderNetworks(st) {
  const nets = Array.isArray(st.networks) ? st.networks : [];
  const scanning = U.scanningUntil > Date.now();
  const rescan = $('#btn-rescan');
  setText(rescan, scanning ? 'Scanning…' : 'Scan again');
  rescan.disabled = scanning;
  setHidden($('#net-list'), nets.length === 0);
  setHidden($('#net-empty'), nets.length > 0);
  if (nets.length === 0) {
    setText($('#net-empty-text'), scanning ? 'Looking for networks around you…' : 'No networks in range yet. Tap Scan again in a moment.');
  }
  const status = $('#net-status');
  const joiningNow = S.state.joining || U.pendingJoin || null;
  const showStatus = !!joiningNow && !((st.state === 'ONLINE' || st.state === 'PORTAL') && st.uplink_ssid === joiningNow);
  setHidden(status, !showStatus);
  if (showStatus) setText(status, `Connecting to “${joiningNow}”…`);

  const sig = JSON.stringify(nets.map((n) => [n.ssid, n.bars, n.locked, n.current])) + (showStatus ? joiningNow : '');
  if (U.netSig === sig) return;
  U.netSig = sig;
  const list = $('#net-list');
  list.replaceChildren();
  for (let i = 0; i < nets.length; i++) {
    const n = nets[i];
    const frag = $('#tpl-net-row').content.cloneNode(true);
    const row = frag.querySelector('button');
    const bars = Number(n.bars) || 1;
    row.dataset.idx = String(i);
    row.querySelector('.bars').dataset.bars = String(Math.max(1, Math.min(4, bars)));
    setText(row.querySelector('.net-name'), String(n.ssid == null ? '' : n.ssid));
    setHidden(row.querySelector('.lock'), !n.locked);
    setHidden(row.querySelector('.current-tag'), !n.current);
    setHidden(row.querySelector('.chev'), !!n.current);
    row.classList.toggle('current', !!n.current);
    row.setAttribute('aria-label', `${n.ssid}, ${bars} of 4 bars, ${n.locked ? 'password protected' : 'open'}${n.current ? ', connected' : ''}`);
    if (n.current) row.setAttribute('aria-current', 'true');
    list.append(frag);
  }
}

async function rescan() {
  if (U.scanningUntil > Date.now()) return;
  U.scanningUntil = Date.now() + 6000;
  renderNetworks(S.state);
  try {
    await api('network.scan', {});
  } catch (err) {
    U.scanningUntil = 0;
    renderNetworks(S.state);
    toast(err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t scan — try again in a moment.');
    return;
  }
  setTimeout(() => {
    U.scanningUntil = 0;
    renderNetworks(S.state);
    tick();
  }, 6000);
}

function validatePsk(psk) {
  if (psk.length < 8 || psk.length > 63) return 'Wi-Fi passwords are 8–63 characters.';
  if (/[\x00-\x1f\x7f]/.test(psk)) return 'That password has a character Wi-Fi can’t use.';
  return '';
}

async function joinNetwork(n) {
  if (n.current) { go('#home'); return; }
  if (n.locked) { openPskSheet(n); return; }
  await startJoin(n.ssid, '');
}

async function startJoin(ssid, psk) {
  if (U.joining) return;
  U.joining = true;
  U.pendingJoin = ssid;
  U.pendingConfirmed = false;
  U.joinFailed = null;
  U.joinRetry = null;
  U.pendingUntil = Date.now() + 60000;
  renderNetworks(S.state);
  const payload = psk ? { ssid, psk } : { ssid };
  try {
    await api('network.join', payload);
    U.joining = false;
    closeSheet();
    toast(`Connecting to “${ssid}”…`, 2200);
    go('#home');
    tick();
    schedulePoll(250);
  } catch (err) {
    U.joining = false;
    if (err && (err.offline || err.code === 'offline')) {
      // the AP dropped with the channel change: hold the user's place and retry the idempotent POST
      U.joinRetry = { body: payload };
      U.joinPostAt = 0;
      closeSheet();
      toast('Mochi is changing channels — holding your place…', 2600);
      go('#home');
      tick();
      schedulePoll(250);
      return;
    }
    U.pendingJoin = null;
    renderNetworks(S.state);
    const msg = err.code === 'admin' ? 'The unlock expired — try again.'
      : 'Couldn’t start that connection — try again.';
    if (U.sheet) setSheetError(msg); else toast(msg);
  }
}

function openPskSheet(n) {
  const input = el('input', {
    class: 'input', id: 'psk-input', type: 'password', maxlength: '63',
    autocomplete: 'off', autocapitalize: 'none', autocorrect: 'off', spellcheck: 'false',
    enterkeyhint: 'go', placeholder: 'Password', 'aria-describedby': 'psk-error',
  });
  const showBtn = el('button', { class: 'link-btn', type: 'button', 'aria-label': 'Show password' }, 'Show');
  showBtn.addEventListener('click', () => {
    const show = input.type === 'password';
    input.type = show ? 'text' : 'password';
    showBtn.textContent = show ? 'Hide' : 'Show';
    showBtn.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
    input.focus();
  });
  const err = el('p', { class: 'field-error', id: 'psk-error', role: 'alert', hidden: true });
  const form = el('form', { class: 'sheet-form', novalidate: true },
    el('label', { class: 'field-label', for: 'psk-input' }, 'Password'),
    el('div', { class: 'field-row' }, input, showBtn),
    err);
  const submit = async () => {
    const msg = validatePsk(input.value);
    if (msg) { setText(err, msg); setHidden(err, false); input.focus(); return; }
    setText(err, '');
    setHidden(err, true);
    await startJoin(n.ssid, input.value);
  };
  form.addEventListener('submit', (e) => { e.preventDefault(); submit(); });
  openSheet({
    type: 'psk',
    title: `Join “${n.ssid}”`,
    body: [
      el('p', { class: 'sheet-text' }, 'This network needs a password. Mochi keeps it on the router only — never online.'),
      form,
    ],
    actions: [
      { label: 'Join network', kind: 'primary', onClick: submit },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
    focus: input,
  });
}

/* ---------- DNS ---------- */
function buildDnsList(container) {
  for (const p of DNS_PROFILES) {
    const input = el('input', { type: 'radio', name: 'dns-' + container.id, value: p.id });
    const label = el('label', { class: 'row choice' },
      input,
      el('span', { class: 'choice-text' },
        el('span', { class: 'row-label' }, p.label, p.recommended ? el('span', { class: 'tag' }, 'Default') : null),
        el('span', { class: 'row-sub2' }, p.blurb)));
    input.addEventListener('change', () => { if (input.checked) pickDns(p.id); });
    container.append(label);
  }
}

function syncChoices(container, name, value) {
  for (const label of $$('label.choice', container)) {
    const input = label.querySelector('input');
    if (!input || input.name !== name) continue;
    const on = input.value === value;
    if (input.checked !== on) input.checked = on;
    label.classList.toggle('selected', on);
  }
}

function renderDns(st) {
  const profile = DNS_PROFILES.some((p) => p.id === st.dns_profile) ? st.dns_profile : 'adguard';
  for (const id of ['dns-list', 'wt-dns-list']) {
    const box = document.getElementById(id);
    if (!box) continue;
    if (!box.children.length) buildDnsList(box);
    syncChoices(box, 'dns-' + id, profile);
  }
  const label = dnsLabel(profile);
  setText($('#row-dns-value'), label);
  setText($('#row-settings-dns-value'), label);
  setHidden($('#dns-degraded'), !st.dns_degraded);
}

async function pickDns(profile) {
  if (profile === S.state.dns_profile) return;
  const prev = S.state.dns_profile;
  S.state.dns_profile = profile;
  renderDns(S.state);
  try {
    await api('dns.set', { profile });
    toast(`${dnsLabel(profile)} is now your internet helper.`, 2000);
  } catch (err) {
    S.state.dns_profile = prev;
    renderDns(S.state);
    toast(err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t save that — try again.');
  }
}

/* ---------- settings ---------- */
function buildTierList() {
  const box = $('#tier-list');
  for (const [id, label, blurb] of TIERS) {
    const input = el('input', { type: 'radio', name: 'tier', value: id });
    const lab = el('label', { class: 'row choice' },
      input,
      el('span', { class: 'choice-text' },
        el('span', { class: 'row-label' }, label),
        el('span', { class: 'row-sub2' }, blurb)));
    input.addEventListener('change', () => { if (input.checked) setTier(id); });
    box.append(lab);
  }
}

function renderSettings(st) {
  if (!$('#tier-list').children.length) buildTierList();
  const tier = TIERS.some((t) => t[0] === st.tier) ? st.tier : 'simple';
  syncChoices($('#tier-list'), 'tier', tier);
  setText($('#row-set-value'), tierLabel(tier));
  setHidden($('#settings-basic'), tier === 'simple');
  setHidden($('#settings-advanced'), tier !== 'advanced');

  const night = !!st.led_night;
  const led = $('#row-led');
  if (led.getAttribute('aria-checked') !== String(night)) led.setAttribute('aria-checked', String(night));
  led.classList.toggle('on', night);
  setText($('#led-state'), night ? 'Night (off)' : 'On');

  const upd = st.update || {};
  const updText = upd.running ? 'Updating…'
    : upd.available ? (Number(upd.count) ? `${Number(upd.count)} ready` : 'Update available')
    : 'Check for updates';
  setText($('#update-state'), updText);

  const ssid = st.uplink_ssid;
  setHidden($('#row-forget'), !ssid);
  if (ssid) setText($('#forget-ssid'), `“${ssid}”`);
}

async function setTier(tier) {
  if (tier === S.state.tier) return;
  if (tier === 'advanced' && !S.demo) { openAdminTierSheet(tier); return; }
  const prev = S.state.tier;
  S.state.tier = tier;
  renderSettings(S.state);
  try {
    await api('tier.set', { tier });
    toast(`${tierLabel(tier)} mode is on.`, 2000);
  } catch (err) {
    S.state.tier = prev;
    renderSettings(S.state);
    toast(err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t change that — try again.');
  }
}

function startAdminWait(onGranted, onTimeout) {
  const token = ++U.adminToken;
  const until = Date.now() + 60000;
  (async () => {
    while (token === U.adminToken && Date.now() < until) {
      let r = null;
      try { r = await api('admin.request', {}); } catch (err) { await sleep(1200); continue; }
      if (token !== U.adminToken) return;
      if (r && r.granted) { onGranted(); return; }
      await sleep(1200);
    }
    if (token === U.adminToken) onTimeout();
  })();
}

function openAdminTierSheet(tier) {
  renderSettings(S.state); // radio snaps back until the switch unlocks
  openSheet({
    type: 'admin',
    title: 'Unlock Advanced',
    body: [
      el('p', { class: 'sheet-text' }, 'Flip the switch on the side of Mochi. It unlocks Advanced for 60 seconds — you can always switch back.'),
      el('p', { class: 'sheet-status', id: 'admin-wait' }, 'Waiting for the switch…'),
    ],
    actions: [{ label: 'Cancel', kind: 'ghost', onClick: closeSheet }],
  });
  startAdminWait(async () => {
    if (!U.sheet || U.sheet.type !== 'admin') return;
    closeSheet();
    const prev = S.state.tier;
    S.state.tier = tier;
    renderSettings(S.state);
    try {
      await api('tier.set', { tier });
      toast('Advanced unlocked.', 2200);
    } catch (err) {
      S.state.tier = prev;
      renderSettings(S.state);
      toast(err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t switch — try again.');
    }
  }, () => {
    if (U.sheet && U.sheet.type === 'admin') setText($('#admin-wait'), 'Didn’t feel the switch. Close this and try again when you’re ready.');
  });
}

async function toggleLed() {
  const night = !S.state.led_night;
  S.state.led_night = night;
  renderSettings(S.state);
  try {
    await api('led.set', { night });
    toast(night ? 'Status light off for the night.' : 'Status light on.', 1800);
  } catch (err) {
    S.state.led_night = !night;
    renderSettings(S.state);
    toast('Couldn’t change the light — try again.');
  }
}

/* ---------- update flow ---------- */
function openUpdateSheet() {
  if (U.sheet && U.sheet.type === 'update') return;
  U.updateSig = '';
  U.sawUpdateRunning = !!(S.state.update && S.state.update.running);
  U.updateChecking = false; U.updateChecked = false; U.updateErr = '';
  U.updateStarting = false; U.adminWaiting = false;
  openSheet({
    type: 'update',
    title: 'Software update',
    body: [el('div', { id: 'update-body', class: 'sheet-stack' })],
    actions: [],
  });
  renderUpdateSheet();
}

async function checkUpdates() {
  const token = ++U.updateCheckToken;
  U.updateChecking = true; U.updateChecked = false; U.updateErr = ''; U.updateSig = '';
  renderUpdateSheet();
  try {
    await api('update.check', {});
  } catch (err) {
    if (token !== U.updateCheckToken) return;
    U.updateChecking = false;
    U.updateErr = err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t ask for updates — try again.';
    U.updateSig = '';
    renderUpdateSheet();
    return;
  }
  if (S.demo) {
    await sleep(700);
    if (token !== U.updateCheckToken) return;
    U.updateChecking = false; U.updateChecked = true; U.updateSig = '';
    renderUpdateSheet();
    return;
  }
  const until = Date.now() + 13000;
  while (token === U.updateCheckToken && Date.now() < until) {
    await sleep(1500);
    if (token !== U.updateCheckToken) return;
    try { applyState(await api('state')); } catch (err) { /* router busy; keep waiting */ }
    if (S.state.update && (S.state.update.available || S.state.update.running)) break;
    render();
  }
  if (token !== U.updateCheckToken) return;
  U.updateChecking = false; U.updateChecked = true; U.updateSig = '';
  render();
  renderUpdateSheet();
}

async function startInstallUpdate() {
  if (U.adminWaiting) return;
  U.sheetError = '';
  U.adminWaiting = true; U.updateSig = '';
  renderUpdateSheet();
  const token = U.adminToken;
  const until = Date.now() + 60000;
  while (token === U.adminToken && Date.now() < until) {
    let r = null;
    try {
      r = await api('admin.request', {});
    } catch (err) {
      if (token !== U.adminToken) return;
      U.adminWaiting = false;
      U.sheetError = err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t unlock the update.';
      U.updateSig = '';
      renderUpdateSheet();
      return;
    }
    if (token !== U.adminToken) return;
    if (r && r.granted) {
      U.adminWaiting = false; U.updateStarting = true; U.updateSig = '';
      renderUpdateSheet();
      try {
        await api('update.install', {});
        toast('Update started.', 2000);
        tick();
        setTimeout(() => {
          if (U.updateStarting && !(S.state.update && S.state.update.running)) {
            U.updateStarting = false;
            U.sheetError = 'The update didn’t start — tap Update now to try again.';
            U.updateSig = '';
            renderUpdateSheet();
          }
        }, 20000);
      } catch (err) {
        U.updateStarting = false;
        U.sheetError = err.code === 'admin' ? 'The unlock timed out — tap Update now again.'
          : err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t start the update — try again.';
        U.updateSig = '';
        renderUpdateSheet();
      }
      return;
    }
    await sleep(1200);
  }
  if (token !== U.adminToken) return;
  U.adminWaiting = false;
  U.sheetError = 'The switch unlock timed out. Tap Update now when you’re ready.';
  U.updateSig = '';
  renderUpdateSheet();
}

function renderUpdateSheet() {
  if (!U.sheet || U.sheet.type !== 'update') return;
  const st = S.state;
  const upd = st.update || {};
  if (upd.running) { U.sawUpdateRunning = true; U.updateStarting = false; }
  const sig = JSON.stringify([upd.available, upd.count, upd.running, U.updateChecking, U.updateChecked, U.updateErr, U.adminWaiting, U.updateStarting, U.sawUpdateRunning, U.sheetError, S.connLost]);
  if (U.updateSig === sig) return;
  U.updateSig = sig;
  const body = $('#update-body');
  const actionsEl = $('#sheet-actions');
  if (!body || !actionsEl) return;
  setHidden($('#sheet-error'), !U.sheetError);
  if (U.sheetError) setText($('#sheet-error'), U.sheetError);
  const setTitle = (t) => setText($('#sheet-title'), t);
  const act = (label, kind, fn) => {
    const kindClass = kind === 'primary' ? 'btn-primary' : kind === 'danger' ? 'btn-danger' : kind === 'ghost' ? 'btn-ghost' : '';
    const b = el('button', { type: 'button', class: `btn ${kindClass}`.trim() }, label);
    b.addEventListener('click', fn);
    actionsEl.append(b);
  };
  body.replaceChildren();
  actionsEl.replaceChildren();
  const spinner = () => el('div', { class: 'spinner', 'aria-hidden': 'true' });

  if (upd.running) {
    setTitle('Updating Mochi…');
    body.append(spinner(), el('p', { class: 'sheet-text' }, 'Keep Mochi plugged in. It restarts itself when it’s done — about a minute. Your networks and settings stay.'));
    act('Close', 'ghost', closeSheet);
  } else if (U.sawUpdateRunning && !upd.running && !S.connLost) {
    setTitle(upd.available ? 'Mochi is back' : 'All done!');
    body.append(el('p', { class: 'sheet-text' }, upd.available
      ? 'Mochi restarted. It still offers an update — tap Check again to refresh.'
      : 'Mochi is updated and back online.'));
    if (upd.available) act('Check again', 'plain', () => { checkUpdates(); });
    act(upd.available ? 'Close' : 'Done', upd.available ? 'ghost' : 'primary', closeSheet);
  } else if (U.adminWaiting) {
    setTitle('One quick switch');
    body.append(
      el('p', { class: 'sheet-text' }, 'Flip the switch on the side of Mochi to allow the update. This unlocks it for 60 seconds.'),
      el('p', { class: 'sheet-status' }, 'Waiting for the side switch…'));
    act('Cancel', 'ghost', () => {
      U.adminWaiting = false;
      U.adminToken++;
      U.updateSig = '';
      renderUpdateSheet();
    });
  } else if (U.updateStarting) {
    setTitle('Starting the update…');
    body.append(spinner(), el('p', { class: 'sheet-text' }, 'Mochi is getting ready to install the updates. Keep it plugged in.'));
    act('Close', 'ghost', closeSheet);
  } else if (upd.available) {
    const n = Number(upd.count) || 0;
    setTitle('Update ready');
    body.append(
      el('p', { class: 'sheet-text' }, n ? `${n} package update${n === 1 ? '' : 's'} ${n === 1 ? 'is' : 'are'} ready.` : 'A package update is ready.'),
      el('p', { class: 'sheet-text' }, 'It takes about a minute and Mochi restarts itself when it’s done. Your Wi-Fi networks and settings stay put. Nothing ever installs on its own — only when you tap.'));
    act('Update now', 'primary', startInstallUpdate);
    act('Not now', 'ghost', closeSheet);
  } else if (U.updateChecking) {
    setTitle('Checking for updates…');
    body.append(spinner(), el('p', { class: 'sheet-text' }, 'Asking OpenWrt what’s new.'));
    act('Close', 'ghost', closeSheet);
  } else if (U.updateErr) {
    setTitle('Couldn’t check');
    body.append(el('p', { class: 'sheet-text' }, U.updateErr));
    act('Try again', 'primary', () => { U.sheetError = ''; checkUpdates(); });
    act('Close', 'ghost', closeSheet);
  } else if (U.updateChecked) {
    setTitle('No updates waiting');
    body.append(el('p', { class: 'sheet-text' }, 'Nothing new to install right now. Check again whenever you like.'));
    act('Check again', 'plain', () => { U.sheetError = ''; checkUpdates(); });
    act('Close', 'ghost', closeSheet);
  } else {
    setTitle('Software update');
    body.append(el('p', { class: 'sheet-text' }, 'Check whether OpenWrt has new packages for Mochi. Nothing installs until you tap.'));
    act('Check now', 'primary', () => { U.sheetError = ''; checkUpdates(); });
    act('Close', 'ghost', closeSheet);
  }
}

/* ---------- reboot / forget ---------- */
function openRebootSheet() {
  openSheet({
    type: 'reboot',
    title: 'Restart Mochi?',
    body: [el('p', { class: 'sheet-text' }, 'Everything pauses for about 30 seconds, then Mochi comes back on its own. Your networks and settings stay put.')],
    actions: [
      { label: 'Restart now', kind: 'primary', onClick: async () => {
        closeSheet();
        U.uptimeBefore = Number(S.state.uptime) || 0;
        U.rebootAt = Date.now();
        U.rebooting = true;
        U.sawOffline = false;
        go('#home');
        render();
        try {
          await api('reboot', {});
        } catch (err) {
          U.rebooting = false;
          render();
          toast('Couldn’t restart Mochi — try again.');
        }
      } },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

function openForgetSheet(ssid) {
  openSheet({
    type: 'forget',
    title: `Forget “${ssid}”?`,
    body: [el('p', { class: 'sheet-text' }, 'Mochi will stop joining this network automatically. You can pick it again any time — you’ll just need the password.')],
    actions: [
      { label: 'Forget network', kind: 'danger', onClick: async () => {
        try {
          await api('network.forget', { ssid });
          closeSheet();
          toast(`Forgot “${ssid}”.`, 2200);
          tick();
        } catch (err) {
          setSheetError(err.code === 'offline' ? 'Can’t reach Mochi right now.' : 'Couldn’t forget that network — try again.');
        }
      } },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

/* ---------- install as app ---------- */
let deferredPrompt = null;

function installHow(compact) {
  const wrap = el('div', { class: 'install-how' });
  if (isStandalone()) {
    wrap.append(el('p', { class: 'install-note' }, 'Mochi is already on your home screen.'));
    return wrap;
  }
  if (isIOS()) {
    wrap.append(el('ol', { class: 'steps' },
      el('li', null, 'Tap the ', el('b', null, 'Share'), ' button ', icon('ic-share', 'icon inline-icon'), ' in your browser toolbar.'),
      el('li', null, 'Scroll down and tap ', el('b', null, 'Add to Home Screen'), '.'),
      el('li', null, 'Tap ', el('b', null, 'Add'), ' — Mochi’s face appears on your home screen.')));
    if (!compact) wrap.append(el('p', { class: 'install-note' }, 'Works right now over your own Wi-Fi — no app store needed.'));
    return wrap;
  }
  if (isAndroid()) {
    wrap.append(el('ol', { class: 'steps' },
      el('li', null, 'Open your browser menu ', el('b', null, '⋮'), '.'),
      el('li', null, 'Tap ', el('b', null, 'Add to Home screen'), '.'),
      el('li', null, 'Confirm ', el('b', null, 'Add'), ' — Mochi’s face appears on your home screen.')));
    if (!compact) {
      wrap.append(el('p', { class: 'install-note' }, window.isSecureContext
        ? 'For one-tap install from the browser, open this page on a secure (https) address.'
        : 'One-tap app install needs a secure (https) address. The home-screen shortcut works today.'));
    }
    return wrap;
  }
  wrap.append(el('p', { class: 'install-note' }, window.isSecureContext
    ? 'Use the install icon in your browser’s address bar, or the browser menu → Install.'
    : 'Browsers only offer one-tap app install on secure (https) addresses. Today: browser menu → Cast, save and share → Create shortcut… to pin Mochi on your desktop.'));
  if (!compact) {
    wrap.append(el('p', { class: 'install-note muted' }, 'On iPhone, open this page in Safari and tap Share → Add to Home Screen — that works right now.'));
  }
  return wrap;
}

function renderInstall() {
  const installed = isStandalone() || U.installed;
  setHidden($('#row-install'), installed);
  setText($('#install-sub'), U.installReady ? 'One tap — right here'
    : isIOS() ? 'Share → Add to Home Screen'
    : window.isSecureContext ? 'Install from your browser' : 'Add to Home Screen');
  if (U.wtOpen) renderWtDone();
}

function renderWtDone() {
  const copy = $('#wt-done-copy');
  if (!copy || !U.wtOpen) return;
  const standalone = isStandalone() || U.installed;
  const fam = S.state.family_name ? `, ${S.state.family_name}` : '';
  setText(copy, standalone
    ? `You’re all set${fam}. Mochi is ready whenever you are.`
    : `One last thing${fam} — put Mochi on your home screen so it opens like an app.`);
  const how = $('#wt-install-how');
  how.replaceChildren();
  if (!standalone) how.append(installHow(true));
  const showInstallBtn = !standalone && !!deferredPrompt;
  setHidden($('#wt-install'), !showInstallBtn);
  const done = $('#wt-done');
  done.className = showInstallBtn ? 'btn' : 'btn btn-primary';
  setText(done, 'Done');
}

function openInstallSheet() {
  openSheet({
    type: 'install',
    title: isIOS() ? 'Add Mochi to your home screen' : 'Install Travel Cat',
    body: [
      el('p', { class: 'sheet-text' }, isIOS()
        ? 'Travel Cat lives on your home screen like a real app — full screen, its own icon, no app store.'
        : 'Put Mochi on your home screen so it opens like an app.'),
      installHow(false),
    ],
    actions: [{ label: 'Got it', kind: 'primary', onClick: closeSheet }],
  });
}

async function installClick() {
  if (deferredPrompt) {
    const ev = deferredPrompt;
    deferredPrompt = null;
    U.installReady = false;
    renderInstall();
    try {
      ev.prompt();
      const choice = await ev.userChoice;
      if (choice && choice.outcome === 'accepted') {
        U.installed = true;
        toast('Installing Travel Cat…', 2200);
      } else {
        toast('No problem — you can install any time.', 2000);
      }
    } catch (err) {
      openInstallSheet();
    }
    renderInstall();
    return;
  }
  openInstallSheet();
}

/* ---------- walkthrough ---------- */
function openWalkthrough(step) {
  syncViewport();
  U.wtOpen = true;
  U.lastWtFocus = document.activeElement;
  const w = $('#walkthrough');
  w.hidden = false;
  w.scrollTop = 0;
  document.body.classList.add('modal-open');
  setText($('#wt-name'), S.state.display_name || 'Mochi');
  const fam = $('#wt-family');
  if (fam) fam.value = S.state.family_name || '';
  showWtStep(step);
}

function showWtStep(n) {
  U.wtStep = n;
  for (const s of $$('.wt-step')) s.hidden = Number(s.dataset.step) !== n;
  $$('#wt-dots span').forEach((d, i) => d.classList.toggle('on', i === n));
  const w = $('#walkthrough');
  w.scrollTop = 0;
  const active = $(`.wt-step[data-step="${n}"]`);
  if (!active) return;
  const h = active.querySelector('h1');
  if (h) w.setAttribute('aria-labelledby', h.id);
  if (n === 4) renderWtDone();
  let target;
  if (isTouch()) {
    // Do NOT focus the text input: on iOS that opens the keyboard mid-transition and
    // pans the visual viewport, hiding the heading. Focus the step container instead.
    active.setAttribute('tabindex', '-1');
    target = active;
  } else {
    target = active.querySelector('input:not([type="radio"])')
      || active.querySelector('button.btn-primary')
      || active.querySelector('button');
  }
  if (target) {
    try { target.focus({ preventScroll: true }); } catch (err) { target.focus(); }
  }
  w.scrollTop = 0;
  syncViewport();
}

function closeWalkthrough() {
  if (!U.wtOpen) return;
  U.wtOpen = false;
  $('#walkthrough').hidden = true;
  if (!U.sheet) document.body.classList.remove('modal-open');
  const f = U.lastWtFocus;
  U.lastWtFocus = null;
  if (f && f.isConnected && f.focus && !U.wtResume) f.focus({ preventScroll: true });
}

function skipWalkthrough() {
  sessionStorage.setItem('tc-wt-dismissed', '1');
  closeWalkthrough();
}

function finishWalkthrough() {
  markWtDoneLocal();
  closeWalkthrough();
  render();
  sendWalkthroughDone();
  schedulePoll(250);
}

async function wtNameNext() {
  const input = $('#wt-family');
  const name = (input.value || '').trim().slice(0, 24);
  if (name) {
    S.state.family_name = name;
    renderStatus(S.state);
    api('rename', { family_name: name }).catch(() => toast('Couldn’t save that name — you can try again later.', 2600));
  }
  showWtStep(2);
}

function maybeOpenWalkthrough() {
  if (U.wtOpen || U.wtResume || U.sheet || !S.loaded || S.connLost || U.rebooting) return;
  if (S.state.walkthrough_done || wtPending()) return;
  if (sessionStorage.getItem('tc-wt-dismissed') === '1') return;
  openWalkthrough(0);
}

/* ---------- portal ---------- */
function openPortal(url) {
  let safe = null;
  if (url) {
    try {
      const u = new URL(url, location.href);
      if (u.protocol === 'http:' || u.protocol === 'https:') safe = u.href;
    } catch (err) { safe = null; }
  }
  if (!safe) {
    toast('Open your browser and follow the sign-in page, then come back.');
    return;
  }
  window.open(safe, '_blank', 'noopener');
  toast('Sign in on the page that opened, then come back.', 3200);
}

async function checkPortal() {
  const btn = $('#portal-recheck');
  if (btn.disabled) return;
  btn.disabled = true;
  setText(btn, 'Checking…');
  try {
    await api('portal.check', {});
    toast('Checking the sign-in…', 1800);
    tick();
  } catch (err) {
    toast('Couldn’t check right now — try again.');
  } finally {
    btn.disabled = false;
    setText(btn, 'I’ve signed in — check again');
  }
}

/* ---------- sheet engine ---------- */
function openSheet({ type, title, body, actions, focus }) {
  syncViewport();
  U.lastFocus = document.activeElement;
  U.sheet = { type: type || 'generic' };
  U.adminToken = (U.adminToken || 0) + 1;
  U.updateCheckToken = (U.updateCheckToken || 0) + 1;
  U.updateChecking = false;
  U.adminWaiting = false;
  U.updateStarting = false;
  U.sheetError = '';
  setText($('#sheet-title'), title || '');
  const bodyEl = $('#sheet-body');
  bodyEl.replaceChildren(...(Array.isArray(body) ? body : body ? [body] : []));
  const actionsEl = $('#sheet-actions');
  actionsEl.replaceChildren();
  for (const a of actions || []) {
    const kindClass = a.kind === 'primary' ? 'btn-primary' : a.kind === 'danger' ? 'btn-danger' : a.kind === 'ghost' ? 'btn-ghost' : '';
    const b = el('button', { type: 'button', class: `btn ${kindClass}`.trim(), id: a.id || null, disabled: !!a.disabled }, a.label);
    b.addEventListener('click', a.onClick);
    actionsEl.append(b);
  }
  setHidden($('#sheet-error'), true);
  setText($('#sheet-error'), '');
  const sheet = $('#sheet');
  sheet.scrollTop = 0;
  $('#sheet-backdrop').hidden = false;
  document.body.classList.add('modal-open');
  let target = focus || bodyEl.querySelector('input:not([type="radio"]), textarea, select') || sheet;
  if (isTouch() && target && target.matches('input, textarea, select')) target = sheet;
  requestAnimationFrame(() => {
    try { target.focus({ preventScroll: true }); } catch (err) { target.focus(); }
    ensureActiveVisible();
  });
}

function closeSheet() {
  if (!U.sheet) return;
  const type = U.sheet.type;
  U.sheet = null;
  U.adminToken = (U.adminToken || 0) + 1;
  U.updateCheckToken = (U.updateCheckToken || 0) + 1;
  U.updateChecking = false;
  U.adminWaiting = false;
  U.updateStarting = false;
  if (type === 'update') U.sawUpdateRunning = false;
  U.sheetError = '';
  $('#sheet-backdrop').hidden = true;
  if (!U.wtOpen) document.body.classList.remove('modal-open');
  const f = U.lastFocus;
  U.lastFocus = null;
  if (f && f.isConnected && f.focus) requestAnimationFrame(() => f.focus({ preventScroll: true }));
}

function setSheetError(msg) {
  const e = $('#sheet-error');
  setText(e, msg || '');
  setHidden(e, !msg);
}

/* ---------- routing ---------- */
const SCREENS = ['home', 'networks', 'dns', 'settings'];
function route() {
  let name = (location.hash || '#home').replace(/^#\/?/, '');
  if (!SCREENS.includes(name)) name = 'home';
  U.route = name;
  for (const sec of $$('.screen')) sec.hidden = sec.id !== `screen-${name}`;
  window.scrollTo(0, 0);
}
function go(hash) {
  if (location.hash === hash) { route(); return; }
  location.hash = hash;
}
window.addEventListener('hashchange', () => {
  route();
  if (U.route === 'home' && U.wtResume) {
    U.wtResume = false;
    openWalkthrough(4);
  }
});

/* ---------- wiring ---------- */
function wire() {
  $$('[data-go]').forEach((b) => b.addEventListener('click', () => go(b.dataset.go)));
  $('#row-dns').addEventListener('click', () => go('#dns'));
  $('#row-settings-dns').addEventListener('click', () => go('#dns'));
  $('#row-networks').addEventListener('click', () => go('#networks'));
  $('#row-settings').addEventListener('click', () => go('#settings'));
  $('#row-install').addEventListener('click', installClick);
  $('#update-banner').addEventListener('click', openUpdateSheet);

  $('#status-action').addEventListener('click', () => {
    const act = $('#status-action').dataset.act;
    if (act === 'portal') openPortal(S.state.portal_url);
    else go('#networks');
  });
  $('#portal-recheck').addEventListener('click', checkPortal);

  $('#net-list').addEventListener('click', (e) => {
    const row = e.target.closest('button[data-idx]');
    if (!row) return;
    const n = (S.state.networks || [])[Number(row.dataset.idx)];
    if (n) joinNetwork(n);
  });
  $('#btn-rescan').addEventListener('click', rescan);

  $('#row-led').addEventListener('click', toggleLed);
  $('#row-update').addEventListener('click', openUpdateSheet);
  $('#row-reboot').addEventListener('click', openRebootSheet);
  $('#row-forget').addEventListener('click', () => {
    if (S.state.uplink_ssid) openForgetSheet(S.state.uplink_ssid);
  });
  $('#btn-replay').addEventListener('click', () => {
    sessionStorage.removeItem('tc-wt-dismissed');
    openWalkthrough(0);
  });

  $('#wt-begin').addEventListener('click', () => showWtStep(1));
  $('#wt-skip').addEventListener('click', skipWalkthrough);
  $('#wt-name-next').addEventListener('click', wtNameNext);
  $('#wt-name-skip').addEventListener('click', () => showWtStep(2));
  $('#wt-family').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') { e.preventDefault(); wtNameNext(); }
  });
  $('#wt-dns-next').addEventListener('click', () => showWtStep(3));
  $('#wt-net-now').addEventListener('click', () => {
    U.wtResume = true;
    closeWalkthrough();
    go('#networks');
  });
  $('#wt-net-later').addEventListener('click', () => showWtStep(4));
  $('#wt-done').addEventListener('click', finishWalkthrough);
  $('#wt-install').addEventListener('click', installClick);

  $('#sheet-backdrop').addEventListener('click', (e) => {
    if (e.target === e.currentTarget) closeSheet();
  });

  // Keep overlays and the focused field inside the real visible viewport (keyboard / Safari bars).
  syncViewport();
  window.addEventListener('resize', onViewportChange, { passive: true });
  window.addEventListener('orientationchange', onViewportChange, { passive: true });
  if (window.visualViewport) {
    window.visualViewport.addEventListener('resize', onViewportChange, { passive: true });
    window.visualViewport.addEventListener('scroll', onViewportChange, { passive: true });
  }
  document.addEventListener('focusin', (e) => {
    const a = e.target;
    if (!a || !(U.wtOpen || U.sheet) || !a.closest) return;
    if (!a.closest('#walkthrough, #sheet')) return;
    setTimeout(followActive, 60);
    setTimeout(followActive, 360); // after the soft keyboard is up
    setTimeout(followActive, 620);
  });

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      if (U.sheet) { closeSheet(); return; }
      if (U.wtOpen) { skipWalkthrough(); return; }
    }
    if (e.key === 'Tab') {
      const trap = U.sheet ? $('#sheet') : (U.wtOpen ? $('#walkthrough') : null);
      if (!trap) return;
      const nodes = $$('button, a[href], input, select, textarea, [tabindex]:not([tabindex="-1"])', trap)
        .filter((n) => !n.disabled && !n.hidden && n.offsetParent !== null);
      if (!nodes.length) return;
      const first = nodes[0];
      const last = nodes[nodes.length - 1];
      if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
      else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
    }
  });

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) return;
    if (S.state.state === 'PORTAL') api('portal.check', {}).catch(() => {});
    tick();
  });

  window.addEventListener('beforeinstallprompt', (e) => {
    e.preventDefault();
    deferredPrompt = e;
    U.installReady = true;
    renderInstall();
  });
  window.addEventListener('appinstalled', () => {
    deferredPrompt = null;
    U.installReady = false;
    U.installed = true;
    toast('Travel Cat is on your home screen.', 2400);
    renderInstall();
  });
  try {
    const mq = window.matchMedia('(display-mode: standalone)');
    if (mq.addEventListener) mq.addEventListener('change', () => renderInstall());
  } catch (err) { /* older browsers */ }
}

/* ---------- boot ---------- */
if ('serviceWorker' in navigator && window.isSecureContext) {
  // DESIGN §7: inert on http://travel.cat; functional when fronted by TLS / on localhost.
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('sw.js').catch(() => {});
  });
}

loadWtPending();
wire();
route();
render();
tick();
