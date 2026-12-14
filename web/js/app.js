/* Travel Cat — app.js (scaffold)
 * Vanilla ES2020, no deps, no build step.
 * Talks to the router CGI bridge (/cgi-bin/tc-api). Falls back to MOCK state
 * when the bridge is absent (dev on a laptop / pre-hardware review) — a subtle
 * "demo data" chip makes that honest.
 *
 * State machine mirrors docs/DESIGN.md §2.3: OFFLINE → ASSOCIATED → PORTAL → ONLINE.
 */
'use strict';

/* ---------- config ---------- */
const API = '/cgi-bin/tc-api';
const POLL_MS = 3000;
const DNS_PROFILES = [
  { id: 'adguard',   label: 'AdGuard',     blurb: 'Blocks ads & trackers',   default: true },
  { id: 'cloudflare',label: 'Cloudflare',  blurb: 'Fast, privacy-focused' },
  { id: 'google',    label: 'Google',      blurb: 'Reliable, big network' },
  { id: 'quad9',     label: 'Quad9',       blurb: 'Blocks malware sites' },
  { id: 'router',    label: "Router's own",blurb: 'Whatever the network gives us' },
];

/* ---------- state ---------- */
const S = {
  demo: false,
  state: {
    state: 'OFFLINE',          // OFFLINE | ASSOCIATED | PORTAL | ONLINE
    uplink_ssid: null,
    portal_url: null,
    dns_profile: 'adguard',
    dns_degraded: false,
    tier: 'simple',
    led_night: false,
    cat: 'mochi',
    display_name: 'Mochi',
    family_name: null,
    walkthrough_done: false,
    networks: [],
    update: { available: false, running: false },
  },
};

/* ---------- mock (pre-hardware demo) ---------- */
const MOCK = {
  state: 'ONLINE', uplink_ssid: 'HomeNet', portal_url: 'https://portal.example.com/login',
  dns_profile: 'adguard', dns_degraded: false, tier: 'simple', led_night: false,
  cat: 'mochi', display_name: 'Mochi', family_name: null, walkthrough_done: false,
  networks: [
    { ssid: 'HomeNet', bars: 4, locked: true, current: true },
    { ssid: 'Hilton Honors', bars: 3, locked: true },
    { ssid: 'CoffeeShop_Free', bars: 2, locked: false },
    { ssid: 'Airport_WiFi', bars: 1, locked: true },
  ],
  update: { available: false, running: false },
};

function api(op, body) {
  const opts = op === 'state'
    ? { method: 'GET' }
    : { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) };
  return fetch(`${API}?op=${encodeURIComponent(op)}`, opts).then((r) => {
    if (!r.ok) throw new Error(`api ${op}: HTTP ${r.status}`);
    return r.json();
  }).catch((err) => {
    if (!S.demo) {
      S.demo = true;
      document.getElementById('demo-chip').hidden = false;
    }
    // mock answers for reads and simple writes
    if (op === 'state') return structuredClone(MOCK);
    if (body && body.ssid) MOCK.uplink_ssid = body.ssid;
    if (op === 'dns.set') MOCK.dns_profile = body.profile;
    if (op === 'walkthrough.done') MOCK.walkthrough_done = true;
    if (op === 'rename') MOCK.family_name = body.family_name;
    if (op === 'tier.set') MOCK.tier = body.tier;
    if (op === 'led.set') MOCK.led_night = body.night;
    return { ok: true };
  });
}

/* ---------- helpers ---------- */
const $ = (sel) => document.querySelector(sel);
const $$ = (sel) => Array.from(document.querySelectorAll(sel));
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function go(hash) {
  location.hash = hash;
}
function renderRoute() {
  const route = (location.hash || '#home').replace(/^#/, '');
  $$('.screen').forEach((sc) => { sc.hidden = sc.id !== `screen-${route}`; });
}
window.addEventListener('hashchange', renderRoute);

/* ---------- status pill + home card ---------- */
const STATUS_META = {
  OFFLINE:    { pill: 'pill-offline', text: 'No network',   icon: 'cat-offline',    title: 'Not connected',      sub: 'Pick a network to get started.' },
  ASSOCIATED: { pill: 'pill-assoc',   text: 'No internet', icon: 'cat-associated', title: 'Connected, but quiet', sub: `Joined “{ssid}” — waiting for the internet.` },
  PORTAL:     { pill: 'pill-portal',  text: 'Sign in needed', icon: 'cat-portal',  title: 'One more step',      sub: 'This network wants a quick sign-in.' },
  ONLINE:     { pill: 'pill-online',  text: 'Online',      icon: 'cat-online',     title: 'Online',             sub: 'Sharing “{ssid}” with everyone here.' },
};

function renderStatus(st) {
  const meta = STATUS_META[st.state] || STATUS_META.OFFLINE;
  const pill = $('#status-pill');
  pill.className = `pill ${meta.pill}`;
  $('#pill-text').textContent = meta.text;
  $('#mascot-use').setAttribute('href', `#${meta.icon}`);
  const card = $('#status-card');
  card.classList.toggle('online', st.state === 'ONLINE');
  $('#status-title').textContent = meta.title;
  $('#status-sub').textContent = meta.sub.replace('{ssid}', st.uplink_ssid || 'a network');

  const action = $('#status-action');
  action.hidden = true;
  if (st.state === 'PORTAL') {
    action.textContent = 'Finish sign-in';
    action.hidden = false;
    action.onclick = () => openPortal(st.portal_url);
  } else if (st.state === 'OFFLINE') {
    action.textContent = 'Pick a network';
    action.hidden = false;
    action.onclick = () => go('#networks');
  }
}

function openPortal(url) {
  // User-initiated by design (DESIGN §2.2) — never auto-redirect.
  window.open(url || 'about:blank', '_blank', 'noopener');
}

function renderChips(st) {
  const prof = DNS_PROFILES.find((p) => p.id === st.dns_profile) || DNS_PROFILES[0];
  $('#chip-dns-value').textContent = prof.label;
  const chip = $('#chip-dns');
  chip.classList.toggle('warn', !!st.dns_degraded);
  $('#dns-degraded').hidden = !st.dns_degraded;
  $('#chip-speed-value').textContent = st.state === 'ONLINE' ? 'tap to test' : '—';
}

/* ---------- DNS screens (settings + walkthrough share it) ---------- */
function dnsRows(container, onPick, selectedId) {
  container.innerHTML = '';
  for (const p of DNS_PROFILES) {
    const row = document.createElement('button');
    row.className = 'row';
    row.innerHTML = `<input type="radio" name="dns-${container.id}" ${p.id === selectedId ? 'checked' : ''}>
      <span>${esc(p.label)}<br><small class="row-sub" style="margin:0">${esc(p.blurb)}</small></span>`;
    row.onclick = () => { onPick(p.id); };
    container.appendChild(row);
  }
}

async function pickDns(profile) {
  await api('dns.set', { profile });
  S.state.dns_profile = profile;
  renderChips(S.state);
  dnsRows($('#dns-list'), pickDns, profile);
}

/* ---------- networks ---------- */
const BARS = ['▁', '▃', '▅', '▇']; // quiet, monotone; strength shown by position
function barsHtml(n) {
  const idx = Math.max(1, Math.min(4, n | 0));
  return `<span class="bars">${BARS.slice(0, idx).join('')}</span><span class="bars dim">${BARS.slice(idx).join('')}</span>`;
}

function renderNetworks(st) {
  const list = $('#net-list');
  list.innerHTML = '';
  const nets = st.networks || [];
  if (!nets.length) {
    list.innerHTML = '<div class="row row-static"><span>No networks found yet.</span></div>';
    return;
  }
  for (const n of nets) {
    const row = document.createElement('button');
    row.className = 'row' + (n.current ? ' current' : '');
    row.innerHTML = `${barsHtml(n.bars)}
      <span>${esc(n.ssid)}</span>
      ${n.locked ? '<span class="lock">🔒</span>' : ''}
      ${n.current ? '<span class="row-sub">connected</span>' : '<span class="chev">›</span>'}`;
    row.onclick = () => joinNetwork(n);
    list.appendChild(row);
  }
}

async function joinNetwork(n) {
  if (n.current) { go('#home'); return; }
  if (n.locked) {
    // Simple tier: PSK prompt only on first join of a locked net.
    const psk = prompt(`Password for “${n.ssid}”:`); // TODO(bench): replace with in-page sheet, prompt() is placeholder-grade
    if (!psk) return;
    await api('network.join', { ssid: n.ssid, psk });
  } else {
    await api('network.join', { ssid: n.ssid });
  }
  go('#home'); // status card + pill take over from here
}

/* ---------- settings ---------- */
async function renderSettings(st) {
  $$('#tier-list .row').forEach((r) => r.remove());
  const tiers = [['simple', 'Simple'], ['basic', 'Basic'], ['advanced', 'Advanced']];
  for (const [id, label] of tiers) {
    const row = document.createElement('button');
    row.className = 'row';
    row.innerHTML = `<input type="radio" name="tier" ${st.tier === id ? 'checked' : ''}>
      <span>${label}</span>${id === 'advanced' ? '<span class="row-sub">needs the side switch</span>' : ''}`;
    row.onclick = () => setTier(id);
    $('#tier-list').appendChild(row);
  }
  $('#settings-basic').hidden = st.tier === 'simple';
  $('#settings-advanced').hidden = st.tier !== 'advanced';
  $('#row-set-sub').textContent = tiers.find((t) => t[0] === st.tier)[1];
  $('#led-state').textContent = st.led_night ? 'Night (off)' : 'On';
  const upd = st.update || {};
  $('#update-state').textContent = upd.running ? 'Updating…'
    : upd.available ? 'Update available' : 'Up to date';
}

async function setTier(tier) {
  if (tier === 'advanced' && !S.demo) {
    // Advanced is destructive-capable; require the physical admin grant (DESIGN §4).
    const ok = await api('admin.request', {});
    if (!ok || !ok.granted) {
      alert('Flip the switch on the side of the cat, then try again (60 seconds).');
      return;
    }
  }
  await api('tier.set', { tier });
  S.state.tier = tier;
  renderSettings(S.state);
}

/* ---------- walkthrough ---------- */
const WT = { step: 0 };
function wtShow(n) {
  WT.step = n;
  $$('.wt-step').forEach((el) => { el.hidden = Number(el.dataset.step) !== n; });
  $$('#wt-dots span').forEach((d, i) => d.classList.toggle('on', i === n));
}
function wtInit() {
  const dots = $('#wt-dots');
  dots.innerHTML = '<span></span>'.repeat(5);
  $('#wt-begin').onclick = () => wtShow(1);
  $('#wt-skip').onclick = wtFinish;
  $('#wt-name-next').onclick = async () => {
    const name = $('#wt-family').value.trim();
    if (name) { await api('rename', { family_name: name }); S.state.family_name = name; }
    wtShow(2);
  };
  $('#wt-name-skip').onclick = () => wtShow(2);
  $('#wt-dns-next').onclick = () => wtShow(3);
  $('#wt-net-now').onclick = () => { $('#walkthrough').hidden = true; go('#networks'); };
  $('#wt-net-later').onclick = () => wtShow(4);
  $('#wt-done').onclick = wtFinish;
  dnsRows($('#wt-dns-list'), pickDns, S.state.dns_profile);
  wtShow(0);
}
async function wtFinish() {
  await api('walkthrough.done', {});
  S.state.walkthrough_done = true;
  $('#walkthrough').hidden = true;
}

/* ---------- speed chip (v1 extra, DESIGN §8) ---------- */
async function runSpeedTest() {
  if (S.state.state !== 'ONLINE') return;
  const el = $('#chip-speed-value');
  el.textContent = 'checking…';
  const t0 = performance.now();
  try {
    await api('speedtest', {});
    el.textContent = `${Math.max(1, Math.round((performance.now() - t0) / 100) / 10)}s`;
  } catch { el.textContent = '—'; }
}

/* ---------- top-level poll ---------- */
async function tick() {
  if (document.hidden) return;
  const st = await api('state');
  S.state = { ...S.state, ...st };
  $('#unit-name').textContent = S.state.display_name || 'Travel Cat';
  $('#wt-name').textContent = S.state.display_name || 'your cat';
  $('#unit-fineprint').textContent = `${S.state.display_name || 'Travel Cat'} · travel.cat`;
  $('#row-net-sub').textContent = S.state.uplink_ssid || 'not connected';
  renderStatus(S.state);
  renderChips(S.state);
  renderNetworks(S.state);
  renderSettings(S.state);
  if (location.hash === '#dns') dnsRows($('#dns-list'), pickDns, S.state.dns_profile);

  const wt = $('#walkthrough');
  if (!S.state.walkthrough_done && wt.hidden && !sessionStorage.getItem('tc-wt-dismissed')) {
    wt.hidden = false;
    wtInit();
  }
}

/* ---------- wiring ---------- */
$$('[data-go]').forEach((el) => { el.addEventListener('click', () => go(el.dataset.go)); });
$('#chip-dns').onclick = () => go('#dns');
$('#chip-speed').onclick = runSpeedTest;
$('#btn-rescan').onclick = () => { api('network.scan', {}); tick(); };   // the answer lands with the next polls
$('#btn-open-portal').onclick = () => openPortal(S.state.portal_url);
$('#btn-portal-check').onclick = () => { api('portal.check', {}); tick(); };
$('#row-led').onclick = async () => {
  const night = !S.state.led_night;
  await api('led.set', { night });
  S.state.led_night = night;
  renderSettings(S.state);
};
$('#row-update').onclick = async () => {
  const r = await api('update.check', {});
  S.state.update = r.update || S.state.update;
  if (S.state.update.available && confirm('Install the update now? The cat restarts itself — about 2 minutes.')) {
    await api('update.install', {});
  }
  renderSettings(S.state);
};
$('#row-reset').onclick = async () => {
  const ok = await api('admin.request', {});
  if (!ok || !ok.granted) {
    alert('Flip the switch on the side of the cat first — it unlocks this for 60 seconds.');
    return;
  }
  if (confirm('Start over? Your Wi-Fi name and password stay the same, everything else resets.')) {
    await api('reset.armed', {});
  }
};
$('#btn-replay').onclick = () => { sessionStorage.removeItem('tc-wt-dismissed'); $('#walkthrough').hidden = false; wtInit(); };
$('#wt-skip').addEventListener('click', () => sessionStorage.setItem('tc-wt-dismissed', '1'));
// Back from the hotel's sign-in page (DESIGN §2.2): probe now, so the card flips within seconds.
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) {
    if (S.state.state === 'PORTAL') api('portal.check', {});
    tick();
  }
});

renderRoute();
tick();
setInterval(tick, POLL_MS);

/* Secure-context-only SW registration (DESIGN §7): inert on http://travel.cat. */
if ('serviceWorker' in navigator && window.isSecureContext) {
  navigator.serviceWorker.register('sw.js').catch(() => {});
}
