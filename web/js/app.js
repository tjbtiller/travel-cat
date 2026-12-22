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
const WIFI_PW_PENDING_MS = 10 * 60 * 1000; // the phone may take minutes to rejoin after the AP drops
const WIFI_REJOIN_MS = 2 * 60 * 1000;
const ADMIN_POLL_MS = 300;           // the side switch, while a sheet waits for it: a flip is caught as it happens
const ADMIN_HINT_MS = 8000;          // …after this long the sheet also says how to re-arm the switch
const ADMIN_WAIT_MS = 5 * 60 * 1000; // …and it gives up only this late, asking for one more tap — never at the tap's own 60 s
const ADMIN_APPLY_MS = 6000;         // what the engine gets to apply a change it queued before the sheet says it did not take
const ADMIN_FORMAT_MS = 15000;       // …or to start a format it was handed
const ADMIN_REARM_HINT = 'Still waiting — if the switch is already flipped, slide it back and flip it again. Each flip unlocks for 60 seconds.';
const REAL_HOST = location.hostname === 'travel.cat';
/* Where the Library's files are served from (DESIGN §install): tc-media's lighttpd, on the address this
 * page itself was opened at — the same host, another port. Over http that is port 8081, whichever name
 * carried the page (travel.cat or the LAN address). Over https it is the TLS listener on 8082: a secure
 * page never loads plain-http media, and the cat's certificate answers for its trusted name alone. The
 * page's own origin serves none of them, and index.html's CSP allows exactly these two. */
const MEDIA_PORT = { 'http:': 8081, 'https:': 8082 };
function mediaBaseFor(protocol, hostname) {
  return MEDIA_PORT[protocol] && hostname ? `${protocol}//${hostname}:${MEDIA_PORT[protocol]}` : '';
}
const MEDIA_BASE = mediaBaseFor(location.protocol, location.hostname);
/* How long a state has to last before the card adds its next step: a cat that cannot be reached gets
 * "make sure your phone is on its Wi-Fi", one that is associated with no internet gets a way out. */
const LOST_HINT_MS = 10000;
const QUIET_ACTION_MS = 20000;
/* A scan knocks every phone off the cat's Wi-Fi (the radio changes channel to look): asked for by the
 * picker itself, at most this often, and a link lost this soon after asking is the scan's own doing. */
const AUTO_SCAN_GAP_MS = 60000;
const SCAN_KNOCK_MS = 20000;
const SCAN_COPY = 'Looking for networks — your phone may reconnect briefly.';
const JOIN_FAILED_COPY = 'Couldn’t join — check the password, or this network uses a sign-in or security type Travel Cat can’t use.';
/* Who the recipient asks (DESIGN §5): the support contact the identity carries when the owner wrote one,
 * and otherwise the one person who is always true. */
const DEFAULT_SUPPORT = 'the person who gave you Travel Cat';
function supportContact(st) {
  const s = st && typeof st.support === 'string' ? st.support.trim() : '';
  return s || DEFAULT_SUPPORT;
}
function catName(st) { return (st && st.display_name) || 'Travel Cat'; }
function scanKnocked() {   // a link lost this soon after a scan was asked for is the scan's own doing
  return S.connLost && !!U.scanAskedAt && Date.now() - U.scanAskedAt < SCAN_KNOCK_MS;
}

const DNS_PROFILES = [
  { id: 'adguard',    label: 'AdGuard',      blurb: 'Blocks ads & trackers',     recommended: true },
  { id: 'cloudflare', label: 'Cloudflare',   blurb: 'Fast, privacy-focused' },
  { id: 'google',     label: 'Google',       blurb: 'Reliable, big network' },
  { id: 'quad9',      label: 'Quad9',        blurb: 'Blocks malware sites' },
  { id: 'router',     label: "Router's own", blurb: 'Whatever the network gives us' },
];

const TIERS = [
  ['simple',   'Simple',   'The everyday essentials'],
  ['basic',    'Basic',    'Adds the status light'],
  ['advanced', 'Advanced', 'Hand Travel Cat on — needs the side switch'],
];

const VPN_COUNTRIES = [
  ['', 'Pick a country automatically'],
  ['us', 'United States'], ['ca', 'Canada'], ['gb', 'United Kingdom'],
  ['de', 'Germany'], ['nl', 'Netherlands'], ['se', 'Sweden'],
  ['fr', 'France'], ['jp', 'Japan'], ['au', 'Australia'],
];
const COUNTRY_NAMES = { us: 'United States', ca: 'Canada', gb: 'United Kingdom', de: 'Germany',
  nl: 'Netherlands', se: 'Sweden', fr: 'France', jp: 'Japan', au: 'Australia' };

function freshLibrary() {
  return {
    mode: 'none', configured: false, mounted: false, device: null, model: null, size: 0,
    total: 0, used: 0, free: 0, files: 0, photos: 0, songs: 0, videos: 0, other: 0,
    truncated: false, password_set: false, dlna: true, share: 'TravelCat',
    dlna_name: 'Travel Cat Library', scan: { state: 'idle', last: 0 },
    services: { smb: false, dlna: false, webdav: false, smb_addr: 'travel.cat',
      webdav_addr: 'http://travel.cat:8081/dav' },
    busy: null, error: null, upload_error: null,
  };
}

function freshStorage() {
  return {
    present: false, device: null, model: null, size: 0, degraded: false,
    extroot: { configured: false, active: false, state: 'none', label: 'travelcat-extroot',
      uuid: null, free: 0, error: null, busy: null },
    extras: {
      tailscale: { installed: false, connected: false, enabled: false, state: 'not_installed',
        auth_url: null, error: null, qr: null },
      adguardhome: { installed: false, running: false },
    },
    library: freshLibrary(),
  };
}

function freshState() {
  return {
    state: 'OFFLINE', uplink_ssid: null, portal_url: null, joining: null,
    dns_profile: 'adguard', dns_degraded: false, uptime: 0, cat: null,
    display_name: null, hostname: null, support: null, tier: 'simple', led_night: false,
    family_name: null, walkthrough_done: false, networks: [],
    wifi_password_set: false, wifi_password_rev: 0,
    admin: { unlocked: false, seconds_left: 0 },
    uplink_trusted: null, protection: 'paused', saved_networks: [],
    blocklist: { active: false, source: 'off', entries: 0, updated: 0, busy: false, error: null },
    vpn: { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null,
      action: { id: null, type: null, status: 'idle', profile_id: null, error: null }, profiles: [] },
    ota: freshOta(),
    storage: freshStorage(),
  };
}

function freshOta() {   // tc-ota's status as tc-api serves it (docs/OTA.md §3.4); early in a boot there is none yet
  return {
    auto: true, supported: true, unit: null, channel: 'stable', busy: null,
    current: null, available: null, last_check: 0, outcome: null, problem: null,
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
  netVisit: null, scanAskedAt: 0, lostSince: 0, assocSince: 0,
  wtDoneAt: 0, wtPosting: false, wtPostAt: 0,
  rebooting: false, rebootAt: 0, uptimeBefore: 0, sawOffline: false,
  updateSig: '', updateChecking: false, updateChecked: false, updateErr: '',
  updateCheckToken: 0, adminToken: 0, updateStarting: false,
  sawUpdateRunning: false,
  savedSig: '', protUpdating: false, protMsg: '', protErr: '', protMsgTimer: 0,
  vpnSig: '', vpnActionBusy: null, vpnErr: '', vpnErrTimer: 0,
  wifiPwPending: null, wifiPwPosting: false, wifiPwPostAt: 0, wifiPwInitiated: false, wifiRejoin: null,
  ledPending: null, tierPending: null,
  sheetSeq: 0,
  storageEnableAt: 0, storageAdmin: { phase: null, error: '' }, storageSheetSig: '',
  tailscalePendingAt: 0,
  lib: {
    tab: 'photos', folder: '', sort: 'name', musicQuery: '',
    index: { entries: [], counts: {}, playlists: {} }, indexLoaded: false, indexDirty: true,
    indexAt: 0, indexLoading: false, indexSig: '', sharedFocus: false,
    enableAt: 0, admin: { phase: null, error: '' }, sheetSig: '', settingsSig: '',
    newPassword: null, uploads: [], uploadDir: 'Files', uploadSeq: 0,
    photoList: null, photoIdx: 0,
  },
  player: { queue: [], idx: 0, playing: false, cover: null },
};

/* ---------- mock (pre-hardware demo) ---------- */
const MOCK = {
  state: 'ONLINE', uplink_ssid: 'HomeNet', portal_url: 'https://portal.example.com/login', joining: null,
  dns_profile: 'adguard', dns_degraded: false, uptime: 14400,
  cat: 'Travel Cat', display_name: 'Travel Cat', hostname: 'travelcat', support: null,
  tier: 'simple', led_night: false, family_name: null, walkthrough_done: false,
  wifi_password_set: false, wifi_password_rev: 0, admin: { unlocked: false, seconds_left: 0 },
  uplink_trusted: false, protection: 'strict', saved_networks: [],
  blocklist: { active: true, source: 'live', entries: 363000, updated: Math.floor(Date.now() / 1000) - 7200, busy: false, error: null },
  vpn: { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null,
    action: { id: null, type: null, status: 'idle', profile_id: null, error: null }, profiles: [] },
  networks: [
    { ssid: 'HomeNet', bars: 4, locked: true, current: true },
    { ssid: 'Hilton Honors', bars: 3, locked: true },
    { ssid: 'CoffeeShop_Free', bars: 2, locked: false },
    { ssid: 'Airport_WiFi', bars: 1, locked: true },
  ],
  ota: { auto: true, supported: true, unit: 'A', channel: 'stable', busy: null,
    current: { version: '1.0.0', build_id: 202612190956, openwrt: '25.12.6', commit: '772a85d' },
    available: null, last_check: Math.floor(Date.now() / 1000) - 9 * 3600, outcome: 'up-to-date', problem: null },
  storage: freshStorage(),
};

function refreshMockProtection() {
  const m = MOCK;
  if (!Array.isArray(m.saved_networks)) m.saved_networks = [];
  const active = m.uplink_ssid || null;
  const activeSaved = m.saved_networks.find((s) => s.ssid === active);
  m.uplink_trusted = active ? !!(activeSaved && activeSaved.trusted) : null;
  for (const n of (m.networks || [])) {
    n.current = n.ssid === active;
    const s = m.saved_networks.find((x) => x.ssid === n.ssid);
    n.saved = !!s;
    n.trusted = !!(s && s.trusted);
  }
  for (const s of m.saved_networks) s.current = s.ssid === active;
  const prevUp = m.blocklist && m.blocklist.updated ? m.blocklist.updated : 0;
  if (m.state === 'ONLINE') {
    m.protection = m.uplink_trusted ? 'lenient' : 'strict';
    m.blocklist = m.protection === 'strict'
      ? { active: true, source: 'live', entries: 363000, updated: prevUp, busy: false, error: null }
      : { active: false, source: 'off', entries: 0, updated: prevUp, busy: false, error: null };
  } else {
    m.protection = 'paused';
    m.blocklist = { active: false, source: 'off', entries: 0, updated: prevUp, busy: false, error: null };
  }
}

function syncMockVpn(v) {
  if (!v) return;
  if (v.connected) v.state = 'connected';
  else if (v.active) v.state = 'connecting';
  else if (v.error) v.state = 'error';
  else v.state = 'off';
  if (!v.action || typeof v.action !== 'object') v.action = { id: null, type: null, status: 'idle', profile_id: null, error: null };
}

function mockApi(op, body) {
  const m = MOCK;
  const b = body || {};
  if (op === 'state') return JSON.parse(JSON.stringify(m));
  if (op === 'dns.set') { if (DNS_PROFILES.some((p) => p.id === b.profile)) m.dns_profile = b.profile; }
  else if (op === 'network.join') {
    m.uplink_ssid = b.ssid; m.state = 'ONLINE'; m.joining = null;
    if (!m.saved_networks.some((s) => s.ssid === b.ssid)) m.saved_networks.push({ ssid: b.ssid, trusted: false, current: false });
    refreshMockProtection();
  } else if (op === 'network.trust.set') {
    let s = m.saved_networks.find((x) => x.ssid === b.ssid);
    if (!s) { s = { ssid: b.ssid, trusted: false, current: false }; m.saved_networks.push(s); }
    s.trusted = !!b.trusted;
    refreshMockProtection();
  } else if (op === 'network.forget') {
    m.saved_networks = m.saved_networks.filter((s) => s.ssid !== b.ssid);
    m.networks = m.networks.filter((n) => n.ssid !== b.ssid);
    if (m.uplink_ssid === b.ssid) { m.uplink_ssid = null; m.state = 'OFFLINE'; m.joining = null; }
    refreshMockProtection();
  } else if (op === 'network.scan') {
    const extra = { ssid: 'Cafe_Free', bars: 2, locked: false };
    if (!m.networks.some((n) => n.ssid === extra.ssid)) m.networks.push(extra);
  } else if (op === 'blocklist.update') {
    if (m.protection === 'strict') {
      m.blocklist = { ...m.blocklist, active: true, source: 'live', entries: 363000, busy: true, error: null };
      setTimeout(() => {
        m.blocklist = { active: true, source: 'live', entries: 363000, updated: Math.floor(Date.now() / 1000), busy: false, error: null };
      }, 650);
    }
  } else if (op === 'vpn.mullvad.setup') {
    const acct = String(b.account || '').replace(/\D/g, '');
    m.vpn.error = null;
    if (acct.length !== 16) { m.vpn.error = 'Enter your 16-digit Mullvad account number'; return { ok: true, queued: true }; }
    m.vpn.busy = true;
    const ctry = String(b.country || 'us').toLowerCase() || 'us';
    setTimeout(() => {
      m.vpn.busy = false; m.vpn.error = null; m.vpn.failed_id = null;
      let p = m.vpn.profiles.find((x) => x.id === 'mullvad');
      if (!p) { p = { id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: false, connected: false, endpoint: '185.65.134.2:51820', country: ctry }; m.vpn.profiles.push(p); }
      else { p.country = ctry; p.endpoint = '185.65.134.2:51820'; }
      syncMockVpn(m.vpn);
    }, 600);
  } else if (op === 'vpn.import') {
    const rid = 'req-' + Date.now().toString(36);
    m.vpn.failed_id = null;
    m.vpn.action = { id: rid, type: 'import', status: 'busy', profile_id: null, error: null };
    const cfg = String(b.config || '');
    const name = String(b.name || 'My VPN').slice(0, 32) || 'My VPN';
    const epMatch = cfg.match(/Endpoint\s*=\s*([^\s]+)/);
    const endp = epMatch ? epMatch[1] : 'vpn.example.net:51820';
    const baseId = name.toLowerCase().replace(/[^a-z0-9]+/g, '').slice(0, 12) || 'home';
    let id = baseId, n = 1;
    while (m.vpn.profiles.some((x) => x.id === id)) id = baseId + (++n);
    setTimeout(() => {
      if (!/\[Interface\]/.test(cfg) || !/PrivateKey\s*=/.test(cfg) || !/\[Peer\]/.test(cfg)) {
        const msg = 'That VPN file is not a valid WireGuard config';
        m.vpn.error = msg; m.vpn.busy = false;
        m.vpn.action = { id: rid, type: 'import', status: 'error', profile_id: null, error: msg };
        syncMockVpn(m.vpn);
        return;
      }
      m.vpn.error = null; m.vpn.busy = false;
      m.vpn.profiles.push({ id, provider: 'wireguard', name, active: false, connected: false, endpoint: endp, country: null });
      m.vpn.action = { id: rid, type: 'import', status: 'done', profile_id: id, error: null };
      syncMockVpn(m.vpn);
    }, 450);
    return { ok: true, queued: true, request_id: rid };
  } else if (op === 'vpn.connect') {
    m.vpn.error = null;
    const p = m.vpn.profiles.find((x) => x.id === b.id);
    if (!p) { m.vpn.error = 'That VPN profile is missing'; return { ok: true, queued: true }; }
    m.vpn.active = p.id; m.vpn.connected = false;
    m.vpn.error = null; m.vpn.failed_id = null;
    for (const x of m.vpn.profiles) { x.active = x.id === p.id; x.connected = false; }
    syncMockVpn(m.vpn);
    setTimeout(() => { if (m.vpn.active === p.id) { p.connected = true; m.vpn.connected = true; syncMockVpn(m.vpn); } }, 400);
  } else if (op === 'vpn.disconnect') {
    m.vpn.active = null; m.vpn.connected = false;
    m.vpn.error = null; m.vpn.failed_id = null;
    for (const x of m.vpn.profiles) { x.active = false; x.connected = false; }
    syncMockVpn(m.vpn);
  } else if (op === 'vpn.forget') {
    m.vpn.profiles = m.vpn.profiles.filter((x) => x.id !== b.id);
    if (m.vpn.active === b.id) { m.vpn.active = null; m.vpn.connected = false; }
    if (m.vpn.failed_id === b.id) { m.vpn.failed_id = null; m.vpn.error = null; }
    syncMockVpn(m.vpn);
  } else if (op === 'storage.enable') {
    const s = m.storage;
    if (!s.present || !s.device || b.device !== s.device || b.confirm !== 'erase'
      || (b.size != null && Number(b.size) !== Number(s.size))) {
      return { error: 'storage', hint: 'That USB stick changed — close this and try again.' };
    }
    s.extroot.state = 'formatting'; s.extroot.busy = 'format'; s.extroot.error = null;
    s.extroot.configured = false; s.extroot.active = false;
    setTimeout(() => {
      m.storage.extroot.busy = null; m.storage.extroot.state = 'reboot_required';
      m.storage.extroot.configured = true; m.storage.extroot.active = false;
    }, 1200);
    return { ok: true, queued: true };
  } else if (op === 'storage.disable') {
    const ex = m.storage.extroot;
    ex.error = null; ex.busy = null;
    ex.state = 'reboot_required';
    return { ok: true, queued: true };
  } else if (op === 'extras.install') {
    const ch = m.extras_channel || (m.extras_channel = { available: [], installed: [] });
    const offer = (ch.available || []).find((x) => x && x.name === b.name);
    if (b.name !== 'tailscale' && !(offer && b.confirm === true)) return { error: 'storage', hint: 'That extra isn’t available.' };
    if (m.state !== 'ONLINE') return { error: 'online', hint: 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' };
    if (b.name !== 'tailscale') {
      // a channel extra: it downloads, then moves from offered to installed with its version
      setTimeout(() => {
        ch.available = (ch.available || []).filter((x) => x !== offer);
        ch.installed = (ch.installed || []).filter((x) => x && x.name !== b.name)
          .concat({ ...offer, installed: true, update: false });
      }, 900);
      return { ok: true, queued: true };
    }
    if (!m.storage.extroot.active) return { error: 'storage', hint: 'Extra storage isn’t active yet — restart Travel Cat first.' };
    m.storage.extroot.busy = 'install'; m.storage.extroot.error = null;
    const t = m.storage.extras.tailscale;
    t.error = null; t.state = 'connecting';
    setTimeout(() => {
      m.storage.extroot.busy = null;
      t.installed = true; t.enabled = true; t.connected = false;
      t.state = 'needs_login'; t.auth_url = 'https://login.tailscale.com/a/demo-login';
    }, 900);
    return { ok: true, queued: true };
  } else if (op === 'extras.connect') {
    if (b.name !== 'tailscale') return { error: 'storage', hint: 'That extra isn’t available.' };
    const t = m.storage.extras.tailscale;
    if (!t.installed && t.state === 'not_installed') return { error: 'storage', hint: 'Tailscale isn’t added yet.' };
    if (m.state !== 'ONLINE') return { error: 'online', hint: 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' };
    t.error = null; t.state = 'connecting'; t.auth_url = null;
    setTimeout(() => { t.state = 'needs_login'; t.auth_url = 'https://login.tailscale.com/a/demo-login'; }, 600);
    return { ok: true, queued: true };
  } else if (op === 'extras.disconnect') {
    if (b.name !== 'tailscale') return { error: 'storage', hint: 'That extra isn’t available.' };
    const t = m.storage.extras.tailscale;
    t.connected = false; t.enabled = false; t.state = t.installed ? 'installed' : 'not_installed';
    t.auth_url = null; t.error = null;
    return { ok: true, queued: true };
  } else if (op === 'extras.remove') {
    if (b.name !== 'tailscale') return { error: 'storage', hint: 'That extra isn’t available.' };
    m.storage.extroot.busy = null;
    m.storage.extras.tailscale = { installed: false, connected: false, enabled: false,
      state: 'not_installed', auth_url: null, error: null };
    return { ok: true, queued: true };
  } else if (op === 'walkthrough.done') m.walkthrough_done = true;
  else if (op === 'walkthrough.restart') {
    m.walkthrough_done = false; m.uplink_ssid = null; m.state = 'OFFLINE'; m.joining = null;
    m.saved_networks = [];
    m.networks = (m.networks || []).map((n) => ({ ...n, current: false, saved: false, trusted: false }));
  }
  else if (op === 'rename') m.family_name = b.family_name || null;
  else if (op === 'tier.set') m.tier = b.tier;
  else if (op === 'led.set') m.led_night = !!b.night;
  else if (op === 'admin.request') { m.admin = { unlocked: true, seconds_left: 60 }; return { granted: true }; }
  else if (op === 'wifi.password.set') {
    const pw = String(b.password || '');
    if (pw.length < 8 || pw.length > 63 || /[\x00-\x1f\x7f]/.test(pw)) return { error: 'password', hint: 'Wi-Fi passwords must be 8–63 printable characters.' };
    m.wifi_password_set = true; m.wifi_password_rev = (Number(m.wifi_password_rev) || 0) + 1;
  } else if (op === 'wifi.password.clear') {
    m.wifi_password_set = false; m.wifi_password_rev = (Number(m.wifi_password_rev) || 0) + 1;
  } else if (op === 'ota.check') {
    setTimeout(() => { m.ota.last_check = Math.floor(Date.now() / 1000); m.ota.outcome = 'up-to-date'; }, 700);
  } else if (op === 'ota.auto') m.ota.auto = !!b.auto;
  else if (op === 'ota.install') {
    m.ota.busy = 'installing';
    setTimeout(() => { m.ota.busy = null; m.ota.available = null; m.ota.outcome = 'updated'; }, 2500);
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

/* ---------- Wi-Fi password change across the AP link drop ---------- */
function wifiPendingHint(p) {
  if (!p) return '';
  return p.expect
    ? 'Travel Cat is changing its Wi-Fi password. This phone will disconnect — reconnect to Travel Cat’s Wi-Fi with the new password, then open travel.cat again.'
    : 'Travel Cat is turning off its Wi-Fi password. This phone will disconnect — reconnect to Travel Cat’s Wi-Fi with no password, then open travel.cat again.';
}
function wifiRejoinHint(expect) {
  return expect
    ? 'Wi-Fi password is on. Reconnect to Travel Cat’s Wi-Fi with the new password, then open travel.cat again.'
    : 'Wi-Fi is open again. Reconnect to Travel Cat’s Wi-Fi with no password, then open travel.cat again.';
}
function saveWifiPwPending(p) {
  U.wifiPwPending = p;
  try { localStorage.setItem('tc-wifi-pw-pending', JSON.stringify(p)); } catch (err) { /* private mode */ }
}
function clearWifiPwPending() {
  U.wifiPwPending = null;
  try { localStorage.removeItem('tc-wifi-pw-pending'); } catch (err) { /* private mode */ }
}
function wifiPwPendingActive() {
  const p = U.wifiPwPending;
  if (!p) return null;
  if (Date.now() - (Number(p.ts) || 0) > WIFI_PW_PENDING_MS) { clearWifiPwPending(); return null; }
  return p;
}
function loadWifiPwPending() {
  try {
    const raw = localStorage.getItem('tc-wifi-pw-pending');
    if (!raw) return;
    const p = JSON.parse(raw);
    if (!p || (p.op !== 'wifi.password.set' && p.op !== 'wifi.password.clear')
        || typeof p.expect !== 'boolean' || typeof p.rev !== 'number' || typeof p.ts !== 'number'
        || Date.now() - p.ts > WIFI_PW_PENDING_MS) {
      localStorage.removeItem('tc-wifi-pw-pending');
      return;
    }
    U.wifiPwPending = p;
  } catch (err) { /* private mode / bad JSON */ }
}
function setWifiRejoin(expect) {
  const r = { expect: !!expect, ts: Date.now() };
  U.wifiRejoin = r;
  try { localStorage.setItem('tc-wifi-pw-rejoin', JSON.stringify(r)); } catch (err) { /* private mode */ }
}
function clearWifiRejoin() {
  U.wifiRejoin = null;
  try { localStorage.removeItem('tc-wifi-pw-rejoin'); } catch (err) { /* private mode */ }
}
function wifiRejoinActive() {
  const r = U.wifiRejoin;
  if (!r) return null;
  if (Date.now() - (Number(r.ts) || 0) > WIFI_REJOIN_MS) { clearWifiRejoin(); return null; }
  return r;
}
function loadWifiRejoin() {
  try {
    const raw = localStorage.getItem('tc-wifi-pw-rejoin');
    if (!raw) return;
    const r = JSON.parse(raw);
    if (!r || typeof r.expect !== 'boolean' || typeof r.ts !== 'number' || Date.now() - r.ts > WIFI_REJOIN_MS) {
      localStorage.removeItem('tc-wifi-pw-rejoin');
      return;
    }
    U.wifiRejoin = r;
  } catch (err) { /* private mode / bad JSON */ }
}
function loadScanAsked() {   // when this phone last asked the cat to look for networks: the knock is worth remembering
  try { U.scanAskedAt = Number(localStorage.getItem('tc-net-scan-at')) || 0; } catch (err) { /* storage unavailable */ }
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

async function api(op, body, extraHeaders) {
  if (S.demo) {
    const data = mockApi(op, body);
    if (data && data.error) {
      const e = new Error(data.error); e.code = data.error; e.data = data; throw e;
    }
    return data;
  }
  const opts = op === 'state'
    ? { method: 'GET', cache: 'no-store' }
    : { method: 'POST', cache: 'no-store', headers: { 'Content-Type': 'application/json', ...(extraHeaders || {}) }, body: JSON.stringify(body || {}) };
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

function normalizeStorage(raw) {
  const base = freshStorage();
  const s = raw && typeof raw === 'object' ? raw : {};
  const ex = s.extroot && typeof s.extroot === 'object' ? s.extroot : {};
  const extras = s.extras && typeof s.extras === 'object' ? s.extras : {};
  const ts = extras.tailscale && typeof extras.tailscale === 'object' ? extras.tailscale : {};
  const ag = extras.adguardhome && typeof extras.adguardhome === 'object' ? extras.adguardhome : {};
  const states = ['none', 'offer', 'formatting', 'reboot_required', 'active', 'missing', 'error'];
  const tsStates = ['not_installed', 'installed', 'connecting', 'needs_login', 'connected', 'error'];
  const tsState = tsStates.includes(ts.state) ? ts.state
    : ts.connected ? 'connected' : ts.installed ? 'installed' : 'not_installed';
  const installed = ts.installed === true || tsState === 'installed'
    || tsState === 'needs_login' || tsState === 'connected';
  const connected = ts.connected === true || tsState === 'connected';
  const enabled = ts.enabled === true || connected || tsState === 'connecting' || tsState === 'needs_login';
  const authUrl = typeof ts.auth_url === 'string' && ts.auth_url ? ts.auth_url
    : (typeof ts.login_url === 'string' && ts.login_url ? ts.login_url : null);
  const qr = typeof ts.qr === 'string' && ts.qr ? ts.qr
    : (typeof ts.qr_url === 'string' && ts.qr_url ? ts.qr_url
    : (typeof ts.qr_data === 'string' && ts.qr_data ? ts.qr_data : null));
  const libRaw = s.library && typeof s.library === 'object' ? s.library : {};
  const libBase = freshLibrary();
  const libModes = ['none', 'offer', 'active', 'formatting', 'missing', 'paused', 'error'];
  const lscan = libRaw.scan && typeof libRaw.scan === 'object' ? libRaw.scan : {};
  const lsvc = libRaw.services && typeof libRaw.services === 'object' ? libRaw.services : {};
  const lib = {
    mode: libModes.includes(libRaw.mode) ? libRaw.mode : libBase.mode,
    configured: !!libRaw.configured,
    mounted: !!libRaw.mounted,
    device: typeof libRaw.device === 'string' && libRaw.device ? libRaw.device : null,
    model: typeof libRaw.model === 'string' && libRaw.model ? libRaw.model : null,
    size: Math.max(0, Number(libRaw.size) || 0),
    total: Math.max(0, Number(libRaw.total) || 0),
    used: Math.max(0, Number(libRaw.used) || 0),
    free: Math.max(0, Number(libRaw.free) || 0),
    files: Math.max(0, Number(libRaw.files) || 0),
    photos: Math.max(0, Number(libRaw.photos) || 0),
    songs: Math.max(0, Number(libRaw.songs) || 0),
    videos: Math.max(0, Number(libRaw.videos) || 0),
    other: Math.max(0, Number(libRaw.other) || 0),
    truncated: !!libRaw.truncated,
    password_set: !!libRaw.password_set,
    dlna: libRaw.dlna !== false,
    share: typeof libRaw.share === 'string' && libRaw.share ? libRaw.share : 'TravelCat',
    dlna_name: typeof libRaw.dlna_name === 'string' && libRaw.dlna_name ? libRaw.dlna_name : 'Travel Cat Library',
    scan: { state: lscan.state === 'scanning' ? 'scanning' : 'idle', last: Math.max(0, Number(lscan.last) || 0) },
    services: {
      smb: !!lsvc.smb, dlna: !!lsvc.dlna, webdav: !!lsvc.webdav,
      smb_addr: typeof lsvc.smb_addr === 'string' ? lsvc.smb_addr : 'travel.cat',
      webdav_addr: typeof lsvc.webdav_addr === 'string' ? lsvc.webdav_addr : 'http://travel.cat:8081/dav',
    },
    busy: libRaw.busy === 'format' ? 'format' : null,
    error: typeof libRaw.error === 'string' && libRaw.error ? libRaw.error : null,
    upload_error: typeof libRaw.upload_error === 'string' && libRaw.upload_error ? libRaw.upload_error : null,
  };
  return {
    present: !!s.present,
    device: typeof s.device === 'string' && s.device ? s.device : null,
    model: typeof s.model === 'string' && s.model ? s.model : null,
    size: Math.max(0, Number(s.size) || 0),
    degraded: !!s.degraded,
    library: lib,
    extroot: {
      configured: !!ex.configured,
      active: !!ex.active,
      state: states.includes(ex.state) ? ex.state : base.extroot.state,
      label: typeof ex.label === 'string' ? ex.label : base.extroot.label,
      uuid: typeof ex.uuid === 'string' && ex.uuid ? ex.uuid : null,
      free: Math.max(0, Number(ex.free) || 0),
      error: typeof ex.error === 'string' && ex.error ? ex.error : null,
      busy: ex.busy === 'format' || ex.busy === 'install' ? ex.busy : null,
    },
    extras: {
      tailscale: {
        installed, connected, enabled, state: tsState, auth_url: authUrl,
        error: typeof ts.error === 'string' && ts.error ? ts.error : null, qr,
      },
      adguardhome: { installed: !!ag.installed, running: !!ag.running },
    },
  };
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
  if (typeof S.state.protection !== 'string') S.state.protection = 'paused';
  if (incoming.ota && typeof incoming.ota === 'object') S.state.ota = { ...freshOta(), ...incoming.ota };
  else if (!S.state.ota || typeof S.state.ota !== 'object') S.state.ota = freshOta();
  if (!Array.isArray(S.state.saved_networks)) S.state.saved_networks = [];
  const adminIn = incoming && incoming.admin && typeof incoming.admin === 'object' ? incoming.admin : null;
  if (adminIn) {
    S.state.admin = {
      unlocked: !!adminIn.unlocked,
      seconds_left: Math.max(0, Math.round(Number(adminIn.seconds_left) || 0)),
    };
  } else if (!S.state.admin || typeof S.state.admin !== 'object') {
    S.state.admin = { unlocked: false, seconds_left: 0 };
  }
  S.state.wifi_password_set = !!S.state.wifi_password_set;
  S.state.wifi_password_rev = Math.max(0, Math.round(Number(S.state.wifi_password_rev) || 0));
  if (U.ledPending) {
    if (!!S.state.led_night === U.ledPending.night) U.ledPending = null;
    else if (Date.now() - U.ledPending.at < 6000) S.state.led_night = U.ledPending.night;
    else U.ledPending = null;
  }
  if (U.tierPending) {   // Advanced is being switched on behind its sheet: a poll from before the engine applied it must not snap the radio back
    if (S.state.tier === U.tierPending.tier) U.tierPending = null;
    else if (Date.now() - U.tierPending.at < ADMIN_APPLY_MS + 2000) S.state.tier = U.tierPending.tier;
    else U.tierPending = null;
  }
  const blIn = (incoming && incoming.blocklist && typeof incoming.blocklist === 'object')
    ? incoming.blocklist : (S.state.blocklist || {});
  S.state.blocklist = { active: false, source: 'off', entries: 0, updated: 0, busy: false, error: null, ...blIn };
  const vpnIn = (incoming && incoming.vpn && typeof incoming.vpn === 'object')
    ? incoming.vpn : (S.state.vpn || {});
  const actionIn = (incoming && incoming.vpn && incoming.vpn.action) || vpnIn.action || {};
  S.state.vpn = { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null, profiles: [],
    ...vpnIn, action: { id: null, type: null, status: 'idle', profile_id: null, error: null, ...actionIn } };
  if (!Array.isArray(S.state.vpn.profiles)) S.state.vpn.profiles = [];
  S.state.storage = normalizeStorage(S.state.storage);
  const lib = S.state.storage.library;
  const lsig = [lib.mode, lib.files, lib.photos, lib.songs, lib.videos, lib.other, lib.truncated, lib.scan.last, lib.password_set, lib.dlna].join('|');
  if (lsig !== U.lib.indexSig) { U.lib.indexSig = lsig; U.lib.indexDirty = true; }
  S.loaded = true;
  S.connLost = false;
  U.lostSince = 0;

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
      toast(JOIN_FAILED_COPY, 3600);
    }
  }

  const wpPend = wifiPwPendingActive();
  if (wpPend && (Number(S.state.wifi_password_rev) || 0) > (Number(wpPend.rev) || 0)) {
    const live = !!U.wifiPwInitiated;
    const expect = !!wpPend.expect;
    clearWifiPwPending();
    if (live) {
      setWifiRejoin(expect);
      if (U.sheet && U.sheet.type === 'wifi-password-wait') {
        setText($('#sheet-title'), expect ? 'Wi-Fi password is on' : 'Wi-Fi is open again');
        const sb = $('#sheet-body');
        if (sb) sb.replaceChildren(
          el('p', { class: 'sheet-text' }, wifiRejoinHint(expect)),
          el('p', { class: 'sheet-text' }, 'The Wi-Fi name stays the same.'));
        const sa = $('#sheet-actions');
        if (sa) {
          sa.replaceChildren();
          const done = el('button', { type: 'button', class: 'btn btn-primary' }, 'Done');
          done.addEventListener('click', closeSheet);
          sa.append(done);
        }
      } else {
        toast(wifiRejoinHint(expect), 5000);
      }
    } else {
      toast(expect ? 'Wi-Fi password is updated.' : 'Wi-Fi is open again.', 3200);
    }
  }
  if (!U.wifiPwInitiated) {
    const rj = wifiRejoinActive();
    if (rj) {
      clearWifiRejoin();
      toast(rj.expect ? 'Back on the new Wi-Fi password.' : 'Back on open Wi-Fi.', 2600);
    }
  }

  if (U.rebooting) {
    const elapsed = Date.now() - U.rebootAt;
    const reset = typeof incoming.uptime === 'number' && incoming.uptime < (U.uptimeBefore || 0);
    if ((U.sawOffline && elapsed > 2500) || (reset && elapsed > 1500) || elapsed > 45000) {
      U.rebooting = false;
      toast('Travel Cat is back.', 2200);
    }
  }
  if (U.scanningUntil && Date.now() > U.scanningUntil) U.scanningUntil = 0;
}

/* ---------- polling ---------- */
let pollTimer = 0;
let ticking = false;
function pollDelay() {
  const vpn = S.state.vpn || {};
  const ex = (S.state.storage && S.state.storage.extroot) || {};
  return (U.pendingJoin || U.joinRetry || U.wtDoneAt || U.wifiPwPending || S.state.joining
    || U.protUpdating || U.protMsg || U.vpnActionBusy
    || (S.state.blocklist && S.state.blocklist.busy)
    || (vpn.action && vpn.action.status === 'busy')
    || vpn.busy || vpn.state === 'connecting' || (vpn.active && !vpn.connected)
    || ex.busy || U.storageEnableAt || U.tailscalePendingAt
    || (U.sheet && U.sheet.type === 'storage' && U.storageAdmin && U.storageAdmin.phase)
    || (S.state.storage && S.state.storage.library && (S.state.storage.library.mode === 'formatting' || S.state.storage.library.busy === 'format'))
    || (U.sheet && U.sheet.type === 'library' && U.lib.admin && U.lib.admin.phase)) ? JOIN_POLL_MS : POLL_MS;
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
    if (wasLost && !U.rebooting) toast('Back in touch with Travel Cat.', 1800);
    // retry a lost/queued completion write until the engine confirms it
    if (!serverWtDone && wtPending() && !U.wtPosting && Date.now() - U.wtPostAt > 1200) sendWalkthroughDone();
    // retry a join POST lost to the AP drop (idempotent on the engine)
    if (U.joinRetry && !U.joinPosting && Date.now() - U.joinPostAt > 1200) flushJoinRetry();
    // retry a Wi-Fi password POST lost to the AP reload (deterministic + revision-checked)
    const wp = wifiPwPendingActive();
    if (wp && !wp.posted && !U.wifiPwPosting && Date.now() - U.wifiPwPostAt > 1200) flushWifiPwRetry();
    render();
    maybeOpenWalkthrough();
    if (U.route === 'library') {
      const lv = libraryView(S.state);
      if (lv.mode === 'active' && libIndexStale()) loadLibraryIndex();
    }
  } catch (err) {
    if (err && err.offline) {
      if (!S.connLost) U.lostSince = Date.now();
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
  renderProtection(st);
  renderVpn(st);
  renderNetworks(st);
  renderDns(st);
  renderSettings(st);
  renderStorage(st);
  renderLibrary(st);
  renderLibraryHome(st);
  renderPlayer();
  renderInstall();
  renderExtrasOffers(st);
  renderUpdateBanner(st);
  renderConn();
  renderUpdateSheet();
  renderStorageSheet();
  renderLibrarySheet();
  renderLibrarySettingsSheet();
  loadExtras(st);
  if (typeof window.extrasRender === 'function') window.extrasRender(st);
}

// An installed extra may bring a page script of its own, served from its signed bundle at
// /travelcat/extras/<name>/extra.js. Each is loaded once, whatever it draws is its own business, and
// nothing about any extra is in this file: it draws through extrasRender and may register a screen,
// and extrasRoute hands that screen the whole of its path ("", "guide", "source/p1"), so it can have pages.
const extrasLoaded = new Set();
function loadExtras(st) {
  const channel = st && st.extras_channel;
  const list = channel && Array.isArray(channel.installed) ? channel.installed : [];
  for (const x of list) {
    const name = x && x.name;
    if (!x || x.missing || typeof name !== 'string' || !/^[a-z][a-z0-9_-]{0,31}$/.test(name)) continue;
    if (extrasLoaded.has(name)) continue;
    extrasLoaded.add(name);
    const s = el('script', { src: `/travelcat/extras/${name}/extra.js?v=${encodeURIComponent(String(x.version || ''))}` });
    s.addEventListener('error', () => extrasLoaded.delete(name), { once: true });   // it may come back with the next state
    document.head.append(s);
  }
}

// The extras channel lists what this Travel Cat could add (state.extras_channel.available). An entry that is not
// installed yet, or one with a newer version, is offered here as one calm row; installing is one ungated call, and
// once the state reports it installed loadExtras brings its own page script, so nothing about the extra is in this file.
const EXTRAS_NAME = /^[a-z][a-z0-9_-]{0,31}$/;
function extrasOffers(st) {
  const ch = st && st.extras_channel;
  const list = ch && Array.isArray(ch.available) ? ch.available : [];
  const seen = new Set();
  const out = [];
  for (const x of list) {
    const name = x && x.name;
    if (!x || x.missing || typeof name !== 'string' || !EXTRAS_NAME.test(name) || seen.has(name)) continue;
    const update = x.installed === true && x.update === true;
    if (!update && x.installed !== false) continue;
    seen.add(name);
    out.push({
      name, update,
      version: typeof x.version === 'string' ? x.version : '',
      title: typeof x.title === 'string' && x.title ? x.title
        : name.charAt(0).toUpperCase() + name.slice(1).replace(/[-_]/g, ' '),
      size: Math.max(0, Number(x.size) || 0),
    });
  }
  return out;
}
const installedExtra = (st, name) => {
  const ch = st && st.extras_channel;
  return ((ch && Array.isArray(ch.installed) ? ch.installed : []).find((x) => x && x.name === name)) || null;
};
function renderExtrasOffers(st) {
  const box = $('#extras-offers');
  const rows = $('#extras-offer-rows');
  if (!box || !rows) return;
  const offers = extrasOffers(st);
  const online = st.state === 'ONLINE';
  setHidden(box, offers.length === 0);
  if (!offers.length) { rows.replaceChildren(); return; }
  setText($('#extras-offers-title'), offers.some((o) => o.update) ? 'An extra is ready to update' : 'A new extra for Travel Cat');
  for (const o of offers) {
    let row = document.getElementById(`offer-${o.name}`);
    if (!row) {
      row = el('div', { class: 'row static-row extras-offer', id: `offer-${o.name}` },
        el('span', { class: 'row-main' },
          el('span', { class: 'row-label' }),
          el('span', { class: 'row-sub2 offer-meta' }),
          el('span', { class: 'row-sub2 offer-warn', hidden: '' })),
        el('button', { class: 'btn btn-primary', type: 'button' }));
      row.lastChild.addEventListener('click', () => installExtra(o.name, o.update));
      rows.append(row);
    }
    const btn = row.lastChild;
    const meta = row.querySelector('.offer-meta');
    const warn = row.querySelector('.offer-warn');
    const busy = !!U.extrasOffer && U.extrasOffer.name === o.name;
    const size = o.size ? ` · ${formatBytes(o.size)}` : '';
    setText(row.querySelector('.row-label'), o.title);
    setText(meta, busy ? 'Downloading — takes a moment'
      : `${o.update ? 'Version' : 'New extra · version'} ${o.version}${size}`);
    let note = !busy && U.extrasOfferError && U.extrasOfferError.name === o.name ? U.extrasOfferError.text : '';
    if (!busy && !online) note = note || 'Connect Travel Cat to the internet first.';
    setText(btn, busy ? (o.update ? 'Updating…' : 'Installing…') : (o.update ? 'Update' : 'Install'));
    btn.disabled = busy || !online;
    btn.setAttribute('aria-label', `${o.update ? 'Update' : 'Install'} ${o.title}`);
    setText(warn, note);
    setHidden(warn, !note);
  }
  for (const r of Array.from(rows.children)) {
    if (!offers.some((o) => `offer-${o.name}` === r.id)) r.remove();
  }
}
async function installExtra(name, update) {
  if (U.extrasOffer || S.state.state !== 'ONLINE') return;
  const was = installedExtra(S.state, name);
  U.extrasOffer = { name };
  U.extrasOfferError = null;
  renderExtrasOffers(S.state);
  try {
    await api('extras.install', { name, confirm: true });
    // the cat accepted it: stay busy until a state shows it (the page's own poll draws the rest), but never all day
    // (for an update: until the installed entry carries a version other than the one the page is running)
    const unchanged = () => { const x = installedExtra(S.state, name); return !x || (!!was && x.version === was.version); };
    for (let i = 0; i < 14 && unchanged(); i++) {
      await new Promise((done) => setTimeout(done, 1500));
      try { applyState(await api('state')); } catch (err) { /* try again */ }
    }
    const now = installedExtra(S.state, name);
    // an updated extra brings a new page script: start the page again so the new version is the one that runs
    if (update && now && was && now.version !== was.version) { location.reload(); return; }
  } catch (err) {
    const hint = err && err.data && typeof err.data.hint === 'string' ? err.data.hint : '';
    U.extrasOfferError = {
      name,
      text: err && err.code === 'online' ? 'No internet — connect Travel Cat to the internet first.'
        : (String(hint || (err && err.message) || '').trim().replace(/[.!]+$/, '') || 'It didn’t install') + ' — try again.',
    };
  }
  U.extrasOffer = null;
  renderExtrasOffers(S.state);
}
function renderStatus(st) {
  const card = $('#status-card');
  const pill = $('#status-pill');
  const action = $('#status-action');
  const recheck = $('#portal-recheck');
  const actions = $('#status-actions');
  let cls = 'pill pill-offline', pillText = 'Starting…', tone = 'loading';
  let mascot = 'cat-offline', title = 'Waking up…', sub = 'Talking to your cat…';

  // how long the cat has been associated without internet, from its own state: the quiet card's way out
  // appears after a while, however long this app itself has been open
  if (st.state === 'ASSOCIATED' && !S.connLost) { if (!U.assocSince) U.assocSince = Date.now(); } else U.assocSince = 0;

  if (!S.loaded && !S.demo && !S.connLost && !U.rebooting) {
    // loading defaults
  } else if (U.rebooting) {
    tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'Restarting…'; mascot = 'cat-associated';
    title = 'Back in a moment'; sub = 'Travel Cat is restarting — this usually takes about 30 seconds.';
  } else if (S.connLost) {
    tone = 'offline'; cls = 'pill pill-offline'; pillText = 'Reconnecting…'; mascot = 'cat-offline';
    title = "Can't reach Travel Cat";
    sub = scanKnocked() ? SCAN_COPY
      : 'Checking again automatically — hang tight.'
        + (Date.now() - U.lostSince >= LOST_HINT_MS ? ` Make sure your phone is connected to ${catName(st)}’s Wi-Fi.` : '');
  } else {
    const joinTarget = st.joining || U.pendingJoin || null;
    const joinedNow = joinTarget && (st.state === 'ONLINE' || st.state === 'PORTAL') && st.uplink_ssid === joinTarget;
    if (joinTarget && !joinedNow) {
      tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'Connecting…'; mascot = 'cat-associated';
      title = 'Connecting…'; sub = `Trying “${joinTarget}” — the cat is getting the internet ready.`;
    } else if (st.state === 'ONLINE') {
      tone = 'online'; cls = 'pill pill-online'; pillText = 'Online'; mascot = 'cat-happy'; title = 'Online';
      const who = st.family_name ? `the ${st.family_name}` : 'everyone here';
      sub = st.uplink_ssid ? `Sharing “${st.uplink_ssid}” with ${who}.` : 'Sharing the internet from the network cable.';
    } else if (st.state === 'PORTAL') {
      tone = 'portal'; cls = 'pill pill-portal'; pillText = 'Sign in needed'; mascot = 'cat-portal';
      title = 'Almost there'; sub = 'This network wants a quick sign-in.';
    } else if (st.state === 'ASSOCIATED') {
      tone = 'assoc'; cls = 'pill pill-assoc'; pillText = 'No internet yet'; mascot = 'cat-associated';
      title = 'Connected, but quiet';
      sub = st.uplink_ssid ? `Joined “${st.uplink_ssid}” — waiting for the internet.` : 'Connected by cable — waiting for the internet.';
    } else if (U.joinFailed) {
      tone = 'offline'; cls = 'pill pill-offline'; pillText = 'No network'; mascot = 'cat-portal';
      title = 'Couldn’t join';
      sub = `Check the password for “${U.joinFailed}”, or this network uses a sign-in or security type Travel Cat can’t use.`;
    } else {
      tone = 'offline'; cls = 'pill pill-offline'; pillText = 'No network'; mascot = 'cat-offline';
      title = 'Not connected'; sub = 'Pick a network to get Travel Cat online.';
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
  // the quiet card is where a network that cannot be used lands: once it has lasted a while, it offers the
  // way out the offline card always had
  const isQuietLong = ready && !joining && st.state === 'ASSOCIATED' && Date.now() - U.assocSince >= QUIET_ACTION_MS;
  setHidden(action, !(isPortal || isOffline || isQuietLong));
  if (isPortal) {
    setText(action, 'Finish sign-in');
    action.dataset.act = 'portal';
  } else if (isOffline || isQuietLong) {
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
  const degraded = !!(st.storage && st.storage.degraded === true);
  const db = $('#degraded-banner');
  if (db) setHidden(db, !degraded);
  setText($('#unit-name'), st.display_name || 'Travel Cat');
  setText($('#unit-fineprint'), `${st.display_name || 'Travel Cat'} · travel.cat`);
  const joining = st.joining || U.pendingJoin;
  setText($('#row-net-value'), joinRowValue(joining, st.uplink_ssid));
  setText($('#row-set-value'), tierLabel(st.tier));
  setText($('#row-protection-value'), protectionInfo(st).rowValue);
  setText($('#row-vpn-value'), vpnRowValue(st));
}
function joinRowValue(joining, uplink) {
  if (joining && uplink !== joining) return 'Connecting…';
  return uplink || 'None';
}

function formatCount(n) {
  const v = Math.max(0, Math.round(Number(n) || 0));
  return String(v).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
}

function formatWhen(epoch) {
  const t = Number(epoch) || 0;
  if (!t) return '';
  const d = new Date(t * 1000);
  if (Number.isNaN(d.getTime())) return '';
  const mins = Math.max(0, Math.round((Date.now() - d.getTime()) / 60000));
  if (mins < 1) return 'just now';
  if (mins < 60) return `${mins} min ago`;
  if (mins < 24 * 60) return `${Math.round(mins / 60)} h ago`;
  try { return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' }); }
  catch (err) { return d.toISOString().slice(0, 10); }
}

function protectionInfo(st) {
  const prot = st.protection || (st.state === 'ONLINE' ? (st.uplink_trusted ? 'lenient' : 'strict') : 'paused');
  const bl = st.blocklist || {};
  const entries = Number(bl.entries) || 0;
  const source = bl.source || 'off';
  const ssid = st.uplink_ssid || 'this network';
  const listLabel = source === 'live' ? `Live list · ${formatCount(entries)} sites`
    : source === 'fallback' ? `Built-in backup · ${formatCount(entries)} sites` : 'Off';
  const listSub = source === 'live' ? 'Updated automatically every day'
    : source === 'fallback' ? 'The full list is downloading in the background'
    : prot === 'lenient' ? 'Turned off for your trusted home network'
    : 'Turns on for untrusted networks';
  if (prot === 'strict') {
    return {
      tone: 'strict', badge: 'Strict ON', rowValue: 'Strict ON',
      headline: 'Protection is ON',
      summary: `Blocking known spyware, malware, ads, trackers and phishing on “${ssid}”.`,
      detail: entries ? `${formatCount(entries)} known bad sites are blocked before they load.` : 'The protection list is switching on.',
      listValue: listLabel, listSub,
    };
  }
  if (prot === 'lenient') {
    return {
      tone: 'lenient', badge: 'Home · lighter', rowValue: 'Home · lighter',
      headline: 'Home network — lighter protection',
      summary: `“${ssid}” is marked as home, so the blocklist is off for faster browsing.`,
      detail: 'The DNS lock stays on; only the blocklist is relaxed for a home network you trust.',
      listValue: 'Off on home network', listSub: 'Set this network to Strict to turn filtering back on',
    };
  }
  return {
    tone: 'paused', badge: 'Paused', rowValue: 'Paused',
    headline: 'Protection is paused',
    summary: st.state === 'PORTAL' ? 'Paused while you finish signing in to this network.'
      : st.state === 'ONLINE' ? 'Travel Cat is online, but protection is waiting for the next connection.'
      : 'Travel Cat isn’t connected yet. Protection turns on automatically on public or untrusted Wi-Fi.',
    detail: 'Captive sign-in pages and offline networks are never filtered, so you can always sign in.',
    listValue: source === 'off' ? 'Off until online' : listLabel,
    listSub: source === 'off' ? 'Turns on automatically when online on an untrusted network' : listSub,
  };
}

function renderProtection(st) {
  const p = protectionInfo(st);
  const card = $('#prot-card');
  if (card && card.dataset.tone !== p.tone) card.dataset.tone = p.tone;
  setText($('#prot-badge'), p.badge);
  setText($('#prot-headline'), p.headline);
  setText($('#prot-summary'), p.summary);
  setText($('#prot-detail'), p.detail);
  setText($('#prot-list-value'), p.listValue);
  setText($('#prot-list-sub'), p.listSub);
  const bl = st.blocklist || {};
  const updated = Number(bl.updated) || 0;
  const updEl = $('#prot-updated');
  if (updEl) {
    let when = updated > 0 ? `Last updated ${formatWhen(updated)}.` : 'Last updated never.';
    if (bl.source === 'live') when += ' Travel Cat checks for a newer list every day.';
    else if (bl.source === 'fallback') when += ' Using the built-in backup list until the full list downloads.';
    setText(updEl, when);
    setHidden(updEl, false);
  }
  const msgText = U.protMsg || (bl.busy ? 'Checking for a newer list — it updates in the background.' : '');
  const msg = $('#prot-msg');
  setHidden(msg, !msgText);
  if (msgText) setText(msg, msgText);
  const errText = U.protErr || (bl.error ? String(bl.error) : '');
  const err = $('#prot-err');
  setHidden(err, !errText);
  if (errText) setText(err, errText);
  const btn = $('#btn-blocklist-update');
  if (btn) {
    const busy = !!U.protUpdating || !!bl.busy;
    btn.disabled = busy;
    setText(btn, busy ? (bl.busy ? 'Updating…' : 'Checking…') : 'Update blocklist now');
  }
}

async function updateBlocklist() {
  if (U.protUpdating) return;
  U.protUpdating = true;
  U.protErr = '';
  U.protMsg = '';
  renderProtection(S.state);
  try {
    await api('blocklist.update', {});
    U.protMsg = 'Checking for a newer list — it updates in the background.';
    if (S.state.blocklist) S.state.blocklist.busy = true;
    renderProtection(S.state);
    clearTimeout(U.protMsgTimer);
    U.protMsgTimer = setTimeout(() => {
      U.protMsg = '';
      renderProtection(S.state);
    }, 6000);
    tick();
    schedulePoll(400);
  } catch (err) {
    U.protErr = err && (err.offline || err.code === 'offline')
      ? 'Can’t reach Travel Cat right now — try again in a moment.'
      : 'Couldn’t start the blocklist update — try again.';
  } finally {
    U.protUpdating = false;
    renderProtection(S.state);
  }
}

function countryName(code) {
  if (!code) return '';
  const c = String(code).toLowerCase();
  return COUNTRY_NAMES[c] || c.toUpperCase();
}

function vpnUiState(st) {
  const vpn = st.vpn || {};
  const profiles = Array.isArray(vpn.profiles) ? vpn.profiles : [];
  const activeProf = profiles.find((p) => p.id === vpn.active) || null;
  let state = vpn.state;
  if (state !== 'connected' && state !== 'connecting' && state !== 'error' && state !== 'off') {
    state = vpn.connected ? 'connected' : activeProf ? 'connecting' : (vpn.error ? 'error' : 'off');
  }
  return { vpn, profiles, activeProf, state };
}

function vpnRowValue(st) {
  const { vpn, activeProf, state } = vpnUiState(st);
  if (vpn.busy) return 'Working…';
  if (state === 'connected' && activeProf) {
    const c = countryName(activeProf.country);
    return c ? `On · ${c}` : 'Connected';
  }
  if (state === 'connecting' && activeProf) return 'Connecting…';
  if (state === 'error' || (vpn.error && !activeProf)) return 'Check VPN';
  return 'Off';
}

function vpnErrorText(raw) {
  const s = String(raw || '');
  if (!s) return '';
  if (/account number was not accepted|account does not exist/i.test(s)) {
    return 'Mullvad didn’t accept that account number. Check the 16 digits on your Mullvad account page and try again.';
  }
  if (/16-digit|account number/i.test(s)) {
    return 'That account number doesn’t look right. Enter the 16 digits from your Mullvad account page.';
  }
  if (/Could not fetch Mullvad|relay|No Mullvad server/i.test(s)) {
    return 'Couldn’t reach Mullvad to pick a server. Check Travel Cat’s internet connection, then try again.';
  }
  if (/did not connect in time|check the VPN details/i.test(s)) {
    return 'The VPN didn’t connect in time. Check the VPN details or try another server, then try again.';
  }
  if (/profile is missing/i.test(s)) {
    return 'Travel Cat couldn’t find that VPN profile — it may have been removed. Forget it and add it again.';
  }
  if (/name is not valid|keep it short/i.test(s)) {
    return 'That VPN name is too long or has characters that aren’t allowed. Keep it short and try again.';
  }
  if (/Could not read that VPN file/i.test(s)) return 'Couldn’t read that VPN file — try again.';
  if (/could not be imported/i.test(s)) {
    return 'That VPN file couldn’t be imported. Check it’s the complete WireGuard .conf from your home router.';
  }
  if (/not a valid WireGuard|valid private key|server key|pre-shared|valid address|AllowedIPs|endpoint|has no server|bad-line|many-peers|unknown-section/i.test(s)) {
    return 'That VPN file doesn’t look complete. Paste the whole WireGuard .conf file from your home router and try again.';
  }
  if (/too (large|big)/i.test(s)) return 'That file is too big to be a WireGuard config.';
  if (/tools missing/i.test(s)) return 'This Travel Cat firmware doesn’t include the VPN tools yet — reflash the latest image.';
  if (/incomplete (Mullvad|configuration)/i.test(s)) return 'Mullvad sent an incomplete setup. Please try again.';
  if (/Could not generate VPN key/i.test(s)) return 'Travel Cat couldn’t create a VPN key — try again.';
  return 'Couldn’t finish that VPN step — check the details and try again.';
}

function providerLabel(p) {
  return p.provider === 'mullvad' ? 'Mullvad' : 'WireGuard';
}

function renderVpn(st) {
  const { vpn, profiles, activeProf, state } = vpnUiState(st);
  const failedId = vpn.failed_id || null;
  const failedProf = failedId ? profiles.find((p) => p.id === failedId) : null;
  const errReason = vpn.error ? vpnErrorText(vpn.error) : '';
  setText($('#row-vpn-value'), vpnRowValue(st));

  const card = $('#vpn-card');
  const isErr = state === 'error' || (!!vpn.error && !activeProf);
  const tone = vpn.busy ? 'wait'
    : state === 'connected' && activeProf ? 'strict'
    : isErr ? 'error'
    : (state === 'connecting' && activeProf) ? 'wait' : 'off';
  if (card && card.dataset.tone !== tone) card.dataset.tone = tone;
  let badge = 'Off', headline = 'VPN is off';
  let summary = 'No VPN is protecting your connection right now.';
  let kill = 'Kill switch: when a VPN is on, Travel Cat blocks the internet if it drops — nothing leaks.';
  if (vpn.busy) {
    badge = 'Working…'; headline = 'Talking to Mullvad…';
    summary = 'Setting up your Mullvad VPN — this takes a few seconds.';
  } else if (state === 'connected' && activeProf) {
    badge = 'Connected'; headline = 'VPN is on';
    const c = countryName(activeProf.country);
    summary = `Connected via ${activeProf.name}${c ? ' · ' + c : ''}${activeProf.endpoint ? ' — ' + activeProf.endpoint : ''}.`;
    kill = 'Kill switch is on: if the VPN drops, Travel Cat blocks the internet so nothing leaks.';
  } else if (state === 'connecting' && activeProf) {
    badge = 'Connecting…'; headline = 'Connecting VPN…';
    summary = `Bringing up “${activeProf.name}”${activeProf.endpoint ? ' via ' + activeProf.endpoint : ''}.`;
    kill = 'Kill switch is on while this VPN connects — if it drops, Travel Cat blocks the internet.';
  } else if (isErr) {
    kill = 'Kill switch is off while no VPN is connected — your internet is working normally.';
    if (failedId) {
      badge = 'Not connected'; headline = 'Couldn’t connect';
      const fname = failedProf ? (failedProf.name || failedProf.id) : failedId;
      summary = `“${fname}” — ${errReason || 'The VPN didn’t connect in time. Check the VPN details and try again.'}`;
    } else {
      badge = 'Needs attention'; headline = 'VPN needs attention';
      summary = vpnErrorText(vpn.error);
    }
  }
  setText($('#vpn-badge'), badge);
  setText($('#vpn-headline'), headline);
  setText($('#vpn-summary'), summary);
  setText($('#vpn-kill'), kill);

  const bannerErr = U.vpnErr || (!isErr && vpn.error ? vpnErrorText(vpn.error) : '');
  const errEl = $('#vpn-error');
  setHidden(errEl, !bannerErr);
  if (bannerErr) setText(errEl, bannerErr);

  const heading = $('#vpn-saved-heading');
  const empty = $('#vpn-empty');
  setHidden(heading, profiles.length === 0);
  setHidden(empty, profiles.length > 0);

  const sig = JSON.stringify([U.vpnActionBusy, vpn.state, vpn.failed_id, String(vpn.error || ''),
    profiles.map((p) => [p.id, p.name, p.provider, p.active, p.connected, p.endpoint, p.country]),
    vpn.active, vpn.connected]);
  if (U.vpnSig === sig) return;
  U.vpnSig = sig;
  const list = $('#vpn-profiles');
  if (!list) return;
  list.replaceChildren();
  for (const p of profiles) {
    const failed = isErr && failedId === p.id;
    const isActive = !isErr && (p.active === true || vpn.active === p.id);
    const isConnected = isActive && (vpn.connected === true || p.connected === true);
    const cardEl = el('div', { class: 'vpn-profile' + (isActive ? ' active' : '') + (failed ? ' bad' : ''), 'data-vpn-id': p.id });
    const status = el('span', { class: 'vpn-status' + (isConnected ? ' on' : failed ? ' bad' : isActive ? ' wait' : '') },
      isActive ? (isConnected ? 'Connected' : 'Connecting…') : failed ? 'Didn’t connect' : 'Off');
    cardEl.append(el('div', { class: 'vpn-head' },
      el('span', { class: 'vpn-name' }, p.name || p.id),
      el('span', { class: 'vpn-provider' }, providerLabel(p)),
      status));
    const c = countryName(p.country);
    const metaBits = [c, p.endpoint || ''].filter(Boolean);
    cardEl.append(el('div', { class: 'vpn-meta' }, metaBits.length ? metaBits.join(' · ') : 'No server details yet'));
    if (failed) {
      cardEl.append(el('p', { class: 'vpn-profile-err', role: 'alert' },
        errReason || 'The VPN didn’t connect in time. Check the VPN details and try again.'));
    }
    const actions = el('div', { class: 'vpn-actions' });
    const busy = !!U.vpnActionBusy;
    const label = isActive ? 'Disconnect' : failed ? 'Try again' : 'Connect';
    const toggle = el('button', {
      type: 'button',
      class: 'btn ' + (isActive ? 'btn-ghost' : 'btn-primary'),
      disabled: busy,
      'aria-label': `${label} ${p.name || p.id}`,
    }, U.vpnActionBusy === p.id ? 'Working…' : label);
    toggle.addEventListener('click', () => toggleVpnProfile(p, isActive));
    const forget = el('button', {
      type: 'button', class: 'btn btn-ghost btn-forget', disabled: busy,
      'aria-label': `Forget ${p.name || p.id}`,
    }, 'Forget');
    forget.addEventListener('click', () => openForgetVpnSheet(p));
    actions.append(toggle, forget);
    cardEl.append(actions);
    list.append(cardEl);
  }
}

const OTA_UPDATING = ['downloading', 'verifying', 'installing', 'settling'];   // tc-ota's busy values that are the update itself
function otaView(st) {   // the updater's status, as the PWA reads it (docs/OTA.md §5): missing pieces read as "not known yet"
  const o = st.ota && typeof st.ota === 'object' ? st.ota : {};
  const busy = typeof o.busy === 'string' ? o.busy : null;
  const cur = o.current && typeof o.current === 'object' ? o.current : null;
  const avail = o.available && typeof o.available === 'object' ? o.available : null;
  return {
    busy, updating: OTA_UPDATING.includes(busy), checking: busy === 'checking',
    available: avail && Number(avail.build_id) > Number(cur && cur.build_id) ? avail : null,
    current: cur, auto: o.auto !== false, supported: o.supported !== false,
    lastCheck: Number(o.last_check) || 0, outcome: typeof o.outcome === 'string' ? o.outcome : null,
    problem: typeof o.problem === 'string' ? o.problem : '',
  };
}
function buildWhen(id) {   // a build stamp (YYYYMMDDhhmm, UTC — the channel's own clock) as a date and time in this
  const n = String(id == null ? '' : id);   // phone's time zone
  if (!/^\d{12}$/.test(n)) return '';
  const d = new Date(Date.UTC(+n.slice(0, 4), +n.slice(4, 6) - 1, +n.slice(6, 8), +n.slice(8, 10), +n.slice(10, 12)));
  if (Number.isNaN(d.getTime())) return '';
  try {
    return d.toLocaleString(undefined, { month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit' });
  } catch (err) { return n; }
}
function versionLabel(rel) {   // what people call a release: its version name, and only then when it was built
  if (!rel || typeof rel !== 'object') return '';
  const name = typeof rel.version === 'string' && rel.version ? `Travel Cat ${rel.version}` : 'Travel Cat';
  const when = buildWhen(rel.build_id);
  return when ? `${name} · ${when}` : name;
}
function updateRowText(ota) {   // the Settings row: what the cat knows about its own version, in a few words
  if (ota.updating) return 'Updating…';
  if (ota.checking) return 'Checking…';
  if (ota.available) return 'Update available';
  // a rollback is the system working: the cat is well again, on its previous version, with nothing to do
  if (ota.outcome === 'rolled-back') return 'Went back to the previous version';
  if (ota.problem) return 'Needs attention';
  if (!ota.outcome) return 'Check for updates';
  if (ota.outcome === 'unreachable') return 'Couldn’t check';
  return `Up to date · checked ${formatWhen(ota.lastCheck) || 'never'}`;
}

function renderUpdateBanner(st) {
  const ota = otaView(st);
  const b = $('#update-banner');
  const show = !!(ota.available || ota.updating);
  setHidden(b, !show);
  if (!show) return;
  if (ota.updating) {
    setText($('#update-banner-title'), 'Updating Travel Cat…');
    setText($('#update-banner-sub'), 'Keep it plugged in');
  } else {
    setText($('#update-banner-title'), 'Update available');
    setText($('#update-banner-sub'), 'Tap to update — takes a few minutes');
  }
}

function renderConn() {
  const b = $('#conn-banner');
  const wp = wifiPwPendingActive();
  const rj = wifiRejoinActive();
  let show = false;
  let text = '';
  if (wp) { show = true; text = wifiPendingHint(wp); }
  else if (S.connLost && rj) { show = true; text = wifiRejoinHint(rj.expect); }
  else if (S.connLost || U.rebooting) {
    show = true;
    text = U.rebooting
      ? (S.connLost ? 'Travel Cat is restarting — back in about 30 seconds…' : 'Restarting Travel Cat — back in about 30 seconds…')
      // a link lost while the picker is looking for networks is the scan's own doing, and is said so
      : scanKnocked() ? SCAN_COPY : 'Travel Cat went quiet — trying again…';
  } else if (rj && !S.loaded) { show = true; text = wifiRejoinHint(rj.expect); }
  setHidden(b, !show);
  if (show) setText(b, text);
}

/* ---------- networks ---------- */
function renderSavedNetworks(st, savedList) {
  const sig = JSON.stringify(savedList.map((s) => [s.ssid, !!s.trusted, !!s.current]))
    + '|' + (st.uplink_ssid || '');
  if (U.savedSig === sig) return;
  U.savedSig = sig;
  const heading = $('#saved-heading');
  const box = $('#saved-list');
  if (!heading || !box) return;
  setHidden(heading, savedList.length === 0);
  setHidden(box, savedList.length === 0);
  box.replaceChildren();
  for (const s of savedList) {
    const current = s.current === true || s.ssid === st.uplink_ssid;
    const trusted = !!s.trusted;
    const row = el('button', {
      type: 'button', class: 'row saved-row', 'data-saved-ssid': s.ssid,
      'aria-label': `${s.ssid}, ${trusted ? 'home network, lighter protection' : 'untrusted, strict protection'}${current ? ', connected' : ''}. Change protection`,
    },
      el('span', { class: 'row-main' },
        el('span', { class: 'row-label' }, s.ssid),
        el('span', { class: 'row-sub2' }, trusted ? 'Home network · lighter protection' : 'Public or hotel · strict protection')),
      current ? el('span', { class: 'current-tag' }, 'Connected') : null,
      el('span', { class: 'chev', 'aria-hidden': 'true' }, '›'));
    const chip = el('button', {
      type: 'button', class: 'trust-chip' + (trusted ? ' on' : ''), 'data-saved-trust-ssid': s.ssid,
      'aria-label': `Protection for ${s.ssid}: ${trusted ? 'home network, lighter protection' : 'strict protection'}. Change protection`,
    }, trusted ? 'Home' : 'Strict');
    box.append(el('div', { class: 'net-item saved-item', 'data-saved-item': s.ssid }, row, chip));
  }
}

function autoScanIfEmpty() {   // the picker is open on an empty list: look for networks by itself
  if (!U.netVisit || U.netVisit.scanned) return;   // once per visit: every scan knocks the phones off the Wi-Fi
  if (!S.loaded || S.connLost || (S.state.networks || []).length) return;
  // nothing may be laid over the picker — the walkthrough included, which on a reload opens right after the
  // first render: its knock warning would be hidden behind it. The ask waits for a render with nothing over it
  if (U.wtOpen || U.sheet || walkthroughDue()) return;
  U.netVisit.scanned = true;
  if (Date.now() - U.scanAskedAt < AUTO_SCAN_GAP_MS) return;   // and two visits close together ask once
  rescan(true);
}

function renderNetworks(st) {
  autoScanIfEmpty();
  const nets = Array.isArray(st.networks) ? st.networks : [];
  const savedList = Array.isArray(st.saved_networks) ? st.saved_networks : [];
  renderSavedNetworks(st, savedList);
  const savedMap = new Map(savedList.map((s) => [s.ssid, !!s.trusted]));
  const isSaved = (n) => n.saved === true || savedMap.has(n.ssid);
  const isTrusted = (n) => isSaved(n) && (n.trusted === true || savedMap.get(n.ssid) === true);
  const scanning = U.scanningUntil > Date.now() && nets.length === 0;   // the list arriving is the scan's answer: the wait ends with it
  const rescan = $('#btn-rescan');
  setText(rescan, scanning ? 'Looking…' : 'Look again');
  rescan.disabled = scanning;
  setHidden($('#net-list'), nets.length === 0);
  setHidden($('#net-empty'), nets.length > 0);
  if (nets.length === 0) {
    // asked a moment ago: the radios are still looking, or the phone is off the Wi-Fi because they are
    setText($('#net-empty-text'), scanning || scanKnocked() ? SCAN_COPY : 'No networks found yet. Tap Look again in a moment.');
  }
  const status = $('#net-status');
  const joiningNow = S.state.joining || U.pendingJoin || null;
  const showStatus = !!joiningNow && !((st.state === 'ONLINE' || st.state === 'PORTAL') && st.uplink_ssid === joiningNow);
  setHidden(status, !showStatus);
  if (showStatus) setText(status, `Connecting to “${joiningNow}”…`);

  const sig = JSON.stringify(nets.map((n) => [n.ssid, n.bars, n.locked, n.current, isSaved(n), isTrusted(n)]))
    + (showStatus ? joiningNow : '');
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
    const item = el('div', { class: 'net-item' });
    item.append(row);
    if (isSaved(n)) {
      const trusted = isTrusted(n);
      const chip = el('button', {
        type: 'button', class: 'trust-chip' + (trusted ? ' on' : ''), 'data-trust-idx': String(i),
        'aria-label': `Protection for ${n.ssid}: ${trusted ? 'home network, lighter protection' : 'strict protection'}. Change protection`,
      }, trusted ? 'Home' : 'Strict');
      item.append(chip);
    }
    list.append(item);
  }
}

async function rescan(automatic) {   // automatic: the picker asked by itself, so there is no one to tell
  if (U.scanningUntil > Date.now() && !(S.state.networks || []).length) return;
  U.scanAskedAt = Date.now();
  try { localStorage.setItem('tc-net-scan-at', String(U.scanAskedAt)); } catch (err) { /* private mode */ }
  U.scanningUntil = Date.now() + 6000;
  renderNetworks(S.state);
  try {
    await api('network.scan', {});
  } catch (err) {
    U.scanningUntil = 0;
    renderNetworks(S.state);
    // offline: the ask stands. The request may well have reached the cat, and the scan it started is what
    // dropped the phone — that is the knock, and the next steps must still say so
    if (err.code === 'offline') { if (!automatic) toast('Can’t reach Travel Cat right now.'); return; }
    U.scanAskedAt = 0;   // the cat answered with an error: nothing was asked of it
    toast('Couldn’t look for networks — try again in a moment.');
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
      toast('Travel Cat is changing channels — holding your place…', 2600);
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
      el('p', { class: 'sheet-text' }, 'This network needs a password. Travel Cat keeps it on the router only — never online.'),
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
    toast(err.code === 'offline' ? 'Can’t reach Travel Cat right now.' : 'Couldn’t save that — try again.');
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
  const lightOn = !night;
  const led = $('#row-led');
  if (led.getAttribute('aria-checked') !== String(lightOn)) led.setAttribute('aria-checked', String(lightOn));
  led.classList.toggle('on', lightOn);   // iOS UISwitch semantics: right/on = light on
  setText($('#led-state'), night ? 'Night (off)' : 'On');

  setText($('#update-state'), updateRowText(otaView(st)));

  const ssid = st.uplink_ssid;
  setHidden($('#row-forget'), !ssid);
  if (ssid) setText($('#forget-ssid'), `“${ssid}”`);

  setText($('#wifi-pw-value'), st.wifi_password_set ? 'Password on' : 'Open');
  const adminNote = $('#admin-note');
  const adm = st.admin || {};
  if (adm.unlocked) {
    setText(adminNote, `Admin unlocked by switch — ${Math.max(0, Math.round(Number(adm.seconds_left) || 0))} s`);
    setHidden(adminNote, false);
  } else {
    setHidden(adminNote, true);
  }
  const wpNote = $('#wifi-pw-note');
  const wpPend = wifiPwPendingActive();
  const rj = !wpPend ? wifiRejoinActive() : null;
  let wpNoteText = '';
  if (wpPend) wpNoteText = wifiPendingHint(wpPend);
  else if (rj) wpNoteText = wifiRejoinHint(rj.expect);
  setText(wpNote, wpNoteText);
  setHidden(wpNote, !wpNoteText);

  // About this Travel Cat: who gave it, what it runs, who to ask. The contact is the identity's, written by
  // the owner; with none, the one true answer is named and no second row repeats it.
  const contact = typeof st.support === 'string' ? st.support.trim() : '';
  setText($('#about-giver'), contact);
  setHidden($('#about-given'), !contact);
  setText($('#about-ask'), `Ask ${contact || DEFAULT_SUPPORT}`);
  setText($('#about-version'), versionLabel(otaView(st).current) || 'Version is not known yet');
}

async function setTier(tier) {
  if (tier === S.state.tier) return;
  if (tier === 'advanced' && !S.demo && !(S.state.admin && S.state.admin.unlocked)) {
    openAdminTierSheet(tier);
    return;
  }
  const prev = S.state.tier;
  S.state.tier = tier;
  renderSettings(S.state);
  try {
    await api('tier.set', { tier });
    toast(`${tierLabel(tier)} mode is on.`, 2000);
  } catch (err) {
    S.state.tier = prev;
    renderSettings(S.state);
    if (err.code === 'admin' && !S.demo) {
      openAdminTierSheet(tier, 'The unlock expired — flip the side switch again.');
      return;
    }
    toast(err.code === 'offline' ? 'Can’t reach Travel Cat right now.' : 'Couldn’t change that — try again.');
  }
}

function sheetIs(type, seq) { return !!(U.sheet && U.sheet.type === type && U.sheet.seq === seq); }

/* The side switch, as every admin sheet waits for it (Advanced, USB storage, the Library). One loop,
 * polled often enough that a flip is caught while it happens, and never a dead end of its own: the
 * sheet keeps waiting and after a while says how to re-arm the switch (a slider left on never flips
 * again by itself). It ends on the grant, when the sheet goes (openSheet/closeSheet bump
 * U.adminToken), or at the bound — which asks for one more tap. */
function startAdminWait(type, seq, onGranted, onHint, onGaveUp) {
  const token = ++U.adminToken;
  const started = Date.now();
  let hinted = false;
  (async () => {
    while (token === U.adminToken && sheetIs(type, seq) && Date.now() - started < ADMIN_WAIT_MS) {
      let r = null;
      try { r = await api('admin.request', {}); } catch (err) { await sleep(1000); continue; }
      if (token !== U.adminToken || !sheetIs(type, seq)) return;
      if (r && r.granted) { onGranted(); return; }
      if (!hinted && Date.now() - started >= ADMIN_HINT_MS) { hinted = true; onHint(); }
      await sleep(ADMIN_POLL_MS);
    }
    if (token === U.adminToken && sheetIs(type, seq)) onGaveUp();
  })();
}

/* Whether the engine did what a queued op asked: its own state, read directly (nothing merged into
 * S.state meanwhile), until it says yes or the time is up. Queued is not applied — the engine takes
 * an action a tick later, and drops it without a word when the switch was slid back first. */
async function engineApplied(pred, ms) {
  const until = Date.now() + ms;
  let answered = false;
  do {
    await sleep(400);
    try { const st = await api('state'); answered = true; if (pred(st)) return true; } catch (err) { /* router busy: keep asking */ }
  } while (Date.now() < until);
  if (!answered) { const err = new Error('offline'); err.offline = true; throw err; }   // the cat never answered: not the switch's doing
  return false;
}

function adminSheetErrorText(err) {
  if (!err) return '';
  if (err.code === 'admin') return 'The unlock expired before the switch took effect — flip the side switch again and try again.';
  if (err.offline || err.code === 'offline') return 'Can’t reach Travel Cat right now — flip the switch again in a moment.';
  return 'Couldn’t switch to Advanced — try again.';
}

function openAdminTierSheet(tier, initialError) {
  renderSettings(S.state); // radio snaps back until the switch unlocks
  openSheet({
    type: 'admin',
    title: 'Unlock Advanced',
    body: [
      el('p', { class: 'sheet-text' }, 'Flip the switch on the side of Travel Cat. It unlocks Advanced for 60 seconds — you can always switch back.'),
      el('p', { class: 'sheet-status', id: 'admin-wait' }, 'Waiting for the switch…'),
    ],
    actions: [{ label: 'Cancel', kind: 'ghost', onClick: closeSheet }],
  });
  if (initialError) setSheetError(initialError);
  const seq = U.sheet && U.sheet.seq;
  const waitText = (text) => setText($('#admin-wait'), text);
  const attempt = () => {
    const again = $('#admin-retry');
    if (again) again.remove();
    startAdminWait('admin', seq, async () => {
      setSheetError('');
      waitText('Unlocked — switching to Advanced…');
      const prev = S.state.tier;
      U.tierPending = { tier, at: Date.now() };
      S.state.tier = tier;
      renderSettings(S.state);
      let applied = false;
      try {
        await api('tier.set', { tier });
        applied = await engineApplied((st) => !!st && st.tier === tier, ADMIN_APPLY_MS);
      } catch (err) {
        U.tierPending = null;
        S.state.tier = prev;
        renderSettings(S.state);
        if (!sheetIs('admin', seq)) return;
        setSheetError(adminSheetErrorText(err));
        waitText('Flip the side switch again to retry.');
        attempt();
        return;
      }
      // Travel Cat is Advanced only once its own state says so — not when the op was merely queued
      U.tierPending = null;
      S.state.tier = applied ? tier : prev;
      renderSettings(S.state);
      if (!sheetIs('admin', seq)) return;
      if (applied) {
        closeSheet();
        toast('Advanced unlocked.', 2200);
        return;
      }
      setSheetError('The switch went back before Travel Cat could switch — flip it again.');
      waitText('Flip the side switch again to retry.');
      attempt();
    }, () => waitText(ADMIN_REARM_HINT), () => {
      waitText('Travel Cat didn’t feel the switch in the last five minutes. Flip it, then tap Try again.');
      $('#sheet-actions').prepend(storageActButton({ label: 'Try again', kind: 'primary', id: 'admin-retry', fn: attempt }));
    });
  };
  attempt();
}

/* Handing the cat to someone else (DESIGN §6): the walkthrough shows again, pre-filled, and the
 * saved uplink is forgotten — the one step the recipient makes is their own Wi-Fi. Identity, extras
 * and their data, Live TV, the Library on its USB stick, the TLS pair and the update channel all
 * stay. Same admin gate as the other admin operations: the side slider. */
function setupAgainErrorText(err) {
  if (err && err.code === 'busy') return String((err.data && err.data.hint) || 'A firmware update is running — try again once it has finished.');
  if (err && err.code === 'admin') return 'The unlock expired before the switch took effect — flip the side switch again and try again.';
  if (err && (err.offline || err.code === 'offline')) return 'Can’t reach Travel Cat right now — flip the switch again in a moment.';
  return 'Couldn’t set that up — try again.';
}

function openSetupAgainSheet() {
  openSheet({
    type: 'setup-again',
    title: 'Set up again',
    body: [
      el('p', { class: 'sheet-text' }, 'This prepares Travel Cat for a new home: it forgets the Wi-Fi network it joins, and the first-run guide opens again. The person who receives it picks their own Wi-Fi — that is the one step that needs them.'),
      el('p', { class: 'sheet-text' }, 'Everything else stays: the cat’s name and its Wi-Fi name, the extras and Live TV, the Library on its USB stick, and its automatic updates. The guide opens with your choices already filled in.'),
      el('p', { class: 'sheet-status', id: 'admin-wait' }, 'Flip the switch on the side of Travel Cat to allow this — it unlocks for 60 seconds.'),
    ],
    actions: [{ label: 'Cancel', kind: 'ghost', onClick: closeSheet }],
  });
  const seq = U.sheet && U.sheet.seq;
  const waitText = (text) => setText($('#admin-wait'), text);
  const attempt = () => {
    const again = $('#admin-retry');
    if (again) again.remove();
    startAdminWait('setup-again', seq, async () => {
      setSheetError('');
      waitText('Unlocked — setting up again…');
      try {
        await api('walkthrough.restart', {});
        const applied = await engineApplied((st) => !!st && st.walkthrough_done === false, ADMIN_APPLY_MS);
        if (!sheetIs('setup-again', seq)) return;
        if (applied) {
          U.wtDoneAt = 0;   // the save-confirmation grace must not hold the walkthrough shut
          try { localStorage.removeItem('tc-wt-pending'); sessionStorage.removeItem('tc-wt-dismissed'); } catch (err) { /* private mode */ }
          closeSheet();
          toast('Setup starts in a moment.', 2200);
          schedulePoll(250);   // the guide opens by itself as soon as the state says setup is pending
          return;
        }
        setSheetError('The switch went back before Travel Cat could set it up — flip it again.');
        waitText('Flip the side switch again to retry.');   // the Advanced sheet's own words after a drop
        attempt();
      } catch (err) {
        if (!sheetIs('setup-again', seq)) return;
        setSheetError(setupAgainErrorText(err));
        waitText('Flip the side switch again to retry.');
        attempt();
      }
    }, () => waitText(ADMIN_REARM_HINT), () => {
      waitText('Travel Cat didn’t feel the switch in the last five minutes. Flip it, then tap Try again.');
      $('#sheet-actions').prepend(storageActButton({ label: 'Try again', kind: 'primary', id: 'admin-retry', fn: attempt }));
    });
  };
  attempt();
}

async function toggleLed() {
  if (U.ledPending) return;   // one tap flips immediately; ignore a rapid second tap while saving
  const prev = !!S.state.led_night;
  const night = !prev;
  const pending = { night, at: Date.now() };
  U.ledPending = pending;
  S.state.led_night = night;
  renderSettings(S.state);
  try {
    await api('led.set', { night });
    toast(night ? 'Status light off for the night.' : 'Status light on.', 1800);
  } catch (err) {
    if (U.ledPending === pending) U.ledPending = null;
    S.state.led_night = prev;
    renderSettings(S.state);
    toast('Couldn’t change the light — try again.');
  }
}

/* ---------- router Wi-Fi password (link drop expected) ---------- */
function openWifiPasswordSheet(errorMsg) {
  const isSet = !!S.state.wifi_password_set;
  const input = el('input', {
    class: 'input', id: 'ap-pw-input', type: 'password', maxlength: '63',
    autocomplete: 'new-password', autocapitalize: 'none', autocorrect: 'off', spellcheck: 'false',
    enterkeyhint: 'next', placeholder: isSet ? 'New Wi-Fi password' : 'Wi-Fi password',
    'aria-describedby': 'ap-pw-error ap-pw-hint',
  });
  const showBtn = el('button', { class: 'link-btn', type: 'button', 'aria-label': 'Show password' }, 'Show');
  showBtn.addEventListener('click', () => {
    const show = input.type === 'password';
    input.type = show ? 'text' : 'password';
    showBtn.textContent = show ? 'Hide' : 'Show';
    showBtn.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
    input.focus();
  });
  const err = el('p', { class: 'field-error', id: 'ap-pw-error', role: 'alert', hidden: !errorMsg }, errorMsg || '');
  const form = el('form', { class: 'sheet-form', novalidate: true },
    el('label', { class: 'field-label', for: 'ap-pw-input' }, 'New Wi-Fi password'),
    el('div', { class: 'field-row' }, input, showBtn),
    el('p', { class: 'sheet-text', id: 'ap-pw-hint' }, 'Use 8–63 characters. Spaces and symbols are fine.'),
    err);
  const submit = () => {
    const msg = validatePsk(input.value);
    if (msg) { setText(err, msg); setHidden(err, false); input.focus(); return; }
    setText(err, '');
    setHidden(err, true);
    openWifiPasswordConfirm('set', input.value);
  };
  form.addEventListener('submit', (e) => { e.preventDefault(); submit(); });
  const actions = [{ label: isSet ? 'Continue' : 'Set password', kind: 'primary', id: 'ap-pw-submit', onClick: submit }];
  if (isSet) actions.push({ label: 'Remove password (open Wi-Fi)', kind: 'danger', id: 'ap-pw-remove', onClick: () => openWifiPasswordConfirm('clear') });
  actions.push({ label: 'Cancel', kind: 'ghost', onClick: closeSheet });
  openSheet({
    type: 'wifi-password',
    title: isSet ? 'Change Wi-Fi password' : 'Set Wi-Fi password',
    body: [
      el('p', { class: 'sheet-text' }, isSet
        ? 'Travel Cat’s Wi-Fi currently has a password. Set a new one for both bands; the Wi-Fi name stays the same.'
        : 'Travel Cat’s Wi-Fi is open right now. Add a password so only people you share it with can join.'),
      form,
    ],
    actions,
    focus: input,
  });
}

function openWifiPasswordConfirm(mode, pw) {
  const isClear = mode === 'clear';
  const wasSet = !!S.state.wifi_password_set;
  const expect = !isClear;
  const title = isClear ? 'Remove Wi-Fi password?' : (wasSet ? 'Change Wi-Fi password?' : 'Turn on Wi-Fi password?');
  const warning = isClear
    ? 'This turns off the Wi-Fi password, so anyone nearby can join Travel Cat’s Wi-Fi again. This phone will disconnect — reconnect to Travel Cat’s Wi-Fi with no password, then open travel.cat again.'
    : (wasSet
      ? 'This changes Travel Cat’s Wi-Fi password on both bands. This phone will disconnect — reconnect to Travel Cat’s Wi-Fi with the new password, then open travel.cat again.'
      : 'This turns on a Wi-Fi password for Travel Cat on both bands. This phone will disconnect — reconnect to Travel Cat’s Wi-Fi with the new password, then open travel.cat again.');
  const label = isClear ? 'Remove password' : (wasSet ? 'Change password' : 'Turn on password');
  openSheet({
    type: 'wifi-password-confirm',
    title,
    body: [
      el('p', { class: 'sheet-text' }, warning),
      el('p', { class: 'sheet-text' }, 'The Wi-Fi name stays the same.'),
    ],
    actions: [
      { label, kind: 'primary', id: 'ap-pw-confirm', onClick: () => {
        submitWifiPassword(isClear ? 'wifi.password.clear' : 'wifi.password.set', isClear ? {} : { password: pw }, expect);
      } },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

function openWifiWaitSheet(p) {
  openSheet({
    type: 'wifi-password-wait',
    title: p.expect ? 'Changing Wi-Fi password…' : 'Turning off Wi-Fi password…',
    body: [
      el('p', { class: 'sheet-text' }, wifiPendingHint(p)),
      el('p', { class: 'sheet-text' }, 'This takes a few seconds. The Wi-Fi name stays the same.'),
    ],
    actions: [{ label: 'Close', kind: 'ghost', onClick: closeSheet }],
  });
}

async function submitWifiPassword(op, body, expect) {
  const p = {
    op, body, expect: !!expect,
    rev: Number(S.state.wifi_password_rev) || 0,
    posted: false, ts: Date.now(),
  };
  U.wifiPwInitiated = true;
  saveWifiPwPending(p);
  openWifiWaitSheet(p);
  U.wifiPwPosting = true;
  U.wifiPwPostAt = Date.now();
  try {
    await api(op, body);
    if (U.wifiPwPending === p) { p.posted = true; saveWifiPwPending(p); }
  } catch (err) {
    if (U.wifiPwPending !== p) return;
    if (err && (err.offline || err.code === 'offline')) {
      // The AP can drop before or while tc-api answers: keep the pending change for retry.
    } else {
      clearWifiPwPending();
      const msg = err && err.code === 'password'
        ? ((err.data && err.data.hint) || 'Wi-Fi passwords must be 8–63 printable characters.')
        : 'Couldn’t change the Wi-Fi password — try again.';
      openWifiPasswordSheet(msg);
      return;
    }
  } finally {
    U.wifiPwPosting = false;
  }
  if (U.wifiPwPending === p) {
    render();
    tick().catch(() => {});
  }
}

async function flushWifiPwRetry() {
  const p = wifiPwPendingActive();
  if (!p || p.posted || U.wifiPwPosting) return;
  U.wifiPwPosting = true;
  U.wifiPwPostAt = Date.now();
  try {
    await api(p.op, p.body);
    if (U.wifiPwPending === p) { p.posted = true; saveWifiPwPending(p); }
  } catch (err) {
    if (U.wifiPwPending !== p) return;
    if (err && (err.offline || err.code === 'offline')) return;
    if (err && err.code === 'password') {
      clearWifiPwPending();
      toast((err.data && err.data.hint) || 'Wi-Fi passwords must be 8–63 printable characters.', 3600);
    }
  } finally {
    U.wifiPwPosting = false;
  }
  render();
}

/* ---------- update flow ---------- */
function openUpdateSheet() {   // the firmware's own update (tc-ota through ota.*): no admin grant anywhere in it
  if (U.sheet && U.sheet.type === 'update') return;
  U.updateSig = '';
  U.sawUpdateRunning = otaView(S.state).updating;
  U.updateChecking = false; U.updateChecked = false; U.updateErr = '';
  U.updateStarting = false;
  openSheet({
    type: 'update',
    title: 'Software update',
    body: [el('div', { id: 'update-body', class: 'sheet-stack' })],
    actions: [],
  });
  renderUpdateSheet();
  const ota = otaView(S.state);
  if (ota.supported && !ota.busy && !ota.available
      && Date.now() / 1000 - ota.lastCheck > 15 * 60) checkUpdates();   // a look at the sheet is a fresh look at the channel
}

async function checkUpdates() {   // ota.check: the updater asks the signed channel and stops there — it never installs
  const token = ++U.updateCheckToken;
  const before = otaView(S.state).lastCheck;
  U.updateChecking = true; U.updateChecked = false; U.updateErr = ''; U.updateSig = '';
  renderUpdateSheet();
  try {
    await api('ota.check', {});
  } catch (err) {
    if (token !== U.updateCheckToken) return;
    U.updateChecking = false;
    U.updateErr = err.code === 'offline' ? 'Can’t reach Travel Cat right now.' : 'Couldn’t ask for updates — try again.';
    U.updateSig = '';
    renderUpdateSheet();
    return;
  }
  if (S.demo) {
    await sleep(800);
    if (token !== U.updateCheckToken) return;
    applyState(await api('state'));
    U.updateChecking = false; U.updateChecked = true; U.updateSig = '';
    render();
    renderUpdateSheet();
    return;
  }
  // an asked-for check always moves last_check when it is done (tc-ota check records every one)
  const until = Date.now() + 15000;
  while (token === U.updateCheckToken && Date.now() < until) {
    await sleep(450);
    if (token !== U.updateCheckToken) return;
    try { applyState(await api('state')); } catch (err) { /* router busy; keep waiting */ }
    const ota = otaView(S.state);
    if (ota.lastCheck > before || ota.available || ota.busy) break;
    render();
  }
  if (token !== U.updateCheckToken) return;
  U.updateChecking = false; U.updateChecked = true; U.updateSig = '';
  render();
  renderUpdateSheet();
}

async function startInstallUpdate() {   // ota.install is the nightly pass on demand (tc-ota run --force): no admin grant —
  if (U.updateStarting) return;         // what gets flashed is whatever the release key signed
  U.sheetError = '';
  U.updateStarting = true; U.updateSig = '';
  renderUpdateSheet();
  try {
    await api('ota.install', {});
    toast('Update started.', 2000);
    tick();
    setTimeout(() => {
      if (U.updateStarting && !otaView(S.state).busy) {
        U.updateStarting = false;
        U.sheetError = 'The update didn’t start. If someone is signing in to a Wi-Fi network, wait until that’s done — then tap Update now.';
        U.updateSig = '';
        renderUpdateSheet();
      }
    }, 20000);
  } catch (err) {
    U.updateStarting = false;
    U.sheetError = err.code === 'offline' ? 'Can’t reach Travel Cat right now.' : 'Couldn’t start the update — try again.';
    U.updateSig = '';
    renderUpdateSheet();
  }
}

function renderUpdateSheet() {
  if (!U.sheet || U.sheet.type !== 'update') return;
  const st = S.state;
  const ota = otaView(st);
  if (ota.updating) { U.sawUpdateRunning = true; U.updateStarting = false; }
  const sig = JSON.stringify([ota.busy, ota.available, ota.problem, ota.outcome, ota.lastCheck, ota.auto, ota.supported, ota.current,
    U.updateChecking, U.updateChecked, U.updateErr, U.updateStarting, U.sawUpdateRunning, U.sheetError, S.connLost]);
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
  const p = (cls, ...kids) => el('p', { class: cls }, ...kids);
  const spinner = () => el('div', { class: 'spinner', 'aria-hidden': 'true' });
  const close = () => act('Close', 'ghost', closeSheet);
  const again = () => { U.sheetError = ''; checkUpdates(); };
  const autoRow = () => {   // ota.auto: the nightly pass on or off — an asked-for update works either way
    const on = ota.auto;
    const row = el('button', { type: 'button', class: 'lib-settings-row', id: 'update-auto-toggle', role: 'switch',
      'aria-checked': on ? 'true' : 'false' });
    row.append(el('span', { class: 'row-main' },
      el('span', { class: 'row-label' }, 'Automatic updates'),
      el('span', { class: 'row-sub2' }, on ? 'On — Travel Cat updates itself each night' : 'Off — updates only when you tap Update now')),
      el('span', { class: 'row-value' }, on ? 'On' : 'Off'));
    row.addEventListener('click', async () => {
      try {
        await api('ota.auto', { auto: !on });
        await tick();
        renderUpdateSheet();
        toast(!on ? 'Automatic updates are on.' : 'Automatic updates are off.', 1800);
      } catch (err) { toast('Couldn’t change that right now.', 2400); }
    });
    return row;
  };
  body.replaceChildren();
  actionsEl.replaceChildren();
  const cur = versionLabel(ota.current) || 'an older build';

  if (ota.updating) {
    setTitle('Updating Travel Cat…');
    body.append(spinner(), p('sheet-text', 'Keep Travel Cat plugged in. It restarts itself when it’s done — a few minutes. Your Wi-Fi networks and settings stay.'));
    close();
  } else if (U.sawUpdateRunning && !ota.busy && !S.connLost && !ota.problem && !ota.available) {
    setTitle('All done!');
    body.append(p('sheet-text', 'Travel Cat restarted and is up to date.'));
    act('Done', 'primary', closeSheet);
  } else if (U.updateStarting || ota.checking) {
    setTitle('Starting the update…');
    body.append(spinner(), p('sheet-text', 'Travel Cat is getting ready to install the update. Keep it plugged in.'));
    close();
  } else if (U.updateChecking) {
    setTitle('Checking for updates…');
    body.append(spinner(), p('sheet-text', 'Asking what’s new for Travel Cat.'));
    close();
  } else if (U.updateErr) {
    setTitle('Couldn’t check');
    body.append(p('sheet-text', U.updateErr));
    act('Try again', 'primary', again);
    close();
  } else if (!ota.supported) {
    setTitle('Software update');
    body.append(p('sheet-text', `This Travel Cat can’t update itself. Ask ${supportContact(st)} to update it for you.`));
    close();
  } else if (ota.available) {
    const av = ota.available;
    const notes = String(av.notes || '').trim();
    setTitle('Update ready');
    body.append(
      p('sheet-status', `${versionLabel(av) || 'A new version of Travel Cat'} is ready`),
      p('sheet-text', `This one is on ${cur}.`),
      ...(notes ? [p('sheet-text', notes.slice(0, 200))] : []),
      p('sheet-text', 'It takes a few minutes, and Travel Cat restarts itself when it’s done. Your Wi-Fi networks and settings stay put.'));
    act('Update now', 'primary', startInstallUpdate);
    act('Check again', 'plain', again);
    body.append(autoRow());
    close();
  } else if (ota.problem) {
    setTitle(ota.outcome === 'rolled-back' ? 'Update was undone — nothing to do' : 'Software update needs attention');
    body.append(p('sheet-text', ota.problem));
    act('Check again', 'plain', again);
    body.append(autoRow());
    close();
  } else if (ota.outcome && ota.outcome !== 'unreachable') {
    setTitle('Travel Cat is up to date');
    body.append(p('sheet-status', cur),
      p('sheet-text', ota.lastCheck ? `Checked ${formatWhen(ota.lastCheck)}.` : 'Nothing new right now.'));
    act('Check again', 'plain', again);
    body.append(autoRow());
    close();
  } else {
    const lost = ota.outcome === 'unreachable';
    setTitle('Software update');
    body.append(p('sheet-status', cur),
      p('sheet-text', lost
        ? 'Travel Cat can’t reach the update server right now. Nothing was changed — try again when it’s online.'
        : 'Travel Cat checks for new versions each night. Check now, or update the moment one is waiting.'));
    act(lost ? 'Try again' : 'Check now', 'primary', again);
    body.append(autoRow());
    close();
  }
}

/* ---------- reboot / forget ---------- */
async function startReboot() {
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
    toast(err && err.code === 'busy' && err.data && err.data.hint ? String(err.data.hint) : 'Couldn’t restart Travel Cat — try again.', 4000);
  }
}

function openRebootSheet() {
  openSheet({
    type: 'reboot',
    title: 'Restart Travel Cat?',
    body: [el('p', { class: 'sheet-text' }, 'Everything pauses for about 30 seconds, then Travel Cat comes back on its own. Your networks and settings stay put.')],
    actions: [
      { label: 'Restart now', kind: 'primary', onClick: () => { closeSheet(); startReboot(); } },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

function openForgetSheet(ssid) {
  openSheet({
    type: 'forget',
    title: `Forget “${ssid}”?`,
    body: [el('p', { class: 'sheet-text' }, 'Travel Cat will stop joining this network automatically. You can pick it again any time — you’ll just need the password.')],
    actions: [
      { label: 'Forget network', kind: 'danger', onClick: async () => {
        try {
          await api('network.forget', { ssid });
          closeSheet();
          toast(`Forgot “${ssid}”.`, 2200);
          tick();
        } catch (err) {
          setSheetError(err.code === 'offline' ? 'Can’t reach Travel Cat right now.' : 'Couldn’t forget that network — try again.');
        }
      } },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

/* ---------- protection trust + VPN sheets ---------- */
function makeSheetSpinner() {
  const text = el('span', { class: 'sheet-status' }, '');
  const row = el('div', { class: 'sheet-spinner-row', hidden: true },
    el('div', { class: 'spinner', 'aria-hidden': 'true' }), text);
  return {
    row,
    show(msg) { setHidden(row, false); setText(text, msg || ''); },
    hide() { setHidden(row, true); setText(text, ''); },
  };
}

function openTrustSheet(ssid, trusted) {
  let choice = !!trusted;
  const rows = [];
  const option = (val, label, blurb) => {
    const input = el('input', { type: 'radio', name: 'trust-choice', value: val ? 'yes' : 'no' });
    input.checked = choice === val;
    const lab = el('label', { class: 'row choice' + (choice === val ? ' selected' : '') },
      input,
      el('span', { class: 'choice-text' },
        el('span', { class: 'row-label' }, label),
        el('span', { class: 'row-sub2' }, blurb)));
    input.addEventListener('change', () => {
      if (input.checked) choice = val;
      for (const r of rows) r.label.classList.toggle('selected', r.input.checked);
    });
    rows.push({ input, label: lab });
    return lab;
  };
  const err = el('p', { class: 'field-error', id: 'trust-error', role: 'alert', hidden: true });
  openSheet({
    type: 'trust',
    title: 'Protection for this network',
    body: [
      el('p', { class: 'sheet-text' }, `Is “${ssid}” a network you trust?`),
      el('div', { class: 'rows choice-list' },
        option(true, 'Home network — trusted', 'Lighter protection: the blocklist is off for faster browsing. The DNS lock stays on.'),
        option(false, 'Public or hotel — untrusted', 'Strict protection: blocks spyware, malware, ads, trackers and phishing.')),
      el('p', { class: 'field-hint' }, 'This applies whenever Travel Cat connects to this network. You can change it any time.'),
      err,
    ],
    actions: [
      { label: 'Save protection', kind: 'primary', id: 'trust-save', onClick: save },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
  async function save() {
    const btn = $('#trust-save');
    if (!btn || btn.disabled) return;
    setHidden(err, true);
    btn.disabled = true;
    setText(btn, 'Saving…');
    try {
      await api('network.trust.set', { ssid, trusted: choice });
      if (U.sheet && U.sheet.type === 'trust') closeSheet();
      toast(choice ? `“${ssid}” is your home network — lighter protection.` : `“${ssid}” uses strict protection.`, 2400);
      tick();
      schedulePoll(300);
    } catch (e) {
      setText(err, e && (e.offline || e.code === 'offline')
        ? 'Can’t reach Travel Cat right now — try again in a moment.'
        : 'Couldn’t save that choice — try again.');
      setHidden(err, false);
      btn.disabled = false;
      setText(btn, 'Save protection');
    }
  }
}

function openForgetVpnSheet(p) {
  const err = el('p', { class: 'field-error', id: 'vpn-forget-error', role: 'alert', hidden: true });
  openSheet({
    type: 'vpn-forget',
    title: `Forget “${p.name || p.id}”?`,
    body: [
      el('p', { class: 'sheet-text' }, 'Travel Cat will remove this VPN and its keys from the router. If it’s connected, it will disconnect first.'),
      err,
    ],
    actions: [
      { label: 'Forget VPN', kind: 'danger', id: 'vpn-forget-btn', onClick: forget },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
  async function forget() {
    const btn = $('#vpn-forget-btn');
    if (!btn || btn.disabled) return;
    setHidden(err, true);
    btn.disabled = true;
    setText(btn, 'Forgetting…');
    try {
      await api('vpn.forget', { id: p.id });
      if (U.sheet && U.sheet.type === 'vpn-forget') closeSheet();
      toast(`Forgot “${p.name || p.id}”.`, 2200);
      tick();
      schedulePoll(300);
    } catch (e) {
      setText(err, e && (e.offline || e.code === 'offline')
        ? 'Can’t reach Travel Cat right now — try again in a moment.'
        : 'Couldn’t forget that VPN — try again.');
      setHidden(err, false);
      btn.disabled = false;
      setText(btn, 'Forget VPN');
    }
  }
}

async function toggleVpnProfile(p, wasActive, skipTailscaleCheck) {
  if (U.vpnActionBusy) return;
  if (!wasActive && !skipTailscaleCheck && tailscaleActive(S.state)) {
    openTailscaleVpnConflictSheet(p);
    return;
  }
  U.vpnActionBusy = p.id;
  U.vpnErr = '';
  clearTimeout(U.vpnErrTimer);
  renderVpn(S.state);
  renderHome(S.state);
  try {
    if (wasActive) await api('vpn.disconnect', {});
    else await api('vpn.connect', { id: p.id });
    toast(wasActive ? 'VPN disconnected.' : `Connecting ${p.name || 'VPN'}…`, 2000);
    tick();
    schedulePoll(350);
  } catch (err) {
    U.vpnErr = err && (err.offline || err.code === 'offline')
      ? 'Can’t reach Travel Cat right now — try again in a moment.'
      : 'Couldn’t change the VPN — try again.';
    U.vpnErrTimer = setTimeout(() => { U.vpnErr = ''; renderVpn(S.state); }, 6000);
  } finally {
    U.vpnActionBusy = null;
    renderVpn(S.state);
    renderHome(S.state);
  }
}

function openMullvadSheet() {
  const account = el('input', {
    class: 'input', id: 'mv-account', type: 'text', inputmode: 'numeric',
    autocomplete: 'off', autocapitalize: 'none', autocorrect: 'off', spellcheck: 'false',
    maxlength: '23', placeholder: '1234 5678 9012 3456', 'aria-describedby': 'mv-error',
  });
  const country = el('select', { class: 'input', id: 'mv-country' });
  for (const [code, label] of VPN_COUNTRIES) country.append(el('option', { value: code }, label));
  const err = el('p', { class: 'field-error', id: 'mv-error', role: 'alert', hidden: true });
  const spinner = makeSheetSpinner();
  openSheet({
    type: 'mullvad',
    title: 'Set up Mullvad VPN',
    body: [
      el('div', { class: 'sheet-form' },
        el('p', { class: 'sheet-text' }, 'Mullvad is a pay-as-you-go privacy VPN. Travel Cat creates the key on the router — you only need your account number.'),
        el('label', { class: 'field-label', for: 'mv-account' }, 'Mullvad account number'),
        account,
        el('p', { class: 'field-hint' }, '16 digits — spaces and dashes are fine.'),
        el('a', { class: 'link-btn', href: 'https://mullvad.net/en/account', target: '_blank', rel: 'noopener noreferrer' }, 'Where do I find my account number?'),
        el('label', { class: 'field-label', for: 'mv-country' }, 'Country (optional)'),
        country,
        err, spinner.row),
    ],
    actions: [
      { label: 'Set up Mullvad', kind: 'primary', id: 'mv-submit', onClick: submit },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
  const seq = U.sheet && U.sheet.seq;

  async function submit() {
    const btn = $('#mv-submit');
    if (!btn || btn.disabled) return;
    const digits = String(account.value || '').replace(/\D/g, '');
    setHidden(err, true);
    setText(err, '');
    if (digits.length !== 16) {
      setText(err, 'Enter your 16-digit Mullvad account number — you can find it on your Mullvad account page.');
      setHidden(err, false);
      account.focus();
      return;
    }
    btn.disabled = true;
    setText(btn, 'Setting up…');
    spinner.show('Talking to Mullvad…');
    const oldErr = S.state.vpn && S.state.vpn.error;
    const before = new Set(((S.state.vpn && S.state.vpn.profiles) || []).map((p) => p.id));
    const beforeMull = (((S.state.vpn && S.state.vpn.profiles) || []).find((p) => p.id === 'mullvad') || null);
    const beforeMullSig = beforeMull ? JSON.stringify(beforeMull) : '';
    let sawBusy = false;
    const start = Date.now();
    try {
      await api('vpn.mullvad.setup', { account: String(account.value || ''), country: country.value || '' });
    } catch (e) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Set up Mullvad');
      setText(err, e && (e.offline || e.code === 'offline') ? 'Can’t reach Travel Cat right now — try again.' : 'Couldn’t start Mullvad setup — try again.');
      setHidden(err, false);
      return;
    }
    let profile = null, failure = '';
    while (Date.now() - start < 25000) {
      await sleep(650);
      if (!U.sheet || U.sheet.seq !== seq) return;
      let st;
      try { st = await api('state'); } catch (e) { continue; }
      applyState(st);
      render();
      const v = st.vpn || {};
      if (v.error && (Date.now() - start > 1500 || v.error !== oldErr)) { failure = v.error; break; }
      const newProf = (v.profiles || []).find((p) => !before.has(p.id));
      if (newProf) { profile = newProf; break; }
      const mull = (v.profiles || []).find((p) => p.id === 'mullvad');
      if (v.busy) sawBusy = true;
      if (mull && !v.busy && !v.error) {
        const sig = JSON.stringify(mull);
        if (sawBusy || (beforeMullSig && sig !== beforeMullSig)) { profile = mull; break; }
      }
    }
    if (!U.sheet || U.sheet.seq !== seq) return;
    if (!profile) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Set up Mullvad');
      setText(err, failure ? vpnErrorText(failure) : 'Mullvad didn’t answer in time. Check Travel Cat’s internet connection and try again.');
      setHidden(err, false);
      return;
    }
    spinner.show('Mullvad is ready — connecting…');
    try {
      await api('vpn.connect', { id: profile.id });
    } catch (e) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Set up Mullvad');
      setText(err, e && (e.offline || e.code === 'offline')
        ? 'Mullvad is set up, but Travel Cat is offline right now. Connect from the VPN screen when you’re back.'
        : 'Mullvad is set up, but couldn’t connect. Try Connect on the VPN screen.');
      setHidden(err, false);
      return;
    }
    if (U.sheet && U.sheet.seq === seq) closeSheet();
    toast('Mullvad is set up — connecting your VPN now.', 2400);
    tick();
    schedulePoll(350);
  }
}

function openHomeVpnSheet() {
  const nameInput = el('input', {
    class: 'input', id: 'hv-name', type: 'text', maxlength: '32', autocomplete: 'off',
    placeholder: 'Home VPN',
  });
  const fileInput = el('input', { type: 'file', id: 'hv-file', class: 'file-input', accept: '.conf,.txt,text/plain' });
  const fileLabel = el('label', { class: 'btn file-btn', for: 'hv-file' }, 'Choose a .conf file');
  const fileName = el('p', { class: 'file-name', id: 'hv-file-name', hidden: true });
  const ta = el('textarea', {
    class: 'input', id: 'hv-config', rows: '7', spellcheck: 'false',
    autocapitalize: 'none', autocorrect: 'off',
    placeholder: '[Interface]\nPrivateKey = …\nAddress = …\n\n[Peer]\nPublicKey = …\nEndpoint = …\nAllowedIPs = …',
    'aria-describedby': 'hv-error',
  });
  const err = el('p', { class: 'field-error', id: 'hv-error', role: 'alert', hidden: true });
  const spinner = makeSheetSpinner();
  fileInput.addEventListener('change', () => {
    const f = fileInput.files && fileInput.files[0];
    if (!f) return;
    setHidden(err, true);
    if (f.size > 8192) {
      setText(err, 'That file is too big to be a WireGuard config (8 KB limit).');
      setHidden(err, false);
      fileInput.value = '';
      return;
    }
    const rd = new FileReader();
    rd.onload = () => {
      ta.value = String(rd.result || '');
      setText(fileName, `Loaded ${f.name}`);
      setHidden(fileName, false);
    };
    rd.onerror = () => {
      setText(err, 'Couldn’t read that file — try copying and pasting it instead.');
      setHidden(err, false);
    };
    rd.readAsText(f);
  });
  openSheet({
    type: 'homevpn',
    title: 'Set up Home VPN',
    body: [
      el('div', { class: 'sheet-form' },
        el('p', { class: 'sheet-text' }, 'Your home router can give you a WireGuard file (usually ends in .conf). Open your router’s WireGuard or VPN page, download a config for a new device, then paste its text here or choose the file.'),
        el('label', { class: 'field-label', for: 'hv-name' }, 'Name (optional)'),
        nameInput,
        el('label', { class: 'field-label', for: 'hv-config' }, 'WireGuard config'),
        fileLabel, fileInput, fileName,
        ta,
        el('p', { class: 'field-hint' }, 'Paste the whole file, including [Interface] and [Peer]. Keys stay on Travel Cat and are never logged.'),
        err, spinner.row),
    ],
    actions: [
      { label: 'Save & connect', kind: 'primary', id: 'hv-submit', onClick: submit },
      { label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
  const seq = U.sheet && U.sheet.seq;

  async function submit() {
    const btn = $('#hv-submit');
    if (!btn || btn.disabled) return;
    const cfg = String(ta.value || '').trim();
    setHidden(err, true);
    setText(err, '');
    if (!cfg) {
      setText(err, 'Paste your WireGuard config, or choose the .conf file your home router gave you.');
      setHidden(err, false);
      ta.focus();
      return;
    }
    if (cfg.length > 8192) {
      setText(err, 'That config is too big — WireGuard files are usually under 1 KB.');
      setHidden(err, false);
      return;
    }
    if (!/\[Interface\]/.test(cfg) || !/\[Peer\]/.test(cfg) || !/PrivateKey\s*=/.test(cfg) || !/Endpoint\s*=/.test(cfg)) {
      setText(err, 'That doesn’t look like a complete WireGuard file. Paste the whole file — it needs [Interface], [Peer], a PrivateKey and an Endpoint.');
      setHidden(err, false);
      ta.focus();
      return;
    }
    const name = String(nameInput.value || '').trim() || 'Home VPN';
    btn.disabled = true;
    setText(btn, 'Saving…');
    spinner.show('Adding your Home VPN…');
    const start = Date.now();
    let resp = null;
    try {
      resp = await api('vpn.import', { provider: 'wireguard', name, config: cfg });
    } catch (e) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Save & connect');
      setText(err, e && (e.offline || e.code === 'offline') ? 'Can’t reach Travel Cat right now — try again.' : 'Couldn’t send that VPN file — try again.');
      setHidden(err, false);
      return;
    }
    const rid = resp && typeof resp.request_id === 'string' ? resp.request_id : '';
    if (!rid) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Save & connect');
      setText(err, 'Travel Cat didn’t confirm adding that VPN — try again.');
      setHidden(err, false);
      return;
    }
    let profile = null, failure = '';
    while (Date.now() - start < 20000) {
      await sleep(350);
      if (!U.sheet || U.sheet.seq !== seq) return;
      let st;
      try { st = await api('state'); } catch (e) { continue; }
      applyState(st);
      render();
      const v = st.vpn || {};
      const action = v.action || {};
      if (action.id !== rid) continue;
      if (action.status === 'done') {
        profile = (v.profiles || []).find((p) => p.id === action.profile_id) || null;
        if (!profile) failure = 'Travel Cat saved the VPN but couldn’t find it — try again.';
        break;
      }
      if (action.status === 'error') {
        failure = action.error || v.error || 'That VPN file could not be imported — check it and try again.';
        break;
      }
      spinner.show('Still adding your Home VPN…');
    }
    if (!U.sheet || U.sheet.seq !== seq) return;
    if (!profile) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Save & connect');
      setText(err, failure ? vpnErrorText(failure) : 'Travel Cat didn’t finish adding that VPN. Check the file and try again.');
      setHidden(err, false);
      return;
    }
    spinner.show('Home VPN saved — connecting…');
    try {
      await api('vpn.connect', { id: profile.id });
    } catch (e) {
      spinner.hide();
      btn.disabled = false;
      setText(btn, 'Save & connect');
      setText(err, e && (e.offline || e.code === 'offline')
        ? 'Home VPN is saved, but Travel Cat is offline right now. Connect from the VPN screen when you’re back.'
        : 'Home VPN is saved, but couldn’t connect. Try Connect on the VPN screen.');
      setHidden(err, false);
      return;
    }
    if (U.sheet && U.sheet.seq === seq) closeSheet();
    toast('Home VPN is set up — connecting your VPN now.', 2400);
    tick();
    schedulePoll(350);
  }
}

/* ---------- extra storage (USB extroot) + Tailscale extra ---------- */
function formatBytes(n) {
  const v = Math.max(0, Number(n) || 0);
  const GB = 1e9, MB = 1e6;
  if (v >= GB) {
    const x = Math.round((v / GB) * 10) / 10;
    return `${Number.isInteger(x) ? x.toFixed(0) : x.toFixed(1)} GB`;
  }
  if (v >= MB) return `${Math.round(v / MB)} MB`;
  if (v >= 1000) return `${Math.round(v / 1000)} KB`;
  return `${Math.round(v)} B`;
}

function storageErrorText(raw, code) {
  const s = String(raw || '').trim();
  const c = String(code || '').toLowerCase();
  if (c === 'online' || /no internet|connect travel cat to wi-fi|wi-fi first|offline/i.test(s)) {
    return 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).';
  }
  if (/could not be formatted|couldn.t be formatted|format|mkfs|mke2fs|erase/i.test(s)) {
    return 'That stick could not be formatted — try another USB stick.';
  }
  if (/too small|\bsize\b|1 ?gib/i.test(s)) {
    return 'That USB stick is too small — use one with at least 1 GB of storage.';
  }
  if (/tailscale sign-in timed out|sign-in timed out/i.test(s)) {
    return 'Tailscale sign-in timed out — try again.';
  }
  if (/tailscale could not connect/i.test(s)) {
    return 'Tailscale could not connect — try again.';
  }
  if (/tailscale/i.test(s) && /busy/i.test(s)) {
    return 'Tailscale is busy — try again in a moment.';
  }
  if (/disconnect the vpn/i.test(s)) {
    return 'Disconnect the VPN before turning on Tailscale.';
  }
  if (/set up the usb stick first/i.test(s)) {
    return /[.!?]$/.test(s) ? s : `${s}.`;
  }
  if (/too big|not a usb|not usb|removable|computer|refus/i.test(s)) {
    return 'Travel Cat can’t use that device as a USB stick — try another USB stick.';
  }
  if (/unmount|mounted|busy|lock/i.test(s)) return 'That stick is busy — wait a moment and try again.';
  if (/tailscale|apk|install|package|packet/i.test(s)) {
    return 'Tailscale didn’t install — check the internet connection and try again.';
  }
  if (/remove|uninstall/i.test(s)) return 'Tailscale couldn’t be removed — try again.';
  if (/changed|disconnected|not connected|unplugged/i.test(s)) {
    return 'That USB stick changed or was unplugged — plug it in and try again.';
  }
  if (s && /\s/.test(s) && /[a-z]/i.test(s)) {
    return /[.!?]$/.test(s) ? s : `${s}.`;
  }
  return 'Something went wrong with the USB stick — try again or use another stick.';
}

function storageErrMessage(err) {
  if (!err) return '';
  if (err.offline || err.code === 'offline' || err.code === 'unreachable') {
    return 'Can’t reach Travel Cat right now — try again in a moment.';
  }
  const hint = err.data && typeof err.data.hint === 'string' ? err.data.hint : '';
  return storageErrorText(hint || err.message || '', err.code || '');
}

function storageView(st) {
  const s = (st && st.storage && typeof st.storage === 'object') ? st.storage : freshStorage();
  const ex = (s.extroot && typeof s.extroot === 'object') ? s.extroot : freshStorage().extroot;
  const present = !!s.present;
  const pendingEnable = !!(U.storageEnableAt && Date.now() - U.storageEnableAt < ADMIN_FORMAT_MS);
  let state;
  if (ex.busy === 'format' || ex.state === 'formatting') state = 'formatting';
  else if (ex.error) state = 'error';
  else if (ex.state === 'reboot_required') state = 'reboot_required';
  else if (ex.configured && ex.active) state = 'active';
  else if (ex.configured && !ex.active) state = present ? 'reboot_required' : 'missing';
  else if (pendingEnable) state = 'formatting';
  else if (present) state = 'offer';
  else state = 'none';
  if (state === 'active' || state === 'error') U.storageEnableAt = 0;
  // handed to the engine, which never started it: said out loud, with the same button to try again —
  // never a spinner that quietly turns back into an offer
  if (U.storageEnableAt && !pendingEnable && state === 'offer') {
    U.storageEnableAt = 0;
    U.storageAdmin = { phase: null, error: 'Travel Cat didn’t start — the switch went back too soon. Flip it and tap Erase & enable again.' };
    U.storageSheetSig = '';
  }
  return {
    s, ex, present, state, degraded: !!s.degraded,
    device: s.device || null, model: s.model || null, size: Number(s.size) || 0,
    free: Number(ex.free) || 0, configured: !!ex.configured, active: !!ex.active,
    busy: ex.busy || null, error: ex.error || null, label: ex.label || 'travelcat-extroot',
    stopping: state === 'reboot_required' && !!ex.active,
  };
}

function tailscaleInfo(st) {
  const s = (st && st.storage && typeof st.storage === 'object') ? st.storage : freshStorage();
  const ex = s.extroot || {};
  const extras = s.extras || {};
  const t = extras.tailscale || {};
  const state = t.state || (t.connected ? 'connected' : t.installed ? 'installed' : 'not_installed');
  // The engine installs Tailscale as its own step (installed:true, auth_url:null) and
  // waits for an explicit Connect Tailscale; do not keep the optimistic pending spinner
  // locked for 15 s after that installed state arrives.
  const settledInstalled = t.installed && state === 'installed' && ex.busy !== 'install';
  const pending = !!(U.tailscalePendingAt && Date.now() - U.tailscalePendingAt < 15000
    && !t.error && !t.connected && !t.auth_url && !settledInstalled && !(t.installed && state === 'needs_login'));
  if (t.error || t.connected || t.auth_url || settledInstalled || (t.installed && state === 'needs_login')) U.tailscalePendingAt = 0;
  const busy = ex.busy === 'install' || state === 'connecting' || pending;
  return {
    installed: !!t.installed, connected: !!t.connected, enabled: !!t.enabled,
    state, authUrl: t.auth_url || null, qr: t.qr || null, error: t.error || null,
    busy, installing: ex.busy === 'install' || (pending && !t.installed),
  };
}

function tailscaleActive(st) {
  const t = tailscaleInfo(st);
  return t.connected || t.enabled;
}

function renderStorage(st) {
  const v = storageView(st);
  const row = $('#row-storage');
  const notice = $('#storage-banner');
  if (v.degraded) {
    if (row) row.dataset.tone = 'error';
    setText($('#storage-label'), 'Travel Cat needs a restart');
    setText($('#storage-sub'), 'USB storage was removed — restart to recover');
    if (notice) setHidden(notice, true);
    return;
  }
  if (row) {
    const tone = v.state === 'active' ? 'on'
      : (v.state === 'missing' || v.state === 'reboot_required' || v.state === 'formatting') ? 'warn'
      : v.state === 'error' ? 'error' : 'none';
    if (row.dataset.tone !== tone) row.dataset.tone = tone;
  }
  const errText = v.state === 'error' ? storageErrorText(v.error || '') : '';
  let label = 'Extra storage';
  let sub = 'No USB stick plugged in';
  if (v.state === 'offer') {
    label = 'Add features with this USB stick';
    sub = `${v.model || 'USB stick'} · ${formatBytes(v.size)}`;
  } else if (v.state === 'formatting') {
    label = 'Setting up your USB stick…';
    sub = 'Keep it plugged in and powered on';
  } else if (v.state === 'reboot_required') {
    label = v.stopping ? 'Restart to finish stopping extras' : 'Restart to turn on extras';
    sub = v.stopping ? 'Tap to finish — nothing on the stick is erased' : 'USB stick is ready — restart Travel Cat to finish';
  } else if (v.state === 'active') {
    label = 'Extra storage active';
    sub = `${v.model ? v.model + ' · ' : ''}${v.free > 0 ? formatBytes(v.free) + ' free' : 'free space unknown'}`;
  } else if (v.state === 'missing') {
    label = 'USB stick disconnected';
    sub = 'Extras are off — plug it back in and restart Travel Cat';
  } else if (v.state === 'error') {
    label = 'Extra storage needs attention';
    sub = errText;
  }
  setText($('#storage-label'), label);
  setText($('#storage-sub'), sub);

  const banner = $('#storage-banner');
  if (!banner) return;
  let show = false, bTitle = '', bSub = '';
  if (v.state === 'missing') {
    show = true; bTitle = 'USB stick disconnected — extras are off'; bSub = 'Plug it back in and restart Travel Cat';
  } else if (v.state === 'reboot_required') {
    show = true;
    bTitle = v.stopping ? 'Restart to finish stopping extras' : 'Restart to turn on extras';
    bSub = 'Tap for Restart Travel Cat';
  } else if (v.state === 'formatting') {
    show = true; bTitle = 'Setting up your USB stick…'; bSub = 'Keep it plugged in — tap to watch';
  } else if (v.state === 'error') {
    show = true; bTitle = 'Extra storage needs attention'; bSub = errText;
  }
  setHidden(banner, !show);
  if (show) {
    setText($('#storage-banner-title'), bTitle);
    setText($('#storage-banner-sub'), bSub);
  }
}

function storageActButton(spec) {
  const kindClass = spec.kind === 'primary' ? 'btn-primary' : spec.kind === 'danger' ? 'btn-danger' : spec.kind === 'ghost' ? 'btn-ghost' : '';
  const b = el('button', {
    type: 'button', class: `btn ${kindClass}`.trim(), id: spec.id || null, disabled: !!spec.disabled,
  }, spec.label);
  b.addEventListener('click', spec.fn);
  return b;
}

function openStorageSheet() {
  U.storageSheetSig = '';
  openSheet({
    type: 'storage',
    title: 'Extra storage',
    body: [el('div', { id: 'storage-sheet-body', class: 'sheet-stack storage-sheet-body', 'aria-live': 'polite' })],
    actions: [],
  });
  renderStorageSheet();
}

function storageSpinnerRow(msg, id) {
  return el('div', { class: 'sheet-spinner-row', id: id || null, role: 'status', 'aria-live': 'polite' },
    el('div', { class: 'spinner', 'aria-hidden': 'true' }),
    el('span', { class: 'sheet-status' }, msg));
}

function renderStorageSheet() {
  if (!U.sheet || U.sheet.type !== 'storage') return;
  const bodyEl = $('#storage-sheet-body');
  const actionsEl = $('#sheet-actions');
  if (!bodyEl || !actionsEl) return;
  const v = storageView(S.state);
  const ts = tailscaleInfo(S.state);
  const online = S.state.state === 'ONLINE';
  const adminPhase = U.storageAdmin && U.storageAdmin.phase;
  const adminErr = (U.storageAdmin && U.storageAdmin.error) || '';
  const adminNote = (U.storageAdmin && U.storageAdmin.note) || '';
  const sig = JSON.stringify([adminPhase, adminErr, adminNote, v.state, v.device, v.model, v.size, v.free, v.error,
    v.busy, v.active, ts.installed, ts.connected, ts.enabled, ts.state, ts.busy, ts.authUrl, ts.error,
    ts.qr, online]);
  if (U.storageSheetSig === sig) return;
  U.storageSheetSig = sig;

  const nodes = [];
  const acts = [];
  const act = (label, kind, id, fn, disabled) => acts.push({ label, kind, id, fn, disabled: !!disabled });
  const p = (cls, ...kids) => el('p', { class: cls }, ...kids);
  let title = 'Extra storage';
  let busyView = false;

  if (adminPhase) {
    title = 'One quick switch';
    busyView = true;
    if (adminPhase === 'wait') {
      nodes.push(p('sheet-text', 'Flip the switch on the side of Travel Cat to allow formatting this USB stick. It unlocks for 60 seconds.'));
      nodes.push(el('p', { class: 'sheet-status', id: 'storage-admin-wait', role: 'status' }, adminNote || 'Waiting for the side switch…'));
      act('Cancel', 'ghost', 'storage-admin-cancel', () => closeSheet());
    } else {
      nodes.push(storageSpinnerRow('Unlocked — setting up your USB stick…', 'storage-admin-wait'));
      act('Setting up…', 'primary', 'storage-admin-sending', () => {}, true);
    }
  } else if (v.state === 'none') {
    title = 'Extra storage';
    nodes.push(p('sheet-text', 'No USB stick plugged in.'));
    nodes.push(p('sheet-text', 'Plug a USB stick into Travel Cat to add extra storage for optional extras. The USB stick uses Travel Cat’s only USB port.'));
    nodes.push(p('sheet-text', 'Nothing happens automatically — Travel Cat never formats or erases a stick on its own.'));
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  } else if (v.state === 'offer') {
    title = 'Add features with this USB stick';
    nodes.push(el('p', { class: 'storage-stick-line', id: 'storage-stick-line' }, `${v.model || 'USB stick'} · ${formatBytes(v.size)}`));
    nodes.push(p('inline-note warn', el('b', {}, 'Everything on this stick will be erased.'), ' Travel Cat will format it to add extra storage.'));
    nodes.push(p('sheet-text', 'The USB stick uses Travel Cat’s only USB port. Keep it plugged in and Travel Cat powered on while it works.'));
    nodes.push(p('sheet-text', 'Travel Cat will restart to finish. Nothing happens automatically — nothing is erased until you tap Erase & enable.'));
    nodes.push(p('sheet-text', 'You’ll flip the switch on the side of Travel Cat to allow formatting.'));
    act('Erase & enable', 'danger', 'storage-erase-confirm', () => beginStorageEnableFlow());
    act('Cancel', 'ghost', 'storage-cancel', () => closeSheet());
  } else if (v.state === 'formatting') {
    title = 'Setting up your USB stick';
    busyView = true;
    nodes.push(storageSpinnerRow('Setting up your USB stick…', 'storage-busy'));
    nodes.push(p('sheet-text', 'Erasing the stick and getting it ready for extra storage. This can take a minute — keep the stick plugged in and Travel Cat powered on.'));
    nodes.push(p('sheet-text', 'The USB stick uses Travel Cat’s only USB port. Travel Cat will restart to finish when it’s ready.'));
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  } else if (v.state === 'reboot_required') {
    if (v.stopping) {
      title = 'Restart to finish';
      nodes.push(p('sheet-text', 'Travel Cat will restart to finish stopping extra storage and its extras. Nothing on the USB stick is erased.'));
    } else {
      title = 'Restart to turn on extras';
      nodes.push(p('sheet-text', 'The USB stick is ready. Travel Cat will restart to finish — about 30 seconds.'));
    }
    nodes.push(p('sheet-text', 'Keep the stick plugged in while Travel Cat restarts. The USB stick uses Travel Cat’s only USB port.'));
    if (v.model) nodes.push(p('storage-stick-line', `${v.model} · ${formatBytes(v.size)}`));
    act('Restart Travel Cat', 'primary', 'storage-restart', () => { closeSheet(); startReboot(); });
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  } else if (v.state === 'active') {
    title = 'Extra storage';
    const freeTxt = v.free > 0 ? `${formatBytes(v.free)} free` : 'free space unknown';
    nodes.push(el('p', { class: 'storage-active-line sheet-status', id: 'storage-active-line' }, `Extra storage active · ${freeTxt}`));
    nodes.push(el('p', { class: 'storage-stick-line', id: 'storage-stick-line' }, `${v.model || 'USB stick'} · ${formatBytes(v.size)}`));
    nodes.push(p('sheet-text', 'Keep the stick plugged in while Travel Cat is on. The USB stick uses Travel Cat’s only USB port. If you unplug it while Travel Cat is on, extras turn off until you plug it back in and restart.'));
    nodes.push(el('h3', { class: 'group-title', id: 'storage-extras-heading' }, 'Extras'));

    const card = el('div', { class: 'vpn-profile', id: 'storage-tailscale', 'aria-labelledby': 'storage-tailscale-name' });
    const tsLabel = ts.busy
      ? (ts.installed || ts.state === 'needs_login' ? 'Connecting…' : 'Adding…')
      : ts.connected ? 'Connected'
      : ts.state === 'needs_login' ? 'Needs sign-in'
      : ts.installed ? 'Added'
      : ts.error ? 'Didn’t work'
      : 'Not added';
    const tsStatusCls = 'vpn-status' + (ts.connected ? ' on' : ts.error ? ' bad' : (ts.busy || ts.installed || ts.state === 'needs_login') ? ' wait' : '');
    card.append(el('div', { class: 'vpn-head' },
      el('span', { class: 'vpn-name', id: 'storage-tailscale-name' }, 'Tailscale'),
      el('span', { class: 'vpn-provider' }, 'Experimental'),
      el('span', { class: tsStatusCls, id: 'storage-tailscale-status' }, tsLabel)));
    card.append(el('p', { class: 'vpn-meta', id: 'storage-tailscale-caveat' },
      'Optional and experimental. Needs internet (downloads 10 MB). This uses a lot of Travel Cat’s memory and may make it slow. Home VPN and Mullvad work without a USB stick.'));
    if (ts.busy) {
      card.append(storageSpinnerRow(ts.installed || ts.state === 'needs_login'
        ? 'Connecting Tailscale… Keep Travel Cat online.'
        : 'Adding Tailscale… Keep Travel Cat online and powered on.', 'storage-tailscale-busy'));
    }
    if (ts.error) {
      card.append(el('p', { class: 'vpn-profile-err', id: 'storage-tailscale-error', role: 'alert' }, storageErrorText(ts.error)));
    }
    if (ts.connected) {
      card.append(el('p', { class: 'vpn-meta', id: 'storage-tailscale-state' },
        'Tailscale is connected. Remote access is on — it may use a lot of memory and slow Travel Cat.'));
    } else if (ts.installed || ts.state === 'needs_login') {
      if (ts.authUrl) {
        card.append(el('p', { class: 'vpn-meta' }, 'Open this sign-in link in your browser to approve Travel Cat:'));
        card.append(el('p', { class: 'storage-auth-url', id: 'storage-auth-url' }, ts.authUrl));
        if (/^https?:\/\//i.test(ts.authUrl)) {
          card.append(el('a', {
            class: 'btn', id: 'storage-auth-link', href: ts.authUrl,
            target: '_blank', rel: 'noopener noreferrer',
          }, 'Open sign-in link'));
        }
        if (ts.qr && (/^data:image\/(png|jpeg|webp|svg\+xml);/i.test(ts.qr) || ts.qr.startsWith('/'))) {
          card.append(el('img', { class: 'storage-qr', id: 'storage-auth-qr', src: ts.qr, alt: 'Tailscale sign-in QR code', width: '148', height: '148' }));
          card.append(el('p', { class: 'storage-qr-note' }, 'Or scan this code with your phone.'));
        }
        card.append(el('p', { class: 'vpn-meta' }, 'The screen updates on its own after you approve Travel Cat.'));
      } else if (!ts.busy) {
        card.append(el('p', { class: 'vpn-meta', id: 'storage-tailscale-state' },
          'Tailscale is added. Tap Connect Tailscale to get a sign-in link.'));
      }
    }
    const cardActs = el('div', { class: 'storage-extra-actions' });
    if (ts.connected) {
      const dis = el('button', {
        type: 'button', class: 'btn btn-ghost', id: 'storage-disconnect-tailscale', disabled: ts.busy,
      }, 'Disconnect Tailscale');
      dis.addEventListener('click', disconnectTailscale);
      const rem = el('button', {
        type: 'button', class: 'btn btn-ghost btn-forget', id: 'storage-remove-tailscale', disabled: ts.busy,
      }, 'Remove Tailscale');
      rem.addEventListener('click', openTailscaleRemoveSheet);
      cardActs.append(dis, rem);
    } else if (ts.installed || ts.state === 'needs_login') {
      const conn = el('button', {
        type: 'button', class: 'btn btn-primary', id: 'storage-connect-tailscale', disabled: ts.busy,
      }, ts.busy ? 'Connecting…' : 'Connect Tailscale');
      conn.addEventListener('click', openTailscaleSheet);
      const rem = el('button', {
        type: 'button', class: 'btn btn-ghost btn-forget', id: 'storage-remove-tailscale', disabled: ts.busy,
      }, 'Remove Tailscale');
      rem.addEventListener('click', openTailscaleRemoveSheet);
      cardActs.append(conn, rem);
    } else {
      const add = el('button', {
        type: 'button', class: 'btn btn-primary', id: 'storage-add-tailscale', disabled: ts.busy,
      }, ts.busy ? 'Adding…' : 'Add Tailscale');
      add.addEventListener('click', openTailscaleSheet);
      cardActs.append(add);
    }
    card.append(cardActs);
    nodes.push(card);

    act('Restart Travel Cat', 'plain', 'storage-restart-sheet', openRebootSheet, ts.busy);
    act('Stop using this stick', 'plain', 'storage-stop', openStorageStopSheet, ts.busy);
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  } else if (v.state === 'missing') {
    title = 'USB stick disconnected';
    nodes.push(p('inline-note warn', el('b', {}, 'USB stick disconnected — extras are off.'), ' Plug it back in and restart Travel Cat.'));
    nodes.push(p('sheet-text', 'Travel Cat still works normally for Wi-Fi and protection.'));
    nodes.push(p('sheet-text', 'Nothing on the USB stick is erased — it’s just not connected right now.'));
    nodes.push(p('sheet-text', 'Keep the stick plugged in while Travel Cat is on. The USB stick uses Travel Cat’s only USB port.'));
    act('Restart Travel Cat', 'primary', 'storage-restart', () => { closeSheet(); startReboot(); });
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  } else {
    title = 'Extra storage needs attention';
    const errTxt = storageErrorText(v.error || '');
    nodes.push(el('p', { class: 'inline-note error', id: 'storage-error-text', role: 'alert' }, errTxt));
    nodes.push(p('sheet-text', 'Nothing happens on its own — you can try again or use another USB stick.'));
    if (v.present && v.device) {
      nodes.push(el('p', { class: 'storage-stick-line', id: 'storage-stick-line' }, `${v.model || 'USB stick'} · ${formatBytes(v.size)}`));
      act('Erase & try again', 'danger', 'storage-retry-enable', () => beginStorageEnableFlow());
    } else if (v.configured) {
      act('Restart Travel Cat', 'primary', 'storage-restart', () => { closeSheet(); startReboot(); });
    }
    act('Close', 'ghost', 'storage-close', () => closeSheet());
  }

  setText($('#sheet-title'), title);
  bodyEl.replaceChildren(...nodes);
  if (busyView) bodyEl.setAttribute('aria-busy', 'true'); else bodyEl.removeAttribute('aria-busy');
  actionsEl.replaceChildren(...acts.map(storageActButton));
  setSheetError(adminPhase ? '' : adminErr);
}

async function beginStorageEnableFlow() {
  if (!U.sheet || U.sheet.type !== 'storage' || (U.storageAdmin && U.storageAdmin.phase)) return;
  const v = storageView(S.state);
  if (!v.present || !v.device) {
    U.storageAdmin = { phase: null, error: 'That USB stick is no longer connected. Plug it in and try again.' };
    U.storageSheetSig = '';
    renderStorageSheet();
    return;
  }
  const seq = U.sheet.seq;
  U.storageAdmin = { phase: 'wait', error: '', note: '' };
  U.storageSheetSig = '';
  renderStorageSheet();
  startAdminWait('storage', seq, async () => {
    U.storageAdmin = { phase: 'sending', error: '' };
    U.storageSheetSig = '';
    renderStorageSheet();
    await postStorageEnable(seq, v);
  }, () => {
    U.storageAdmin = { phase: 'wait', error: '', note: ADMIN_REARM_HINT };
    U.storageSheetSig = '';
    renderStorageSheet();
  }, () => {
    U.storageAdmin = { phase: null, error: 'Travel Cat didn’t feel the switch in the last five minutes. Flip it, then tap Erase & enable.' };
    U.storageSheetSig = '';
    renderStorageSheet();
  });
}

async function postStorageEnable(seq, v) {
  if (!U.sheet || U.sheet.type !== 'storage' || U.sheet.seq !== seq) return;
  try {
    await api('storage.enable', { device: v.device, size: v.size, confirm: 'erase' });
  } catch (err) {
    if (!U.sheet || U.sheet.type !== 'storage' || U.sheet.seq !== seq) return;
    const msg = err && err.code === 'admin'
      ? 'The unlock expired — flip the side switch again and tap Erase & enable.'
      : (storageErrMessage(err) || 'That stick could not be formatted — try another USB stick.');
    U.storageAdmin = { phase: null, error: msg };
    U.storageSheetSig = '';
    renderStorageSheet();
    return;
  }
  U.storageAdmin = { phase: null, error: '' };
  U.storageEnableAt = Date.now();
  U.storageSheetSig = '';
  renderStorageSheet();
  tick();
  schedulePoll(350);
}

function openStorageStopSheet() {
  openSheet({
    type: 'storage-stop',
    title: 'Stop using this stick?',
    body: [
      el('p', { class: 'sheet-text' }, 'Travel Cat will go back to its built-in storage. Nothing on the USB stick is erased — you can use it again later.'),
      el('p', { class: 'sheet-text' }, 'Extras on the stick, like Tailscale, will stop. Travel Cat may restart to finish.'),
    ],
    actions: [
      { id: 'storage-disable-btn', label: 'Stop using this stick', kind: 'primary', onClick: stopUsingStorage },
      { id: 'storage-disable-cancel', label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

async function stopUsingStorage() {
  const seq = U.sheet && U.sheet.seq;
  const btn = $('#storage-disable-btn');
  if (btn) btn.disabled = true;
  setSheetError('');
  try {
    await api('storage.disable', {});
  } catch (err) {
    if (!U.sheet || U.sheet.seq !== seq) return;
    if (btn) btn.disabled = false;
    setSheetError(storageErrMessage(err) || 'Couldn’t stop using the stick — try again.');
    return;
  }
  if (!U.sheet || U.sheet.seq !== seq) return;
  closeSheet();
  toast('Extra storage is stopping — restart Travel Cat to finish.', 2800);
  await tick();
  render();
}

function openTailscaleSheet() {
  const ts = tailscaleInfo(S.state);
  const online = S.state.state === 'ONLINE';
  const vpnInfo = vpnUiState(S.state);
  const activeVpn = vpnInfo.activeProf || vpnInfo.profiles.find((p) => p.active === true) || null;
  const conflict = !!activeVpn;
  const isConnect = ts.installed || ts.state === 'needs_login';
  const title = isConnect ? 'Connect Tailscale' : 'Add Tailscale';
  const body = [];
  body.push(el('p', { class: 'sheet-text' }, 'Tailscale is an optional, experimental extra that runs on the USB stick.'));
  body.push(el('p', { class: 'sheet-text' }, 'Needs internet (downloads 10 MB). This uses a lot of Travel Cat’s memory and may make it slow.'));
  if (conflict) {
    body.push(el('p', { class: 'inline-note warn', id: 'tailscale-vpn-warn' },
      `Your ${activeVpn.name || 'VPN'} VPN is on. Tailscale and a VPN can’t run at the same time — Travel Cat will turn off ${activeVpn.name || 'that VPN'} first.`));
  }
  if (!online) {
    body.push(el('p', { class: 'inline-note warn', id: 'tailscale-offline-note' },
      'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).'));
  }
  body.push(el('p', { class: 'sheet-text' }, 'Keep the USB stick plugged in while Travel Cat is on. The USB stick uses Travel Cat’s only USB port. Nothing installs or connects until you tap.'));
  const label = !online ? 'Connect to Wi-Fi first'
    : conflict ? (isConnect ? 'Turn off VPN & connect Tailscale' : 'Turn off VPN & add Tailscale')
    : (isConnect ? 'Connect Tailscale' : 'Add Tailscale');
  const actions = [
    { id: 'tailscale-install-btn', label, kind: 'primary', disabled: !online,
      onClick: () => doTailscaleAction(conflict ? activeVpn : null, isConnect) },
    { id: 'tailscale-cancel', label: 'Cancel', kind: 'ghost', onClick: closeSheet },
  ];
  if (!online) {
    actions.splice(1, 0, {
      id: 'tailscale-goto-wifi', label: 'Go to Wi-Fi networks', kind: 'ghost',
      onClick: () => { closeSheet(); go('#networks'); },
    });
  }
  openSheet({ type: 'tailscale-install', title, body, actions });
  if (ts.error) setSheetError(storageErrorText(ts.error));
}

async function doTailscaleAction(activeVpn, isConnect) {
  const seq = U.sheet && U.sheet.seq;
  if (S.state.state !== 'ONLINE') {
    setSheetError('No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).');
    return;
  }
  const btn = $('#tailscale-install-btn');
  const origLabel = btn ? btn.textContent : '';
  for (const b of $$('#sheet-actions button')) b.disabled = true;
  if (btn) setText(btn, activeVpn ? 'Turning off VPN…' : (isConnect ? 'Connecting…' : 'Adding…'));
  setSheetError('');
  try {
    if (activeVpn) {
      await api('vpn.disconnect', {});
      try { applyState(await api('state')); } catch (err) { /* poll catches up */ }
    }
    await api(isConnect ? 'extras.connect' : 'extras.install', { name: 'tailscale' });
  } catch (err) {
    if (!U.sheet || U.sheet.type !== 'tailscale-install' || U.sheet.seq !== seq) return;
    for (const b of $$('#sheet-actions button')) { if (b.id !== 'tailscale-cancel') b.disabled = false; }
    if (btn) setText(btn, origLabel);
    const msg = err && err.code === 'online'
      ? 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).'
      : (storageErrMessage(err) || 'Tailscale didn’t install — check the internet connection and try again.');
    setSheetError(msg);
    return;
  }
  if (!U.sheet || U.sheet.type !== 'tailscale-install' || U.sheet.seq !== seq) return;
  U.tailscalePendingAt = Date.now();
  U.storageSheetSig = '';
  closeSheet();
  openStorageSheet();
  tick();
  schedulePoll(300);
}

function openTailscaleRemoveSheet() {
  openSheet({
    type: 'storage-remove-extra',
    title: 'Remove Tailscale?',
    body: [
      el('p', { class: 'sheet-text' }, 'Tailscale will be turned off and removed from the USB stick. Your Wi-Fi, protection and other settings stay.'),
      el('p', { class: 'sheet-text' }, 'Extra storage stays set up on the stick — only Tailscale is removed. Nothing else on the stick is erased.'),
      el('p', { class: 'sheet-text' }, 'Home VPN and Mullvad work without a USB stick if you need a VPN later.'),
    ],
    actions: [
      { id: 'tailscale-remove-btn', label: 'Remove Tailscale', kind: 'danger', onClick: async () => {
          const btn = $('#tailscale-remove-btn');
          if (btn) btn.disabled = true;
          setSheetError('');
          try {
            await api('extras.remove', { name: 'tailscale' });
          } catch (err) {
            if (btn) btn.disabled = false;
            setSheetError(storageErrMessage(err) || 'Couldn’t remove Tailscale — try again.');
            return;
          }
          U.tailscalePendingAt = 0;
          closeSheet();
          toast('Tailscale removed.', 2200);
          await tick();
          U.storageSheetSig = '';
          openStorageSheet();
        } },
      { id: 'tailscale-remove-cancel', label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

async function disconnectTailscale() {
  const btn = $('#storage-disconnect-tailscale');
  if (btn) btn.disabled = true;
  setSheetError('');
  try {
    await api('extras.disconnect', { name: 'tailscale' });
  } catch (err) {
    if (btn) btn.disabled = false;
    setSheetError(storageErrMessage(err) || 'Couldn’t disconnect Tailscale — try again.');
    return;
  }
  U.tailscalePendingAt = 0;
  toast('Tailscale disconnected.', 2200);
  await tick();
  U.storageSheetSig = '';
  renderStorageSheet();
  schedulePoll(350);
}

async function waitTailscaleOff(timeoutMs) {
  const end = Date.now() + (timeoutMs || 15000);
  while (Date.now() < end) {
    try {
      applyState(await api('state'));
    } catch (err) {
      if (err && (err.offline || err.code === 'offline' || err.code === 'unreachable')) return false;
    }
    const t = tailscaleInfo(S.state);
    if (t.error) return false;
    if (!t.installed && !t.connected && !t.enabled) return true;
    await sleep(350);
  }
  return false;
}

function openTailscaleVpnConflictSheet(p) {
  openSheet({
    type: 'vpn-tailscale-conflict',
    title: 'Turn off Tailscale first?',
    body: [
      el('p', { class: 'sheet-text' }, 'Tailscale and a VPN can’t run at the same time on Travel Cat.'),
      el('p', { class: 'sheet-text' }, `To connect ${p.name || 'this VPN'}, Travel Cat will turn off and remove Tailscale from the USB stick. Your VPN profile stays.`),
    ],
    actions: [
      { id: 'vpn-conflict-btn', label: 'Turn off Tailscale & connect', kind: 'primary', onClick: async () => {
          const btn = $('#vpn-conflict-btn');
          if (btn) btn.disabled = true;
          setSheetError('');
          try {
            await api('extras.remove', { name: 'tailscale' });
          } catch (err) {
            if (btn) btn.disabled = false;
            setSheetError(storageErrMessage(err) || 'Couldn’t turn off Tailscale — try again.');
            return;
          }
          if (btn) setText(btn, 'Turning off Tailscale…');
          const off = await waitTailscaleOff(15000);
          if (!off) {
            if (btn) { btn.disabled = false; setText(btn, 'Turn off Tailscale & connect'); }
            setSheetError('Couldn’t turn off Tailscale — try again.');
            return;
          }
          U.tailscalePendingAt = 0;
          closeSheet();
          toggleVpnProfile(p, false, true);
        } },
      { id: 'vpn-conflict-cancel', label: 'Cancel', kind: 'ghost', onClick: closeSheet },
    ],
  });
}

/* ---------- install as app ---------- */
let deferredPrompt = null;

/* The cat's publicly trusted https address (DESIGN §install): the router serves these same
 * files on :443 with a real Let's Encrypt cert, and its dnsmasq pins the name to the router
 * on its own LAN — so the trusted address works with no internet uplink. Browsers only
 * offer the real install (service worker, one tap, own window) on a secure origin; plain
 * http stays the always-working fallback. iOS's Add to Home Screen opens full screen on
 * either address, so only the browsers that need https are pointed there. */
const HTTPS_URL = 'https://travelcat.tyler-browning.com/travelcat/';
const canInstallAsApp = () => isIOS() || window.isSecureContext;
const httpsHint = () => el('p', { class: 'install-note' },
  'Best experience: open ',
  el('a', { class: 'link-btn', href: HTTPS_URL, target: '_blank', rel: 'noopener noreferrer' },
    'travelcat.tyler-browning.com/travelcat/'),
  ' — Travel Cat’s trusted address, right on its own Wi-Fi — and tap Install app there.');

function installHow(compact) {
  const wrap = el('div', { class: 'install-how' });
  if (isStandalone()) {
    wrap.append(el('p', { class: 'install-note' }, 'Travel Cat is already on your home screen.'));
    return wrap;
  }
  if (isIOS()) {
    wrap.append(el('ol', { class: 'steps' },
      el('li', null, 'Tap the ', el('b', null, 'Share'), ' button ', icon('ic-share', 'icon inline-icon'), ' in your browser toolbar.'),
      el('li', null, 'Scroll down and tap ', el('b', null, 'Add to Home Screen'), '.'),
      el('li', null, 'Tap ', el('b', null, 'Add'), ' — Travel Cat’s face appears on your home screen.')));
    if (!compact) {
      wrap.append(el('p', { class: 'install-note' }, 'Works right now over your own Wi-Fi — no app store needed. It opens full screen, like an app.'));
      wrap.append(el('p', { class: 'install-note muted' }, 'If you see an ', el('b', null, 'Open as Web App'), ' switch, leave it on.'));
    }
    return wrap;
  }
  if (isAndroid()) {
    const secure = window.isSecureContext;
    wrap.append(el('ol', { class: 'steps' },
      el('li', null, 'Open your browser menu ', el('b', null, '⋮'), '.'),
      el('li', null, 'Tap ', el('b', null, secure ? 'Install app' : 'Install and create shortcut'),
        ' (older Chrome: ', el('b', null, 'Add to Home screen'), ').'),
      secure
        ? el('li', null, 'Confirm ', el('b', null, 'Install'), ' — Travel Cat opens full screen, like an app.')
        : el('li', null, 'Tap ', el('b', null, 'Create shortcut'), ', then ', el('b', null, 'Add'),
          ' — Travel Cat’s face appears on your home screen.')));
    if (!compact) {
      wrap.append(el('p', { class: 'install-note' }, secure
        ? 'Travel Cat gets its own icon and window, with no browser bars.'
        : 'The shortcut opens Travel Cat in Chrome.'));
    }
    if (!secure) wrap.append(httpsHint());
    return wrap;
  }
  wrap.append(el('p', { class: 'install-note' }, window.isSecureContext
    ? 'Use the install icon in your browser’s address bar, or the browser menu → Cast, save and share → Install page as app.'
    : 'Browsers offer one-tap app install on secure (https) addresses. On this plain-http address: browser menu → Cast, save and share → Create shortcut… to pin Travel Cat on your desktop.'));
  if (!window.isSecureContext) wrap.append(httpsHint());
  if (!compact) {
    wrap.append(el('p', { class: 'install-note muted' }, 'On iPhone, open this page in Safari and tap Share → Add to Home Screen — that works right now.'));
  }
  return wrap;
}

function renderInstall() {
  const installed = isStandalone() || U.installed;
  setHidden($('#row-install'), installed);
  setText($('#install-label'), canInstallAsApp() ? 'Install app' : 'Add to Home screen');
  setText($('#install-sub'), U.installReady ? 'One tap — right here'
    : isIOS() ? 'Opens full screen, like an app'
    : window.isSecureContext ? 'Install from your browser'
    : isAndroid() ? 'Shortcut — opens in Chrome' : 'Pin to your desktop');
  if (U.wtOpen) renderWtDone();
}

function renderWtDone() {
  const copy = $('#wt-done-copy');
  if (!copy || !U.wtOpen) return;
  const standalone = isStandalone() || U.installed;
  const fam = S.state.family_name ? `, ${S.state.family_name}` : '';
  setText(copy, standalone
    ? `You’re all set${fam}. Travel Cat is ready whenever you are.`
    : `One last thing${fam} — put Travel Cat on your home screen ${canInstallAsApp() ? 'so it opens like an app' : 'so it’s one tap away'}.`);
  // the one thing the first five minutes never said: the cat's own Wi-Fi has no password until someone adds one
  setHidden($('#wt-wifi-note'), !!S.state.wifi_password_set);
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
  const app = canInstallAsApp();
  openSheet({
    type: 'install',
    title: !app ? 'Add a Travel Cat shortcut'
      : isIOS() ? 'Add Travel Cat to your home screen' : 'Install Travel Cat',
    body: [
      el('p', { class: 'sheet-text' }, isIOS()
        ? 'Travel Cat lives on your home screen like a real app — full screen, its own icon, no app store.'
        : app ? 'Put Travel Cat on your home screen so it opens like an app.'
          : isAndroid() ? 'One tap on your home screen brings you back here in Chrome. For the full-screen app, use Travel Cat’s trusted address below.'
            : 'The shortcut brings you back here in your browser. For the full-screen app, use Travel Cat’s trusted address below.'),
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
  setText($('#wt-name'), S.state.display_name || 'Travel Cat');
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

function walkthroughDue() {   // the walkthrough is about to lie over whatever is on screen: not finished, not put away this
  return !U.wtResume && !S.state.walkthrough_done && !wtPending() && sessionStorage.getItem('tc-wt-dismissed') !== '1';   // session, and not put off ("Pick a network now")
}
function maybeOpenWalkthrough() {
  if (U.wtOpen || U.sheet || !S.loaded || S.connLost || U.rebooting) return;
  if (!walkthroughDue()) return;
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

/* ---------- Travel Cat Library (mini-NAS: photos, music, videos, files) ---------- */
const LIB_DIRS = ['Photos', 'Music', 'Videos', 'Files', 'Backups', 'Shared'];
const LIB_VIDEO_OK = ['mp4', 'm4v', 'mov', 'webm', 'ogv'];
const LIB_IMAGE_OK = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'avif'];

function libOf(st) {
  return (st && st.storage && st.storage.library && typeof st.storage.library === 'object')
    ? st.storage.library : freshLibrary();
}
function libExt(name) {
  const m = /\.([A-Za-z0-9]+)$/.exec(String(name || ''));
  return m ? m[1].toLowerCase() : '';
}
function libBase(path) {
  const p = String(path || '');
  const i = p.lastIndexOf('/');
  return i < 0 ? p : p.slice(i + 1);
}
function libFolder(path) {
  const p = String(path || '');
  const i = p.lastIndexOf('/');
  return i < 0 ? '' : p.slice(0, i);
}
function mediaUrl(path) {
  const enc = String(path || '').split('/').map(encodeURIComponent).join('/');
  return `${MEDIA_BASE}/${enc}`;
}
function libAuthToken() {
  try { return localStorage.getItem('tc-library-auth') || ''; } catch (err) { return ''; }
}
function setLibAuth(pw) {
  try {
    if (pw) localStorage.setItem('tc-library-auth', btoa('family:' + pw));
    else localStorage.removeItem('tc-library-auth');
  } catch (err) { /* private mode */ }
}
function libAuthHeaders() {
  const t = libAuthToken();
  return t ? { Authorization: 'Basic ' + t } : {};
}
async function libApi(op, body) {
  return api(op, body || {}, libAuthHeaders());
}
async function libGet(op, params) {
  if (S.demo) return mockApi(op, params || {});
  let url = `${API}?op=${encodeURIComponent(op)}`;
  for (const k of Object.keys(params || {})) url += `&${encodeURIComponent(k)}=${encodeURIComponent(params[k])}`;
  const res = await fetch(url, { method: 'GET', cache: 'no-store' });
  let data = null;
  try { data = await res.json(); } catch (err) { data = null; }
  if (!res.ok || data == null) { const e = new Error('unreachable'); e.offline = true; throw e; }
  if (!Array.isArray(data) && data.error) { const e = new Error(data.error); e.code = data.error; e.data = data; throw e; }
  return data;
}
function libraryErrorText(raw) {
  const s = String(raw || '').trim();
  if (/too small|1 ?gib|size/i.test(s)) return 'That USB stick is too small — use a stick of at least 1 GB.';
  if (/formatted|format|erase/i.test(s)) return 'That stick could not be formatted — try another USB stick.';
  if (/in use|mounted|unmount/i.test(s)) return 'That USB stick is in use — unmount it first.';
  if (/could not be mounted/i.test(s)) return 'That stick could not be mounted — try another USB stick.';
  if (/not connected|unplug|removed/i.test(s)) return 'That USB stick was unplugged — plug it in and try again.';
  if (/full|space|reserve/i.test(s)) return 'Storage full — delete something to make room.';
  if (/changed/i.test(s)) return 'That USB stick changed — check it and try again.';
  if (s && /[a-z]/i.test(s)) return /[.!?]$/.test(s) ? s : `${s}.`;
  return 'Something went wrong with the Library — try again or use another stick.';
}
function libraryView(st) {
  const lib = libOf(st);
  const stor = (st && st.storage && typeof st.storage === 'object') ? st.storage : {};
  const pending = !!(U.lib.enableAt && Date.now() - U.lib.enableAt < ADMIN_FORMAT_MS);
  let mode = lib.mode;
  if (pending && (mode === 'offer' || mode === 'paused' || mode === 'error')) mode = 'formatting';
  if (mode === 'active' || mode === 'error') U.lib.enableAt = 0;
  // handed to the engine, which never started it: said out loud, with the same button to try again
  if (U.lib.enableAt && !pending && (mode === 'offer' || mode === 'paused')) {
    U.lib.enableAt = 0;
    U.lib.admin = { phase: null, error: 'Travel Cat didn’t start — the switch went back too soon. Flip it and tap Erase & set up again.' };
    U.lib.sheetSig = '';
  }
  const device = lib.device || stor.device || null;
  const model = lib.model || stor.model || null;
  const size = Number(lib.size) || Number(stor.size) || 0;
  return { ...lib, device, model, size, mode };
}
function libMascot(id, cls) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('class', cls || 'mascot');
  svg.setAttribute('viewBox', '0 0 96 96');
  svg.setAttribute('aria-hidden', 'true');
  const use = document.createElementNS('http://www.w3.org/2000/svg', 'use');
  use.setAttribute('href', '#' + (id || 'cat-offline'));
  svg.append(use);
  return svg;
}
function libEmpty(msg, actionLabel, actionFn) {
  const kids = [libMascot('cat-offline', 'mascot'), el('p', {}, msg)];
  if (actionLabel && actionFn) {
    const b = el('button', { type: 'button', class: 'btn btn-primary' }, actionLabel);
    b.addEventListener('click', actionFn);
    kids.push(b);
  }
  return el('div', { class: 'lib-empty' }, ...kids);
}
function libEntries() {
  const idx = U.lib.index || {};
  const raw = Array.isArray(idx.entries) ? idx.entries : [];
  return raw.filter((e) => e && typeof e.p === 'string' && e.p && !/(^|\/)\./.test(e.p));
}
function libIndexStale() {
  return !U.lib.indexLoaded || U.lib.indexDirty || !U.lib.indexAt || (Date.now() - U.lib.indexAt > 6000);
}
async function loadLibraryIndex(force) {
  if (U.lib.indexLoading) return;
  if (!force && !U.lib.indexDirty && U.lib.indexLoaded && (Date.now() - U.lib.indexAt < 6000)) return;
  if (S.demo) return;
  U.lib.indexLoading = true;
  try {
    const res = await fetch(`${API}?op=library.index`, { method: 'GET', cache: 'no-store' });
    if (!res.ok) return;
    const j = await res.json();
    if (j && Array.isArray(j.entries)) {
      U.lib.index = {
        entries: j.entries,
        counts: j.counts && typeof j.counts === 'object' ? j.counts : {},
        playlists: j.playlists && typeof j.playlists === 'object' ? j.playlists : {},
        truncated: !!j.truncated,
      };
      U.lib.indexLoaded = true;
      U.lib.indexDirty = false;
      U.lib.indexAt = Date.now();
      if (U.route === 'library') renderLibrary(S.state);
    }
  } catch (err) { /* offline: keep the last index */ } finally {
    U.lib.indexLoading = false;
  }
}

function renderLibraryHome(st) {
  const v = libraryView(st);
  const row = $('#row-library');
  if (row) {
    const tone = v.mode === 'active' ? 'on'
      : (v.mode === 'missing' || v.mode === 'paused' || v.mode === 'formatting') ? 'warn'
      : v.mode === 'error' ? 'error' : 'none';
    if (row.dataset.tone !== tone) row.dataset.tone = tone;
  }
  let sub = 'Add a USB stick to keep photos, music & files';
  let value = 'Set up';
  if (v.mode === 'offer') {
    sub = `${v.model || 'USB stick'} · ${formatBytes(v.size)} — tap to set up`;
    value = 'Set up';
  } else if (v.mode === 'formatting') {
    sub = 'Setting up your Library…'; value = 'Setting up';
  } else if (v.mode === 'active') {
    sub = v.total > 0 ? `${formatBytes(v.free)} free of ${formatBytes(v.total)}` : 'Ready';
    value = 'Open';
  } else if (v.mode === 'missing') {
    sub = 'USB stick removed — plug it back in'; value = 'Paused';
  } else if (v.mode === 'paused') {
    sub = 'Library is paused — tap to set up again'; value = 'Paused';
  } else if (v.mode === 'error') {
    sub = libraryErrorText(v.error); value = 'Fix';
  }
  setText($('#library-row-sub'), sub);
  setText($('#library-row-value'), value);

  const banner = $('#library-banner');
  if (!banner) return;
  let show = false, bTitle = '', bSub = '';
  if (v.mode === 'missing') {
    show = true; bTitle = 'Library paused — USB stick was removed'; bSub = 'Plug it back in — it resumes on its own';
  } else if (v.mode === 'paused') {
    show = true; bTitle = 'Library is paused'; bSub = 'Tap to set it up again';
  } else if (v.mode === 'formatting') {
    show = true; bTitle = 'Setting up your Library…'; bSub = 'Keep the stick plugged in — tap to watch';
  } else if (v.mode === 'error') {
    show = true; bTitle = 'Library needs attention'; bSub = libraryErrorText(v.error);
  }
  setHidden(banner, !show);
  if (show) {
    setText($('#library-banner-title'), bTitle);
    setText($('#library-banner-sub'), bSub);
  }
}

function renderLibrary(st) {
  const v = libraryView(st);
  const cat = st.cat || st.display_name || 'Travel Cat';
  setText($('#library-card-name'), cat);
  let freeTxt = 'Not set up yet';
  if (v.mode === 'active') freeTxt = v.total > 0 ? `${formatBytes(v.free)} free of ${formatBytes(v.total)}` : 'Ready';
  else if (v.mode === 'formatting') freeTxt = 'Setting up…';
  else if (v.mode === 'missing' || v.mode === 'paused') freeTxt = 'USB stick missing';
  setText($('#library-card-free'), freeTxt);
  const pct = v.total > 0 ? Math.max(0, Math.min(100, Math.round((v.used / v.total) * 100))) : 0;
  const bar = $('#library-bar');
  if (bar) bar.setAttribute('aria-valuenow', String(pct));
  const fill = $('#library-bar-fill');
  if (fill) fill.style.width = pct + '%';
  setHidden($('#library-missing'), v.mode !== 'missing');
  const note = $('#library-missing-note');
  if (note) {
    const showNote = v.mode === 'missing' || v.mode === 'paused';
    setHidden(note, !showNote);
    if (v.mode === 'missing') setText(note, 'Library paused — USB stick was removed. Plug it back in — it resumes on its own.');
    else if (v.mode === 'paused') setText(note, 'Library is paused. Set it up again to use it — nothing on the stick is erased until you confirm.');
  }
  setHidden($('#library-ram-warn'), !(v.mode === 'active' && tailscaleActive(st)));

  const tabs = ['photos', 'music', 'videos', 'files'];
  if (!tabs.includes(U.lib.tab)) U.lib.tab = 'photos';
  for (const t of tabs) {
    const btn = $('#lib-tab-' + t);
    const panel = $('#lib-panel-' + t);
    if (btn) btn.setAttribute('aria-selected', t === U.lib.tab ? 'true' : 'false');
    if (panel) setHidden(panel, t !== U.lib.tab);
  }
  const panel = $('#lib-panel-' + U.lib.tab);
  if (!panel) return;
  if (v.mode !== 'active') {
    const action = () => openLibrarySetupSheet();
    let msg = 'Add a USB stick to keep photos, music and files on Travel Cat.';
    let label = 'Set up Library';
    if (v.mode === 'missing') { msg = 'Library paused — USB stick was removed. Plug it back in.'; label = 'Plug it back in'; }
    else if (v.mode === 'paused') { msg = 'Library is paused. Set it up again — nothing is erased until you confirm.'; label = 'Set up Library'; }
    else if (v.mode === 'formatting') { msg = 'Setting up your Library — keep the stick plugged in.'; label = 'Watch progress'; }
    else if (v.mode === 'error') { msg = libraryErrorText(v.error); label = 'Try again'; }
    else if (v.mode === 'offer') { msg = `${v.model || 'USB stick'} · ${formatBytes(v.size)} is ready to set up.`; label = 'Set up Library'; }
    panel.replaceChildren(libEmpty(msg, label, action));
    return;
  }
  let content;
  if (U.lib.tab === 'photos') content = renderPhotosPanel(v);
  else if (U.lib.tab === 'music') content = renderMusicPanel(v);
  else if (U.lib.tab === 'videos') content = renderVideosPanel(v);
  else content = renderFilesPanel(v);
  panel.replaceChildren(...content);
}

function libUploadsNode() {
  if (!U.lib.uploads.length) return null;
  const wrap = el('div', { class: 'lib-uploads', id: 'lib-uploads' });
  for (const up of U.lib.uploads) {
    const row = el('div', { class: 'lib-upload-row' });
    row.append(el('span', { class: 'up-name' }, up.name));
    let st = up.status === 'uploading' ? `${up.pct}%` : up.status === 'done' ? 'Done' : up.status === 'cancelled' ? 'Cancelled' : up.status === 'pending' ? 'Waiting' : 'Failed';
    row.append(el('span', { class: 'up-pct' }, st));
    if (up.status === 'uploading') {
      const b = el('button', { type: 'button', 'aria-label': `Cancel upload ${up.name}` }, '✕');
      b.addEventListener('click', () => { try { up.xhr && up.xhr.abort(); } catch (err) { /* already done */ } });
      row.append(b);
    } else if (up.status === 'error' && up.error) {
      row.append(el('span', { class: 'up-pct' }, up.error));
    }
    wrap.append(row);
  }
  return wrap;
}

function libUploadButton(label, dir) {
  const b = el('button', { type: 'button', class: 'btn lib-upload-btn', 'data-upload-dir': dir }, label);
  b.addEventListener('click', () => pickLibraryFiles(dir, label.includes('photo') ? 'image/*,video/*' : ''));
  return b;
}
function pickLibraryFiles(dir, accept) {
  U.lib.uploadDir = dir || 'Files';
  const input = $('#lib-file-input');
  if (!input) return;
  input.setAttribute('accept', accept || '');
  input.value = '';
  input.click();
}

function renderPhotoGrid(entries, list) {
  const grid = el('div', { class: 'photo-grid' });
  entries.forEach((e) => {
    const idx = list.indexOf(e);
    const btn = el('button', { type: 'button', class: 'photo-cell', 'aria-label': `Open photo ${libBase(e.p)}` });
    const ext = libExt(e.p);
    if (LIB_IMAGE_OK.includes(ext) || ext === 'heic' || ext === 'heif') {
      btn.append(el('img', { src: mediaUrl(e.p), alt: libBase(e.p), loading: 'lazy' }));
    } else {
      btn.append(el('span', { class: 'photo-fallback', 'aria-hidden': 'true' }, '🖼'));
    }
    btn.addEventListener('click', () => openPhotoViewer(list, idx));
    grid.append(btn);
  });
  return grid;
}

function renderPhotosPanel(v) {
  const nodes = [];
  const up = libUploadsNode(); if (up) nodes.push(up);
  const photos = libEntries().filter((e) => e.kind === 'image').sort((a, b) => a.p.localeCompare(b.p));
  const bar = el('div', { class: 'lib-toolbar' }, libUploadButton('Upload photos', 'Photos'));
  nodes.push(bar);
  if (!photos.length) {
    nodes.push(libEmpty('No photos yet. Upload some from this phone.', 'Upload photos', () => pickLibraryFiles('Photos', 'image/*,video/*')));
    return nodes;
  }
  const groups = new Map();
  for (const e of photos) {
    const f = libFolder(e.p);
    if (!groups.has(f)) groups.set(f, []);
    groups.get(f).push(e);
  }
  for (const [folder, list] of groups) {
    if (folder) nodes.push(el('h2', { class: 'lib-section-title' }, folder));
    nodes.push(renderPhotoGrid(list, photos));
  }
  return nodes;
}

function albumCoverFor(folder, images) {
  const inFolder = images.filter((e) => libFolder(e.p) === folder);
  const pref = ['cover', 'folder', 'album'];
  for (const p of pref) {
    const hit = inFolder.find((e) => libBase(e.p).toLowerCase().replace(/\.[a-z0-9]+$/, '') === p);
    if (hit) return hit;
  }
  return inFolder[0] || null;
}

function renderMusicPanel(v) {
  const nodes = [];
  const up = libUploadsNode(); if (up) nodes.push(up);
  const allEntries = libEntries();
  const allAudio = allEntries.filter((e) => e.kind === 'audio').sort((a, b) => a.p.localeCompare(b.p));
  const images = allEntries.filter((e) => e.kind === 'image');
  const q = String(U.lib.musicQuery || '').trim().toLowerCase();
  const audio = q ? allAudio.filter((e) => e.p.toLowerCase().includes(q)) : allAudio;
  const toolbar = el('div', { class: 'lib-toolbar' });
  const search = el('input', {
    type: 'search', class: 'input', id: 'lib-music-search', 'aria-label': 'Search music',
    placeholder: 'Search songs or folders', value: U.lib.musicQuery || '',
  });
  search.addEventListener('input', () => {
    U.lib.musicQuery = search.value;
    renderLibrary(S.state);
    const s2 = $('#lib-music-search');
    if (s2) { s2.focus(); try { s2.setSelectionRange(s2.value.length, s2.value.length); } catch (err) { /* search input */ } }
  });
  toolbar.append(search, libUploadButton('Upload music', 'Music'));
  nodes.push(toolbar);
  if (!allAudio.length) {
    nodes.push(libEmpty('No music yet. Copy songs into Music or upload them here.', 'Upload music', () => pickLibraryFiles('Music', 'audio/*')));
    return nodes;
  }
  const albums = new Map();
  for (const e of audio) {
    const f = libFolder(e.p);
    if (!albums.has(f)) albums.set(f, []);
    albums.get(f).push(e);
  }
  nodes.push(el('h2', { class: 'lib-section-title' }, 'Albums'));
  const shelf = el('div', { class: 'album-shelf' });
  for (const [folder, tracks] of albums) {
    const cover = albumCoverFor(folder, images);
    const name = folder ? libBase(folder) : 'Music';
    const card = el('div', { class: 'album-card' });
    const main = el('button', { type: 'button', class: 'album-main', 'aria-label': `Play album ${name}` });
    const art = el('span', { class: 'album-art', 'aria-hidden': 'true' });
    if (cover) art.append(el('img', { src: mediaUrl(cover.p), alt: '' }));
    else art.append(el('span', {}, '🐾'));
    main.append(art, el('span', { class: 'album-name' }, name), el('span', { class: 'album-sub' }, `${tracks.length} song${tracks.length === 1 ? '' : 's'}`));
    main.addEventListener('click', () => playQueue(tracks, 0));
    const actions = el('div', { class: 'album-actions' });
    const playAll = el('button', { type: 'button', class: 'btn album-play-all', 'aria-label': `Play all in folder ${name}` }, 'Play all in folder');
    playAll.addEventListener('click', () => playQueue(tracks, 0));
    const queueBtn = el('button', { type: 'button', class: 'btn album-queue', 'aria-label': `Queue folder ${name}` }, 'Queue folder');
    queueBtn.addEventListener('click', () => queueTracks(tracks));
    actions.append(playAll, queueBtn);
    card.append(main, actions);
    shelf.append(card);
  }
  nodes.push(shelf);
  nodes.push(el('h2', { class: 'lib-section-title' }, 'All songs'));
  const list = el('div', { class: 'track-list' });
  audio.forEach((e) => {
    const row = el('div', { class: 'track-row' });
    const play = el('button', { type: 'button', class: 'track-main' });
    play.append(el('span', { class: 'name' }, libBase(e.p)), el('span', { class: 'meta' }, libFolder(e.p) || 'Music'));
    play.addEventListener('click', () => playQueue(audio, audio.indexOf(e)));
    row.append(play);
    list.append(row);
  });
  nodes.push(list);
  const playlists = Object.entries(U.lib.index.playlists || {});
  if (playlists.length) {
    nodes.push(el('h2', { class: 'lib-section-title' }, 'Playlists'));
    const plList = el('div', { class: 'track-list' });
    for (const [name, paths] of playlists) {
      if (!Array.isArray(paths)) continue;
      const row = el('div', { class: 'track-row' });
      const play = el('button', { type: 'button', class: 'track-main playlist-play' });
      play.append(el('span', { class: 'name' }, name), el('span', { class: 'meta' }, `${paths.length} song${paths.length === 1 ? '' : 's'}`));
      play.addEventListener('click', () => {
        const map = new Map(allAudio.map((e) => [e.p, e]));
        const tracks = paths.map((x) => map.get(x)).filter(Boolean);
        if (tracks.length) playQueue(tracks, 0); else toast('Those songs are no longer on the Library.', 2600);
      });
      const del = el('button', { type: 'button', class: 'track-menu', 'aria-label': `Delete playlist ${name}` }, '✕');
      del.addEventListener('click', async () => {
        try { await libApi('library.playlist.delete', { name }); U.lib.indexDirty = true; loadLibraryIndex(true); toast('Playlist deleted.', 1800); }
        catch (err) { toast('Couldn’t delete that playlist.', 2600); }
      });
      row.append(play, del);
      plList.append(row);
    }
    nodes.push(plList);
  }
  return nodes;
}

function renderVideosPanel(v) {
  const nodes = [];
  const up = libUploadsNode(); if (up) nodes.push(up);
  nodes.push(el('div', { class: 'lib-toolbar' }, libUploadButton('Upload videos', 'Videos')));
  const vids = libEntries().filter((e) => e.kind === 'video').sort((a, b) => a.p.localeCompare(b.p));
  if (!vids.length) {
    nodes.push(libEmpty('No videos yet. Upload or copy videos into Videos.', 'Upload videos', () => pickLibraryFiles('Videos', 'video/*')));
    return nodes;
  }
  const grid = el('div', { class: 'video-grid' });
  for (const e of vids) {
    const card = el('button', { type: 'button', class: 'video-card', 'aria-label': `Open video ${libBase(e.p)}` },
      el('span', { class: 'name' }, libBase(e.p)),
      el('span', { class: 'meta' }, `${formatBytes(e.size)}${e.mtime ? ' · ' + formatWhen(e.mtime) : ''}`));
    card.addEventListener('click', () => openVideoSheet(e));
    grid.append(card);
  }
  nodes.push(grid);
  return nodes;
}

function libFolderChildren(folder) {
  const entries = libEntries();
  const prefix = folder ? folder + '/' : '';
  const folders = new Set();
  const files = [];
  for (const e of entries) {
    if (prefix && !e.p.startsWith(prefix)) continue;
    const rest = e.p.slice(prefix.length);
    if (!rest) continue;
    const slash = rest.indexOf('/');
    if (slash >= 0) folders.add(rest.slice(0, slash));
    else if (folder) files.push(e);
  }
  if (!folder) for (const d of LIB_DIRS) folders.add(d);
  const sortFn = U.lib.sort === 'date'
    ? (a, b) => (Number(b.mtime) || 0) - (Number(a.mtime) || 0) || String(a.p).localeCompare(String(b.p))
    : (a, b) => String(a.p).localeCompare(String(b.p));
  files.sort(sortFn);
  return { folders: Array.from(folders).sort(), files };
}

function renderFilesPanel(v) {
  const nodes = [];
  const up = libUploadsNode(); if (up) nodes.push(up);
  const folder = U.lib.folder || '';
  if (!folder) {
    const tile = el('div', { class: 'shared-tile', id: 'library-shared-tile' });
    tile.append(el('img', { src: 'icons/qr-shared.svg', alt: 'QR code to send files to Travel Cat', id: 'library-shared-qr', width: '112', height: '112' }));
    const txt = el('div', { class: 'shared-text' });
    txt.append(el('div', { class: 'shared-title' }, 'Send me files'),
      el('div', { class: 'shared-link' }, 'travel.cat/#library/shared'));
    const shBtn = el('button', { type: 'button', class: 'btn btn-primary', id: 'library-shared-upload' }, 'Send photos from this phone');
    shBtn.addEventListener('click', () => pickLibraryFiles('Shared', 'image/*,video/*'));
    txt.append(shBtn);
    tile.append(txt);
    nodes.push(tile);
  }
  const bc = el('div', { class: 'breadcrumb' });
  const rootBtn = el('button', { type: 'button' }, 'Library');
  rootBtn.addEventListener('click', () => { U.lib.folder = ''; renderLibrary(S.state); });
  bc.append(rootBtn);
  if (folder) {
    const parts = folder.split('/');
    let acc = '';
    parts.forEach((p) => {
      acc = acc ? `${acc}/${p}` : p;
      bc.append(el('span', { class: 'sep', 'aria-hidden': 'true' }, '›'));
      const b = el('button', { type: 'button' }, p);
      b.addEventListener('click', () => { U.lib.folder = acc; renderLibrary(S.state); });
      bc.append(b);
    });
  }
  nodes.push(bc);
  const toolbar = el('div', { class: 'lib-toolbar' });
  const addBtn = el('button', { type: 'button', class: 'btn btn-primary', id: 'lib-add-btn' }, '+ Add');
  addBtn.addEventListener('click', openLibraryAddSheet);
  const sortBtn = el('button', { type: 'button', class: 'btn', id: 'lib-sort-btn' }, `Sort: ${U.lib.sort === 'date' ? 'Newest' : 'Name'}`);
  sortBtn.addEventListener('click', () => { U.lib.sort = U.lib.sort === 'date' ? 'name' : 'date'; renderLibrary(S.state); });
  toolbar.append(addBtn, sortBtn);
  nodes.push(toolbar);
  const { folders, files } = libFolderChildren(folder);
  if (folders.length) {
    const fg = el('div', { class: 'folder-grid' });
    for (const f of folders) {
      const rel = folder ? `${folder}/${f}` : f;
      const b = el('button', { type: 'button', class: 'folder-card', 'aria-label': `Open folder ${f}` },
        el('span', { class: 'folder-icon', 'aria-hidden': 'true' }, '📁'), el('span', { class: 'folder-name' }, f));
      b.addEventListener('click', () => { U.lib.folder = rel; renderLibrary(S.state); });
      fg.append(b);
    }
    nodes.push(fg);
  }
  const list = el('div', { class: 'file-list' });
  for (const e of files) {
    const row = el('div', { class: 'file-row' });
    const main = el('button', { type: 'button', class: 'file-main' });
    main.append(el('span', { class: 'name' }, libBase(e.p)),
      el('span', { class: 'meta' }, `${formatBytes(e.size)}${e.mtime ? ' · ' + formatWhen(e.mtime) : ''}`));
    main.addEventListener('click', () => openFilePreview(e));
    const menu = el('button', { type: 'button', class: 'file-menu', 'aria-label': `Actions for ${libBase(e.p)}` }, '⋯');
    menu.addEventListener('click', () => openLibraryFileActionSheet(e, false));
    row.append(main, menu);
    list.append(row);
  }
  if (folder && !files.length && !folders.length) {
    nodes.push(libEmpty('This folder is empty.', 'Upload files', () => pickLibraryFiles(folder, '')));
  } else if (files.length) {
    nodes.push(list);
  }
  return nodes;
}

const PLAYER_KEY = 'tc-player';
function persistPlayer() {
  try {
    if (!U.player.queue.length) { localStorage.removeItem(PLAYER_KEY); return; }
    localStorage.setItem(PLAYER_KEY, JSON.stringify({
      idx: U.player.idx,
      queue: U.player.queue.map((e) => ({ p: e.p, size: e.size, mtime: e.mtime, kind: e.kind })),
    }));
  } catch (err) { /* private mode */ }
}
function restorePlayer() {
  let saved = null;
  try {
    const raw = localStorage.getItem(PLAYER_KEY);
    if (raw) saved = JSON.parse(raw);
  } catch (err) { saved = null; }
  if (!saved || !Array.isArray(saved.queue)) return;
  const q = saved.queue
    .filter((e) => e && typeof e.p === 'string' && e.p)
    .map((e) => ({ p: e.p, size: Number(e.size) || 0, mtime: Number(e.mtime) || 0, kind: 'audio' }));
  if (!q.length) { try { localStorage.removeItem(PLAYER_KEY); } catch (err) { /* private mode */ } return; }
  U.player.queue = q;
  U.player.idx = Math.max(0, Math.min(Number(saved.idx) || 0, q.length - 1));
  U.player.playing = false;
  const a = ensureAudio();
  if (a) a.src = mediaUrl(q[U.player.idx].p);
  updateMediaSession();
  renderPlayer();
}
function playQueue(queue, idx) {
  const q = (queue || []).filter(Boolean);
  if (!q.length) return;
  U.player.queue = q;
  U.player.idx = Math.max(0, Math.min(Number(idx) || 0, q.length - 1));
  const t = U.player.queue[U.player.idx];
  const a = ensureAudio();
  if (a) {
    a.src = mediaUrl(t.p);
    try { const pr = a.play(); if (pr && pr.catch) pr.catch(() => {}); } catch (err) { /* headless */ }
  }
  U.player.playing = true;
  persistPlayer();
  updateMediaSession();
  renderPlayer();
}
function queueTracks(tracks) {
  const add = (tracks || []).filter((e) => e && typeof e.p === 'string');
  if (!add.length) return;
  const wasEmpty = !U.player.queue.length;
  U.player.queue = U.player.queue.concat(add);
  if (wasEmpty) {
    U.player.idx = 0;
    U.player.playing = false;
    const a = ensureAudio();
    if (a) a.src = mediaUrl(U.player.queue[0].p);
    updateMediaSession();
  }
  persistPlayer();
  renderPlayer();
  toast(`Queued ${add.length} song${add.length === 1 ? '' : 's'}.`, 1800);
}
function currentTrack() { return U.player.queue[U.player.idx] || null; }
function ensureAudio() {
  const a = $('#lib-audio');
  if (!a || a.dataset.bound === '1') return a;
  a.dataset.bound = '1';
  a.addEventListener('play', () => { U.player.playing = true; renderPlayer(); updateMediaSession(); });
  a.addEventListener('pause', () => { U.player.playing = false; renderPlayer(); updateMediaSession(); });
  a.addEventListener('ended', () => nextTrack());
  a.addEventListener('loadedmetadata', () => updateMediaSession());
  return a;
}
function togglePlay() {
  const a = ensureAudio();
  if (!a || !currentTrack()) return;
  if (a.paused) {
    try { const pr = a.play(); if (pr && pr.catch) pr.catch(() => {}); } catch (err) { /* headless */ }
    U.player.playing = true;
  } else {
    a.pause();
    U.player.playing = false;
  }
  renderPlayer(); updateMediaSession();
}
function nextTrack() {
  if (!U.player.queue.length) return;
  U.player.idx = (U.player.idx + 1) % U.player.queue.length;
  playQueue(U.player.queue, U.player.idx);
}
function prevTrack() {
  if (!U.player.queue.length) return;
  U.player.idx = (U.player.idx - 1 + U.player.queue.length) % U.player.queue.length;
  playQueue(U.player.queue, U.player.idx);
}
function playerCover(entry) {
  if (!entry) return null;
  const folder = libFolder(entry.p);
  const images = libEntries().filter((e) => e.kind === 'image');
  return albumCoverFor(folder, images);
}
function updateMediaSession() {
  if (typeof navigator === 'undefined' || !('mediaSession' in navigator)) return;
  try {
    const t = currentTrack();
    U.player.cover = playerCover(t);
    if (!t) { navigator.mediaSession.playbackState = 'none'; return; }
    const cover = U.player.cover;
    const artwork = [];
    if (cover) {
      const u = new URL(mediaUrl(cover.p), location.href).href;
      artwork.push({ src: u, sizes: '512x512', type: 'image/jpeg' });
    }
    if (typeof window.MediaMetadata === 'function') {
      navigator.mediaSession.metadata = new window.MediaMetadata({
        title: libBase(t.p).replace(/\.[A-Za-z0-9]+$/, ''),
        artist: libFolder(t.p) && libFolder(t.p) !== 'Music' ? libBase(libFolder(t.p)) : 'Travel Cat Library',
        album: libFolder(t.p) || 'Music',
        artwork,
      });
    }
    navigator.mediaSession.playbackState = U.player.playing ? 'playing' : 'paused';
    const set = (k, fn) => { try { navigator.mediaSession.setActionHandler(k, fn); } catch (err) { /* unsupported action */ } };
    set('play', () => togglePlay());
    set('pause', () => togglePlay());
    set('nexttrack', () => nextTrack());
    set('previoustrack', () => prevTrack());
    set('seekto', (d) => { const a = ensureAudio(); if (a && d && typeof d.seekTime === 'number') a.currentTime = d.seekTime; });
  } catch (err) { /* mediaSession best effort */ }
}
function renderPlayer() {
  const bar = $('#mini-player');
  if (!bar) return;
  const t = currentTrack();
  if (!t) { setHidden(bar, true); document.body.classList.remove('lib-playing'); return; }
  setHidden(bar, false);
  document.body.classList.add('lib-playing');
  setText($('#mp-title'), libBase(t.p).replace(/\.[A-Za-z0-9]+$/, ''));
  setText($('#mp-sub'), libFolder(t.p) || 'Music');
  const play = $('#mp-play');
  if (play) {
    play.textContent = U.player.playing ? '⏸' : '▶';
    play.setAttribute('aria-label', U.player.playing ? 'Pause' : 'Play');
  }
}

/* ----- library sheets ----- */
function openLibrarySetupSheet() {
  const v = libraryView(S.state);
  if (v.mode === 'active') { go('#library'); return; }
  U.lib.sheetSig = '';
  openSheet({
    type: 'library',
    title: 'Library',
    body: [el('div', { id: 'library-sheet-body', class: 'sheet-stack storage-sheet-body', 'aria-live': 'polite' })],
    actions: [],
  });
  renderLibrarySheet();
}
function openLibrarySettingsSheet() {
  U.lib.settingsSig = '';
  openSheet({
    type: 'library-settings',
    title: 'Library settings',
    body: [el('div', { id: 'library-settings-body', class: 'sheet-stack storage-sheet-body', 'aria-live': 'polite' })],
    actions: [],
  });
  renderLibrarySettingsSheet();
}
function renderLibrarySheet() {
  if (!U.sheet || U.sheet.type !== 'library') return;
  const bodyEl = $('#library-sheet-body');
  const actionsEl = $('#sheet-actions');
  if (!bodyEl || !actionsEl) return;
  const v = libraryView(S.state);
  const adminPhase = U.lib.admin && U.lib.admin.phase;
  const adminErr = (U.lib.admin && U.lib.admin.error) || '';
  const adminNote = (U.lib.admin && U.lib.admin.note) || '';
  const sig = JSON.stringify([adminPhase, adminErr, adminNote, v.mode, v.device, v.model, v.size, v.free, v.total, v.error,
    v.busy, v.password_set, v.dlna, U.lib.newPassword, !!S.state.wifi_password_set, S.state.cat]);
  if (U.lib.sheetSig === sig) return;
  U.lib.sheetSig = sig;
  const nodes = [];
  const acts = [];
  const p = (cls, ...kids) => el('p', { class: cls }, ...kids);
  const act = (label, kind, id, fn, disabled) => acts.push({ label, kind, id, fn, disabled: !!disabled });
  let title = 'Library';
  let busyView = false;

  if (adminPhase) {
    title = 'One quick switch';
    busyView = true;
    if (adminPhase === 'wait') {
      nodes.push(p('sheet-text', 'Flip the switch on the side of Travel Cat to allow setting up this USB stick for the Library. It unlocks for 60 seconds.'));
      nodes.push(el('p', { class: 'sheet-status', id: 'library-admin-wait', role: 'status' }, adminNote || 'Waiting for the side switch…'));
      act('Cancel', 'ghost', 'library-admin-cancel', () => closeSheet());
    } else {
      nodes.push(storageSpinnerRow('Unlocked — setting up your Library…', 'library-admin-wait'));
      act('Setting up…', 'primary', 'library-admin-sending', () => {}, true);
    }
  } else if (v.mode === 'none') {
    title = 'Library';
    nodes.push(p('sheet-text', 'Keep photos, music, videos and files on a USB stick plugged into Travel Cat.'));
    nodes.push(p('sheet-text', 'The USB stick uses Travel Cat’s only USB port. Nothing happens until you plug one in and tap Erase & set up — Travel Cat never formats a stick on its own.'));
    act('Close', 'ghost', 'library-close', () => closeSheet());
  } else if (v.mode === 'offer' || v.mode === 'paused') {
    title = 'Set up Travel Cat Library';
    nodes.push(el('p', { class: 'storage-stick-line', id: 'library-stick-line' }, `${v.model || 'USB stick'} · ${formatBytes(v.size)}`));
    nodes.push(p('inline-note warn', el('b', {}, 'Everything on this stick will be erased.'), ' This sets the stick up for Travel Cat’s Library. Any files or extras already on it (including Tailscale/Extra storage) will be removed.'));
    nodes.push(p('sheet-text', 'Just the Library: ready in seconds — no restart. Your Wi-Fi stays the same.'));
    nodes.push(p('sheet-text', 'Travel Cat will create Photos, Music, Videos, Files, Backups and Shared folders. Nothing happens until you tap Erase & set up.'));
    nodes.push(p('sheet-text', 'You’ll flip the switch on the side of Travel Cat to allow formatting.'));
    act('Erase & set up', 'danger', 'library-erase-confirm', () => beginLibraryEnableFlow());
    act('Cancel', 'ghost', 'library-cancel', () => closeSheet());
  } else if (v.mode === 'formatting') {
    title = 'Setting up your Library';
    busyView = true;
    nodes.push(storageSpinnerRow('Setting up your Library…', 'library-busy'));
    nodes.push(p('sheet-text', 'Erasing the stick and getting your Library ready. Keep the stick plugged in and Travel Cat powered on.'));
    act('Close', 'ghost', 'library-close', () => closeSheet());
  } else if (v.mode === 'missing') {
    title = 'USB stick disconnected';
    nodes.push(p('inline-note warn', el('b', {}, 'Library paused — USB stick was removed.'), ' Plug it back in — it resumes on its own.'));
    nodes.push(p('sheet-text', 'Travel Cat still works normally for Wi-Fi and protection. Nothing on the stick is erased.'));
    act('Close', 'ghost', 'library-close', () => closeSheet());
  } else if (v.mode === 'error') {
    title = 'Library needs attention';
    nodes.push(el('p', { class: 'inline-note error', id: 'library-error-text', role: 'alert' }, libraryErrorText(v.error || '')));
    nodes.push(p('sheet-text', 'Nothing happens on its own — you can try again or use another USB stick.'));
    if (v.device) {
      nodes.push(el('p', { class: 'storage-stick-line', id: 'library-stick-line' }, `${v.model || 'USB stick'} · ${formatBytes(v.size)}`));
      act('Erase & try again', 'danger', 'library-retry-enable', () => beginLibraryEnableFlow());
    }
    act('Close', 'ghost', 'library-close', () => closeSheet());
  } else {
    if (U.lib.newPassword) {
      title = 'Your Library is ready';
      const freeTxt = v.total > 0 ? `${formatBytes(v.free)} free` : 'ready';
      nodes.push(p('sheet-text', `Your Library is ready — ${freeTxt}.`));
      nodes.push(p('sheet-text', 'Your family password is used for adding or deleting files from computers, apps and this page. It is shown only once:'));
      nodes.push(el('p', { class: 'lib-password-box', id: 'library-default-password' }, U.lib.newPassword));
      nodes.push(p('sheet-text', 'Write it down or save it somewhere safe. You can change it later in Library settings.'));
      if (!S.state.wifi_password_set) {
        nodes.push(p('inline-note warn', el('b', {}, 'Your Wi-Fi is open.'), ' The family password travels over plain HTTP. Set a Wi-Fi password too so only your family can join.'));
        const wb = el('button', { type: 'button', class: 'btn btn-primary', id: 'library-wifi-prompt' }, 'Set Wi-Fi password');
        wb.addEventListener('click', () => { U.lib.newPassword = null; openWifiPasswordSheet(); });
        nodes.push(wb);
      }
      act('Open Library', 'primary', 'library-open', () => { U.lib.newPassword = null; closeSheet(); go('#library'); });
      act('Close', 'ghost', 'library-close', () => closeSheet());
    } else {
      title = 'Library';
      nodes.push(p('sheet-text', `Your Library holds photos, music, videos and files on the USB stick${v.total > 0 ? ` — ${formatBytes(v.free)} free` : ''}.`));
      act('Open Library', 'primary', 'library-open', () => { closeSheet(); go('#library'); });
      act('Close', 'ghost', 'library-close', () => closeSheet());
    }
  }
  setText($('#sheet-title'), title);
  bodyEl.replaceChildren(...nodes);
  if (busyView) bodyEl.setAttribute('aria-busy', 'true'); else bodyEl.removeAttribute('aria-busy');
  actionsEl.replaceChildren(...acts.map(storageActButton));
  setSheetError(adminPhase ? '' : adminErr);
}

async function beginLibraryEnableFlow() {
  if (!U.sheet || U.sheet.type !== 'library' || (U.lib.admin && U.lib.admin.phase)) return;
  const v = libraryView(S.state);
  if (!v.device) {
    U.lib.admin = { phase: null, error: 'That USB stick is no longer connected. Plug it in and try again.' };
    U.lib.sheetSig = '';
    renderLibrarySheet();
    return;
  }
  const seq = U.sheet.seq;
  U.lib.admin = { phase: 'wait', error: '', note: '' };
  U.lib.sheetSig = '';
  renderLibrarySheet();
  startAdminWait('library', seq, async () => {
    U.lib.admin = { phase: 'sending', error: '' };
    U.lib.sheetSig = '';
    renderLibrarySheet();
    await postLibraryEnable(seq, v);
  }, () => {
    U.lib.admin = { phase: 'wait', error: '', note: ADMIN_REARM_HINT };
    U.lib.sheetSig = '';
    renderLibrarySheet();
  }, () => {
    U.lib.admin = { phase: null, error: 'Travel Cat didn’t feel the switch in the last five minutes. Flip it, then tap Erase & set up.' };
    U.lib.sheetSig = '';
    renderLibrarySheet();
  });
}
async function postLibraryEnable(seq, v) {
  if (!U.sheet || U.sheet.type !== 'library' || U.sheet.seq !== seq) return;
  try {
    const r = await libApi('library.enable', { device: v.device, size: v.size, confirm: 'erase' });
    if (r && typeof r.password === 'string' && r.password) {
      U.lib.newPassword = r.password;
      setLibAuth(r.password);
    }
  } catch (err) {
    if (!U.sheet || U.sheet.type !== 'library' || U.sheet.seq !== seq) return;
    const msg = err && err.code === 'admin'
      ? 'The unlock expired — flip the side switch again and tap Erase & set up.'
      : (err && err.data && err.data.hint ? libraryErrorText(err.data.hint) : libraryErrorText(err && err.message));
    U.lib.admin = { phase: null, error: msg };
    U.lib.sheetSig = '';
    renderLibrarySheet();
    return;
  }
  U.lib.admin = { phase: null, error: '' };
  U.lib.enableAt = Date.now();
  U.lib.sheetSig = '';
  renderLibrarySheet();
  tick();
  schedulePoll(350);
}

function renderLibrarySettingsSheet() {
  if (!U.sheet || U.sheet.type !== 'library-settings') return;
  const bodyEl = $('#library-settings-body');
  const actionsEl = $('#sheet-actions');
  if (!bodyEl || !actionsEl) return;
  const v = libraryView(S.state);
  const sig = JSON.stringify([v.mode, v.model, v.size, v.free, v.total, v.dlna, v.password_set, v.error, !!tailscaleActive(S.state), S.state.cat]);
  if (U.lib.settingsSig === sig) return;
  U.lib.settingsSig = sig;
  const nodes = [];
  const p = (cls, ...kids) => el('p', { class: cls }, ...kids);
  if (v.mode === 'active') nodes.push(p('sheet-status', `${v.model || 'USB stick'} · ${formatBytes(v.free)} free of ${formatBytes(v.total)}`));
  else nodes.push(p('sheet-text', v.mode === 'missing' ? 'USB stick disconnected — plug it back in.' : `Library is ${v.mode}.`));
  if (v.mode === 'active' && tailscaleActive(S.state)) {
    nodes.push(p('inline-note warn', 'Tailscale and Library both use memory — Travel Cat may be slow while both are on.'));
  }
  const dlna = el('button', {
    type: 'button', class: 'lib-settings-row', id: 'lib-dlna-toggle', role: 'switch',
    'aria-checked': v.dlna ? 'true' : 'false',
  });
  dlna.append(el('span', { class: 'row-main' },
    el('span', { class: 'row-label' }, 'DLNA for TVs & apps'),
    el('span', { class: 'row-sub2' }, v.dlna ? 'On — Photos, Music and Videos are visible' : 'Off')),
    el('span', { class: 'row-value' }, v.dlna ? 'On' : 'Off'));
  dlna.addEventListener('click', async () => {
    try { await libApi('library.dlna', { enabled: !v.dlna }); U.lib.settingsSig = ''; await tick(); renderLibrarySettingsSheet(); toast(!v.dlna ? 'DLNA is on.' : 'DLNA is off.', 1800); }
    catch (err) { toast('Couldn’t change DLNA right now.', 2400); }
  });
  nodes.push(dlna);
  const pwRow = el('button', { type: 'button', class: 'lib-settings-row', id: 'lib-password-row' },
    el('span', { class: 'row-main' },
      el('span', { class: 'row-label' }, 'Family password'),
      el('span', { class: 'row-sub2' }, v.password_set ? 'On — needed to add or delete files' : 'Not set — anyone can add files')),
    el('span', { class: 'chev', 'aria-hidden': 'true' }, '›'));
  pwRow.addEventListener('click', openLibraryPasswordSheet);
  nodes.push(pwRow);
  const connRow = el('button', { type: 'button', class: 'lib-settings-row', id: 'lib-connect-row' },
    el('span', { class: 'row-main' },
      el('span', { class: 'row-label' }, 'Connect another app or TV'),
      el('span', { class: 'row-sub2' }, 'SMB, WebDAV, DLNA and Backups help')),
    el('span', { class: 'chev', 'aria-hidden': 'true' }, '›'));
  connRow.addEventListener('click', openLibraryConnectSheet);
  nodes.push(connRow);
  const stopRow = el('button', { type: 'button', class: 'lib-settings-row', id: 'lib-stop-btn' },
    el('span', { class: 'row-main' },
      el('span', { class: 'row-label' }, 'Stop using this stick'),
      el('span', { class: 'row-sub2' }, 'Nothing is erased — files stay on the stick')),
    el('span', { class: 'chev', 'aria-hidden': 'true' }, '›'));
  stopRow.addEventListener('click', openLibraryStopSheet);
  nodes.push(stopRow);
  bodyEl.replaceChildren(...nodes);
  actionsEl.replaceChildren(storageActButton({ label: 'Close', kind: 'primary', id: 'library-settings-close', fn: closeSheet }));
}

function openLibraryConnectSheet() {
  const cat = S.state.cat || S.state.display_name || 'Travel Cat';
  const lib = libOf(S.state);
  const body = [
    el('h3', { class: 'lib-section-title' }, 'Apple Files, Mac & Windows (SMB)'),
    el('p', { class: 'sheet-text' }, 'Connect to ', el('b', {}, 'smb://travel.cat'), ', share ', el('b', {}, lib.share || 'TravelCat'), '. Read-only without the family password; family password to add or delete. Windows can also use \\\\travel.cat.'),
    el('h3', { class: 'lib-section-title' }, 'Apps (WebDAV)'),
    el('p', { class: 'sheet-text' }, 'Use ', el('b', {}, lib.services.webdav_addr || 'http://travel.cat:8081/dav'), ' with the family password. There is no TLS on the local network — set a Wi-Fi password too.'),
    el('h3', { class: 'lib-section-title' }, 'TVs & consoles (DLNA)'),
    el('p', { class: 'sheet-text' }, `Open the TV’s media or DLNA app and choose `, el('b', {}, lib.dlna_name || `${cat} Library`), '. It shows Photos, Music and Videos only (Backups and Files stay hidden). DLNA has no password on your home Wi-Fi; you can turn it off in Library settings.'),
    el('h3', { class: 'lib-section-title' }, 'Backups'),
    el('p', { class: 'sheet-text' }, 'Copy photos and documents into the Backups folder over SMB, WebDAV or this page. Time Machine is not supported on Travel Cat. This is one stick, not a backup service — keep a second copy of photos that matter.'),
    el('h3', { class: 'lib-section-title' }, 'Good to know'),
    el('p', { class: 'sheet-text' }, 'A factory reset leaves the USB stick’s Library intact. Re-preparing a stick erases it. Files can be up to 4 GB, deleting is permanent (no trash), and new files stop when less than 256 MB is free.'),
  ];
  openSheet({
    type: 'library-connect',
    title: 'Connect another app or TV',
    body,
    actions: [{ label: 'Close', kind: 'primary', id: 'library-connect-close', onClick: closeSheet }],
  });
}

function openSharedSheet() {
  const v = libraryView(S.state);
  if (v.mode !== 'active') { openLibrarySetupSheet(); return; }
  const upBtn = el('button', { type: 'button', class: 'btn btn-primary', id: 'library-shared-sheet-upload' }, 'Send photos from this phone');
  upBtn.addEventListener('click', () => pickLibraryFiles('Shared', 'image/*,video/*'));
  const body = [
    el('img', { src: 'icons/qr-shared.svg', alt: 'QR code to send files to Travel Cat', class: 'storage-qr', id: 'library-shared-sheet-qr', width: '148', height: '148' }),
    el('p', { class: 'sheet-text' }, 'Scan with a phone on Travel Cat’s Wi-Fi, or share ', el('b', {}, 'travel.cat/#library/shared'), '. Files land in the Shared folder.'),
    upBtn,
  ];
  openSheet({
    type: 'library-shared',
    title: 'Send files to Travel Cat',
    body,
    actions: [{ label: 'Close', kind: 'ghost', id: 'library-shared-close', onClick: closeSheet }],
  });
}

function openLibraryStopSheet() {
  openSheet({
    type: 'library-stop',
    title: 'Stop using this stick?',
    body: [
      el('p', { class: 'sheet-text' }, 'Travel Cat stops serving the Library and unmounts the USB stick. Nothing on the stick is erased — your photos, music and files stay.'),
      el('p', { class: 'sheet-text' }, 'You can set the stick up again later; setting it up again erases it and asks for the side switch.'),
    ],
    actions: [
      { label: 'Stop using this stick', kind: 'primary', id: 'lib-stop-confirm', onClick: stopUsingLibrary },
      { label: 'Cancel', kind: 'ghost', id: 'lib-stop-cancel', onClick: closeSheet },
    ],
  });
}
async function stopUsingLibrary() {
  const seq = U.sheet && U.sheet.seq;
  const btn = $('#lib-stop-confirm');
  if (btn) btn.disabled = true;
  setSheetError('');
  try { await libApi('library.disable', {}); }
  catch (err) {
    if (!U.sheet || U.sheet.seq !== seq) return;
    if (btn) btn.disabled = false;
    setSheetError('Couldn’t stop the Library — try again.');
    return;
  }
  if (!U.sheet || U.sheet.seq !== seq) return;
  closeSheet();
  toast('Library stopped — the stick’s files are safe.', 2600);
  await tick();
}

function openLibraryPasswordSheet() {
  const v = libraryView(S.state);
  const hasAuth = !!libAuthToken();
  const form = el('form', { class: 'sheet-form', novalidate: true });
  const lab = el('label', { class: 'field-label', for: 'lib-pw-input' }, 'New family password');
  const inp = el('input', { class: 'input', id: 'lib-pw-input', type: 'password', autocomplete: 'new-password', maxlength: '63', placeholder: '6–63 characters', enterkeyhint: 'next' });
  const hint = el('p', { class: 'field-hint', id: 'lib-pw-hint' }, '6–63 printable characters. Used to add or delete files from computers, apps and this page.');
  form.append(lab, inp, hint);
  let curInp = null;
  if (v.password_set && !hasAuth) {
    form.append(el('label', { class: 'field-label', for: 'lib-pw-current' }, 'Current family password'));
    curInp = el('input', { class: 'input', id: 'lib-pw-current', type: 'password', autocomplete: 'current-password', maxlength: '63' });
    form.append(curInp, el('p', { class: 'field-hint' }, 'Or flip the side switch to unlock changes.'));
  }
  const show = el('button', { type: 'button', class: 'btn btn-ghost link-btn', id: 'lib-pw-show' }, 'Show');
  show.addEventListener('click', () => {
    const on = inp.type === 'password';
    inp.type = on ? 'text' : 'password';
    if (curInp) curInp.type = on ? 'text' : 'password';
    show.textContent = on ? 'Hide' : 'Show';
  });
  form.append(show);
  const err = el('p', { class: 'inline-note error', id: 'lib-pw-error', role: 'alert', hidden: true });
  form.append(err);
  const submit = el('button', { type: 'submit', class: 'btn btn-primary', id: 'lib-pw-submit' }, 'Set password');
  form.append(submit);
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const pw = inp.value;
    const n = pw.length;
    let bad = '';
    if (n < 6 || n > 63 || /[^\x20-\x7e]/.test(pw)) bad = 'Use 6–63 printable characters.';
    if (bad) { err.textContent = bad; err.hidden = false; return; }
    err.hidden = true;
    submit.disabled = true;
    const body = { password: pw };
    if (curInp && curInp.value) body.current = curInp.value;
    try {
      await libApi('library.password', body);
      setLibAuth(pw);
      closeSheet();
      toast('Family password updated.', 2400);
      await tick();
    } catch (e2) {
      submit.disabled = false;
      err.textContent = (e2 && e2.data && e2.data.hint) ? e2.data.hint : 'Couldn’t set the family password — try again.';
      err.hidden = false;
    }
  });
  openSheet({ type: 'library-password', title: v.password_set ? 'Change family password' : 'Set family password', body: [form], actions: [{ label: 'Cancel', kind: 'ghost', id: 'lib-pw-cancel', onClick: closeSheet }] });
}

function openLibraryAddSheet() {
  const folder = U.lib.folder || '';
  const filesDir = folder || 'Files';
  const photosDir = folder || 'Photos';
  openSheet({
    type: 'library-add',
    title: 'Add to Library',
    body: [el('p', { class: 'sheet-text' }, folder ? `Adding to ${folder}.` : 'Pick what to add.')],
    actions: [
      { label: 'Upload files', kind: 'primary', id: 'lib-add-upload-files', onClick: () => { closeSheet(); pickLibraryFiles(filesDir, ''); } },
      { label: 'Upload photos', kind: 'primary', id: 'lib-add-upload-photos', onClick: () => { closeSheet(); pickLibraryFiles(photosDir, 'image/*,video/*'); } },
      { label: 'New folder', kind: 'plain', id: 'lib-add-new-folder', onClick: () => { closeSheet(); openLibraryNewFolderSheet(folder || 'Files'); } },
      { label: 'Cancel', kind: 'ghost', id: 'lib-add-cancel', onClick: closeSheet },
    ],
  });
}
function openLibraryNewFolderSheet(parent) {
  const form = el('form', { class: 'sheet-form', novalidate: true });
  form.append(el('label', { class: 'field-label', for: 'lib-newfolder-input' }, 'Folder name'));
  const inp = el('input', { class: 'input', id: 'lib-newfolder-input', type: 'text', maxlength: '255', autocomplete: 'off' });
  form.append(inp, el('p', { class: 'inline-note error', id: 'lib-newfolder-error', role: 'alert', hidden: true }));
  const save = el('button', { type: 'submit', class: 'btn btn-primary', id: 'lib-newfolder-save' }, 'Create folder');
  form.append(save);
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const name = inp.value.trim();
    const errEl = $('#lib-newfolder-error');
    if (!name || name.includes('/') || name.startsWith('.') || /[\x00-\x1f]/.test(name)) { errEl.textContent = 'That folder name isn’t valid.'; errEl.hidden = false; return; }
    errEl.hidden = true; save.disabled = true;
    try {
      await libApi('library.mkdir', { dir: `${parent}/${name}` });
      U.lib.indexDirty = true;
      closeSheet(); toast('Folder created.', 1800); loadLibraryIndex(true);
    } catch (e2) {
      save.disabled = false; errEl.textContent = 'Couldn’t create that folder — try again.'; errEl.hidden = false;
    }
  });
  openSheet({ type: 'library-newfolder', title: 'New folder', body: [form], actions: [{ label: 'Cancel', kind: 'ghost', id: 'lib-newfolder-cancel', onClick: closeSheet }] });
}

function openLibraryFileActionSheet(entry, isFolder) {
  const name = libBase(entry.p);
  const body = [];
  const actions = [];
  if (!isFolder) {
    actions.push({ label: 'Preview', kind: 'primary', id: 'lib-act-preview', onClick: () => { closeSheet(); openFilePreview(entry); } });
  }
  actions.push({ label: 'Rename', kind: 'plain', id: 'lib-act-rename', onClick: () => { closeSheet(); openLibraryRenameSheet(entry); } });
  actions.push({ label: 'Move', kind: 'plain', id: 'lib-act-move', onClick: () => { closeSheet(); openLibraryMoveSheet(entry); } });
  actions.push({ label: 'Delete', kind: 'danger', id: 'lib-act-delete', onClick: () => { closeSheet(); openLibraryDeleteSheet(entry); } });
  actions.push({ label: 'Cancel', kind: 'ghost', id: 'lib-act-cancel', onClick: closeSheet });
  openSheet({ type: 'library-file-actions', title: name, body, actions });
}
function openLibraryRenameSheet(entry) {
  const form = el('form', { class: 'sheet-form', novalidate: true });
  form.append(el('label', { class: 'field-label', for: 'lib-rename-input' }, 'New name'));
  const inp = el('input', { class: 'input', id: 'lib-rename-input', type: 'text', maxlength: '255', value: libBase(entry.p), autocomplete: 'off' });
  form.append(inp, el('p', { class: 'inline-note error', id: 'lib-rename-error', role: 'alert', hidden: true }));
  const save = el('button', { type: 'submit', class: 'btn btn-primary', id: 'lib-rename-save' }, 'Rename');
  form.append(save);
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const name = inp.value.trim();
    const errEl = $('#lib-rename-error');
    if (!name || name.includes('/') || name.startsWith('.') || /[\x00-\x1f]/.test(name)) { errEl.textContent = 'That name isn’t valid.'; errEl.hidden = false; return; }
    errEl.hidden = true; save.disabled = true;
    try { await libApi('library.rename', { path: entry.p, name }); U.lib.indexDirty = true; closeSheet(); toast('Renamed.', 1800); loadLibraryIndex(true); }
    catch (e2) { save.disabled = false; errEl.textContent = 'Couldn’t rename — try again.'; errEl.hidden = false; }
  });
  openSheet({ type: 'library-rename', title: 'Rename', body: [form], actions: [{ label: 'Cancel', kind: 'ghost', id: 'lib-rename-cancel', onClick: closeSheet }] });
}
function libDirsList() {
  const set = new Set(LIB_DIRS);
  for (const e of libEntries()) {
    const parts = e.p.split('/');
    let acc = '';
    for (let i = 0; i < parts.length - 1; i++) {
      acc = acc ? `${acc}/${parts[i]}` : parts[i];
      set.add(acc);
    }
  }
  return Array.from(set).sort();
}
function openLibraryMoveSheet(entry) {
  const form = el('form', { class: 'sheet-form', novalidate: true });
  form.append(el('label', { class: 'field-label', for: 'lib-move-dest' }, 'Move to folder'));
  const sel = el('select', { class: 'input', id: 'lib-move-dest' });
  for (const d of libDirsList()) sel.append(el('option', { value: d }, d));
  form.append(sel, el('p', { class: 'inline-note error', id: 'lib-move-error', role: 'alert', hidden: true }));
  const save = el('button', { type: 'submit', class: 'btn btn-primary', id: 'lib-move-save' }, 'Move');
  form.append(save);
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const errEl = $('#lib-move-error');
    save.disabled = true;
    try { await libApi('library.move', { path: entry.p, dir: sel.value }); U.lib.indexDirty = true; closeSheet(); toast('Moved.', 1800); loadLibraryIndex(true); }
    catch (e2) { save.disabled = false; errEl.textContent = 'Couldn’t move — try again.'; errEl.hidden = false; }
  });
  openSheet({ type: 'library-move', title: `Move ${libBase(entry.p)}`, body: [form], actions: [{ label: 'Cancel', kind: 'ghost', id: 'lib-move-cancel', onClick: closeSheet }] });
}
function openLibraryDeleteSheet(entry) {
  openSheet({
    type: 'library-delete',
    title: 'Delete permanently?',
    body: [
      el('p', { class: 'sheet-text' }, `“${libBase(entry.p)}” will be deleted from the Library.`),
      el('p', { class: 'inline-note warn' }, 'Deleting is permanent — there is no trash.'),
    ],
    actions: [
      { label: 'Delete', kind: 'danger', id: 'lib-delete-confirm', onClick: async () => {
        const btn = $('#lib-delete-confirm'); if (btn) btn.disabled = true;
        try { await libApi('library.delete', { path: entry.p }); U.lib.indexDirty = true; closeSheet(); toast('Deleted.', 1800); loadLibraryIndex(true); }
        catch (err) { if (btn) btn.disabled = false; setSheetError('Couldn’t delete — try again.'); }
      } },
      { label: 'Cancel', kind: 'ghost', id: 'lib-delete-cancel', onClick: closeSheet },
    ],
  });
}

function openPhotoViewer(list, idx) {
  const items = (list || []).filter(Boolean);
  if (!items.length) return;
  const i = Math.max(0, Math.min(idx || 0, items.length - 1));
  const e = items[i];
  const ext = libExt(e.p);
  const body = [];
  body.push(el('img', { class: 'lib-preview-img', id: 'lib-photo-img', src: mediaUrl(e.p), alt: libBase(e.p) }));
  if ((ext === 'heic' || ext === 'heif') && !isIOS()) {
    body.push(el('p', { class: 'inline-note warn', id: 'lib-heic-note' }, 'HEIC photos open in Safari on iPhone and iPad. On this device, download it or open it in the Files app.'));
  }
  body.push(el('p', { class: 'sheet-text' }, `${libBase(e.p)} · ${i + 1} of ${items.length}`));
  body.push(el('a', { class: 'lib-download-link', href: mediaUrl(e.p), download: libBase(e.p), target: '_blank', rel: 'noopener noreferrer' }, 'Download / open full size'));
  const actions = [];
  if (items.length > 1) actions.push({ label: 'Next', kind: 'primary', id: 'lib-photo-next', onClick: () => openPhotoViewer(items, (i + 1) % items.length) });
  actions.push({ label: 'Close', kind: 'ghost', id: 'lib-photo-close', onClick: closeSheet });
  openSheet({ type: 'library-photo', title: libBase(e.p), body, actions });
}

function openVideoSheet(entry) {
  const ext = libExt(entry.p);
  if (!LIB_VIDEO_OK.includes(ext)) {
    const body = [
      el('p', { class: 'sheet-text', id: 'lib-video-unsupported' }, `Travel Cat can’t play .${ext || 'this'} videos in the browser, and it doesn’t transcode.`),
      el('p', { class: 'sheet-text' }, 'Download it and open it in VLC, or use the Files app over SMB (smb://travel.cat) or WebDAV.'),
      el('a', { class: 'lib-download-link', href: mediaUrl(entry.p), download: libBase(entry.p), target: '_blank', rel: 'noopener noreferrer' }, 'Download video'),
    ];
    openSheet({ type: 'library-video', title: libBase(entry.p), body, actions: [{ label: 'Close', kind: 'ghost', id: 'lib-video-close', onClick: closeSheet }] });
    return;
  }
  const body = [
    el('video', { class: 'lib-preview-media', id: 'lib-video-player', controls: true, playsinline: true, src: mediaUrl(entry.p) }),
    el('p', { class: 'sheet-text' }, `${formatBytes(entry.size)}${entry.mtime ? ' · ' + formatWhen(entry.mtime) : ''}`),
    el('a', { class: 'lib-download-link', href: mediaUrl(entry.p), download: libBase(entry.p), target: '_blank', rel: 'noopener noreferrer' }, 'Download video'),
  ];
  openSheet({ type: 'library-video', title: libBase(entry.p), body, actions: [{ label: 'Close', kind: 'ghost', id: 'lib-video-close', onClick: closeSheet }] });
}

function openFilePreview(entry) {
  const ext = libExt(entry.p);
  const body = [];
  if (entry.kind === 'image') {
    body.push(el('img', { class: 'lib-preview-img', id: 'lib-preview-img', src: mediaUrl(entry.p), alt: libBase(entry.p) }));
    if ((ext === 'heic' || ext === 'heif') && !isIOS()) {
      body.push(el('p', { class: 'inline-note warn', id: 'lib-heic-note' }, 'HEIC photos open in Safari on iPhone and iPad. On this device, download it or open it in the Files app.'));
    }
  } else if (entry.kind === 'video') {
    if (LIB_VIDEO_OK.includes(ext)) body.push(el('video', { class: 'lib-preview-media', id: 'lib-preview-video', controls: true, playsinline: true, src: mediaUrl(entry.p) }));
    else body.push(el('p', { class: 'sheet-text', id: 'lib-video-unsupported' }, `Travel Cat can’t play .${ext || 'this'} videos in the browser. Download it and open it in VLC or the Files app.`));
  } else if (entry.kind === 'audio') {
    body.push(el('audio', { class: 'lib-preview-media', id: 'lib-preview-audio', controls: true, src: mediaUrl(entry.p) }));
  } else if (ext === 'pdf' || ext === 'txt' || ext === 'md' || ext === 'json' || ext === 'csv') {
    body.push(el('iframe', { class: 'lib-preview-frame', id: 'lib-preview-frame', src: mediaUrl(entry.p), title: libBase(entry.p) }));
  } else {
    body.push(el('p', { class: 'sheet-text' }, 'This file can be downloaded and opened in another app.'));
  }
  body.push(el('p', { class: 'sheet-text' }, `${formatBytes(entry.size)}${entry.mtime ? ' · ' + formatWhen(entry.mtime) : ''}`));
  body.push(el('a', { class: 'lib-download-link', href: mediaUrl(entry.p), download: libBase(entry.p), target: '_blank', rel: 'noopener noreferrer' }, 'Download'));
  openSheet({ type: 'library-preview', title: libBase(entry.p), body, actions: [{ label: 'Close', kind: 'ghost', id: 'lib-preview-close', onClick: closeSheet }] });
}

function openNowPlayingSheet() {
  const t = currentTrack();
  if (!t) return;
  const cover = playerCover(t);
  const body = [];
  const art = el('div', { class: 'album-art', id: 'lib-now-cover', 'aria-hidden': 'true' });
  if (cover) art.append(el('img', { src: mediaUrl(cover.p), alt: '' })); else art.append(el('span', {}, '🐾'));
  body.push(art);
  body.push(el('p', { class: 'sheet-status', id: 'lib-now-title' }, libBase(t.p).replace(/\.[A-Za-z0-9]+$/, '')));
  body.push(el('p', { class: 'sheet-text' }, libFolder(t.p) || 'Music'));
  const ctr = el('div', { class: 'storage-extra-actions' });
  const pv = el('button', { type: 'button', class: 'btn', id: 'lib-now-prev', 'aria-label': 'Previous track' }, '⏮ Previous');
  const pp = el('button', { type: 'button', class: 'btn btn-primary', id: 'lib-now-play' }, U.player.playing ? 'Pause' : 'Play');
  const nx = el('button', { type: 'button', class: 'btn', id: 'lib-now-next', 'aria-label': 'Next track' }, 'Next ⏭');
  pv.addEventListener('click', () => { prevTrack(); openNowPlayingSheet(); });
  pp.addEventListener('click', () => { togglePlay(); setText($('#lib-now-play'), U.player.playing ? 'Pause' : 'Play'); });
  nx.addEventListener('click', () => { nextTrack(); openNowPlayingSheet(); });
  ctr.append(pv, pp, nx);
  body.push(ctr);
  body.push(el('label', { class: 'field-label', for: 'lib-playlist-name' }, 'Save this queue as a playlist'));
  const inp = el('input', { class: 'input', id: 'lib-playlist-name', type: 'text', maxlength: '64', placeholder: 'Playlist name', autocomplete: 'off' });
  body.push(inp);
  body.push(el('p', { class: 'inline-note error', id: 'lib-playlist-error', role: 'alert', hidden: true }));
  const save = el('button', { type: 'button', class: 'btn btn-primary', id: 'lib-playlist-save' }, 'Save playlist');
  save.addEventListener('click', async () => {
    const name = inp.value.trim();
    const errEl = $('#lib-playlist-error');
    if (!name || name.includes('/') || name.startsWith('.') || /[\x00-\x1f]/.test(name)) { errEl.textContent = 'That playlist name isn’t valid.'; errEl.hidden = false; return; }
    save.disabled = true; errEl.hidden = true;
    try {
      await libApi('library.playlist.save', { name, tracks: U.player.queue.map((x) => x.p) });
      U.lib.indexDirty = true;
      closeSheet();
      toast('Playlist saved.', 1800);
      loadLibraryIndex(true);
    } catch (err) {
      save.disabled = false; errEl.textContent = 'Couldn’t save that playlist — try again.'; errEl.hidden = false;
    }
  });
  body.push(save);
  body.push(el('label', { class: 'field-label', for: 'lib-now-playlist' }, 'Load a playlist'));
  const sel = el('select', { class: 'input', id: 'lib-now-playlist' });
  body.push(sel);
  const loadBtn = el('button', { type: 'button', class: 'btn', id: 'lib-now-playlist-load', disabled: true }, 'Load playlist');
  body.push(loadBtn);
  const fillPlaylists = (map) => {
    const keep = sel.value;
    sel.replaceChildren(el('option', { value: '' }, 'Pick a playlist'));
    let count = 0;
    for (const [name, paths] of Object.entries(map && typeof map === 'object' && !Array.isArray(map) ? map : {})) {
      if (!Array.isArray(paths)) continue;
      sel.append(el('option', { value: name }, `${name} (${paths.length})`));
      count++;
    }
    if (keep && [...sel.options].some((o) => o.value === keep)) sel.value = keep;
    loadBtn.disabled = !sel.value;
    loadBtn.hidden = count === 0;
  };
  fillPlaylists(U.lib.index.playlists || {});
  sel.addEventListener('change', () => { loadBtn.disabled = !sel.value; });
  libGet('library.playlist.list').then((map) => {
    if (!map || typeof map !== 'object' || Array.isArray(map)) return;
    U.lib.index.playlists = map;
    if (sel.isConnected) fillPlaylists(map);
  }).catch(() => { /* offline: keep the index copy */ });
  loadBtn.addEventListener('click', async () => {
    const name = sel.value;
    if (!name) return;
    loadBtn.disabled = true;
    let paths = null;
    try { paths = await libGet('library.playlist.load', { name }); } catch (err) { paths = null; }
    if (!Array.isArray(paths)) paths = (U.lib.index.playlists || {})[name] || [];
    const map = new Map(libEntries().filter((e) => e.kind === 'audio').map((e) => [e.p, e]));
    const tracks = paths.map((p) => map.get(p)).filter(Boolean);
    loadBtn.disabled = false;
    if (!tracks.length) { toast('Those songs are no longer on the Library.', 2600); return; }
    playQueue(tracks, 0);
    closeSheet();
  });
  const del = el('button', { type: 'button', class: 'btn btn-ghost', id: 'lib-now-clear' }, 'Stop player');
  del.addEventListener('click', () => { const a = ensureAudio(); if (a) { a.pause(); a.removeAttribute('src'); } U.player.queue = []; U.player.idx = 0; U.player.playing = false; persistPlayer(); closeSheet(); renderPlayer(); });
  body.push(del);
  openSheet({ type: 'library-now', title: 'Now playing', body, actions: [{ label: 'Close', kind: 'ghost', id: 'lib-now-close', onClick: closeSheet }] });
}

/* ----- uploads (streamed through tc-api into /srv/media/.travelcat/tmp) ----- */
function startUploadFiles(fileList, dir) {
  const files = Array.from(fileList || []);
  if (!files.length) return;
  const targetDir = dir || 'Files';
  const v = libraryView(S.state);
  let free = Number(v.free) || 0;
  for (const f of files) {
    const item = { id: ++U.lib.uploadSeq, name: f.name, size: f.size, pct: 0, status: 'queued', error: '', xhr: null, dir: targetDir, file: f };
    if (f.size > 4294967296) { item.status = 'error'; item.error = 'Files can be up to 4 GB.'; }
    else if (free > 0 && free < (f.size + 268435456)) { item.status = 'error'; item.error = 'Storage full — delete something to make room.'; }
    else { free = Math.max(0, free - f.size); item.status = 'pending'; }
    U.lib.uploads.push(item);
  }
  renderLibrary(S.state);
  uploadNext();
}
function uploadNext() {
  const item = U.lib.uploads.find((u) => u.status === 'pending');
  if (!item) {
    U.lib.indexDirty = true;
    loadLibraryIndex(true);
    return;
  }
  item.status = 'uploading';
  renderLibrary(S.state);
  const xhr = new XMLHttpRequest();
  item.xhr = xhr;
  xhr.open('POST', `${API}?op=library.upload&dir=${encodeURIComponent(item.dir)}&name=${encodeURIComponent(item.name)}`, true);
  const token = libAuthToken();
  if (token) xhr.setRequestHeader('Authorization', 'Basic ' + token);
  xhr.setRequestHeader('Content-Type', 'application/octet-stream');
  xhr.upload.onprogress = (e) => {
    if (e.lengthComputable) {
      item.pct = Math.max(0, Math.min(100, Math.round((e.loaded / e.total) * 100)));
      renderLibrary(S.state);
    }
  };
  xhr.onload = () => {
    let r = null;
    try { r = JSON.parse(xhr.responseText); } catch (err) { r = null; }
    if (xhr.status >= 200 && xhr.status < 300 && r && r.ok) {
      item.status = 'done'; item.pct = 100;
    } else {
      item.status = 'error';
      item.error = (r && (r.hint || r.error)) ? (r.hint || r.error) : 'Upload failed — try again.';
      if (r && r.error === 'auth') setLibAuth('');
      toast(item.error, 3200);
    }
    U.lib.indexDirty = true;
    renderLibrary(S.state);
    uploadNext();
  };
  xhr.onerror = () => {
    item.status = 'error'; item.error = 'Couldn’t reach Travel Cat — try again.';
    U.lib.indexDirty = true; renderLibrary(S.state); uploadNext();
  };
  xhr.onabort = () => {
    item.status = 'cancelled'; item.pct = 0; renderLibrary(S.state); uploadNext();
  };
  xhr.send(item.file);
}

/* ---------- sheet engine ---------- */
function openSheet({ type, title, body, actions, focus }) {
  syncViewport();
  U.lastFocus = document.activeElement;
  U.sheetSeq = (U.sheetSeq || 0) + 1;
  U.sheet = { type: type || 'generic', seq: U.sheetSeq };
  U.adminToken = (U.adminToken || 0) + 1;
  U.updateCheckToken = (U.updateCheckToken || 0) + 1;
  U.updateChecking = false;
  U.updateStarting = false;
  U.storageAdmin = { phase: null, error: '' };
  U.storageSheetSig = '';
  U.lib.admin = { phase: null, error: '' };
  U.lib.sheetSig = '';
  U.lib.settingsSig = '';
  if (type !== 'library') U.lib.newPassword = null;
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
  U.updateStarting = false;
  if (type === 'update') U.sawUpdateRunning = false;
  if (type === 'storage') { U.storageAdmin = { phase: null, error: '' }; U.storageSheetSig = ''; U.storageEnableAt = 0; }
  if (type === 'library') {
    U.lib.admin = { phase: null, error: '' };
    U.lib.sheetSig = '';
    U.lib.newPassword = null;
    U.lib.enableAt = 0;
  }
  if (type === 'library-settings') { U.lib.settingsSig = ''; }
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
const SCREENS = ['home', 'networks', 'protection', 'vpn', 'dns', 'settings', 'library'];
function route() {
  const raw = (location.hash || '#home').replace(/^#\/?/, '');
  const parts = raw.split('/');
  const sub = parts[1] || '';
  let name = parts[0];
  if (!SCREENS.includes(name) && !(window.extrasScreens || []).includes(name)) name = 'home';
  // a visit of the picker — entering it, not being routed while on it — may ask for one scan of its own
  if (name === 'networks' && U.route !== 'networks') U.netVisit = { scanned: false };
  if (name !== 'networks') U.netVisit = null;
  U.route = name;
  for (const sec of $$('.screen')) sec.hidden = sec.id !== `screen-${name}`;
  if (name === 'networks') renderNetworks(S.state);   // at once: an empty picker starts looking before the next poll
  window.scrollTo(0, 0);
  if (name === 'library') {
    if (['photos', 'music', 'videos', 'files'].includes(sub)) U.lib.tab = sub;
    if (sub === 'shared') {
      U.lib.tab = 'files';
      U.lib.folder = '';
      U.lib.sharedFocus = true;
      setTimeout(() => {
        if (U.route !== 'library' || U.sheet) return;
        const lv = libraryView(S.state);
        if (lv.mode === 'active') openSharedSheet(); else openLibrarySetupSheet();
      }, 60);
    }
    renderLibrary(S.state);
    const lv = libraryView(S.state);
    if (lv.mode === 'active') loadLibraryIndex(true);
  }
  if (typeof window.extrasRoute === 'function') window.extrasRoute(name, parts.slice(1).join('/'));
}
function selectLibTab(tab) {
  U.lib.tab = tab;
  const want = '#library/' + tab;
  if (location.hash !== want) {
    try { history.replaceState(null, '', want); } catch (err) { location.hash = want; }
  }
  renderLibrary(S.state);
}
function routeAfterHash() {
  route();
  if (U.route === 'home' && U.wtResume) {
    U.wtResume = false;
    openWalkthrough(4);
  }
}
function go(hash) {
  if (location.hash !== hash) {
    try { history.pushState(null, '', hash); } catch (err) { location.hash = hash; }
  }
  routeAfterHash();   // synchronous: never depend on the browser delivering hashchange
}
window.addEventListener('hashchange', routeAfterHash);

/* ---------- wiring ---------- */
function wire() {
  $$('[data-go]').forEach((b) => b.addEventListener('click', () => go(b.dataset.go)));
  $('#row-protection').addEventListener('click', () => go('#protection'));
  $('#row-vpn').addEventListener('click', () => go('#vpn'));
  $('#row-add-mullvad').addEventListener('click', openMullvadSheet);
  $('#row-add-home').addEventListener('click', openHomeVpnSheet);
  $('#btn-blocklist-update').addEventListener('click', updateBlocklist);
  $('#row-wifi-password').addEventListener('click', () => openWifiPasswordSheet());
  $('#row-dns').addEventListener('click', () => go('#dns'));
  $('#row-settings-dns').addEventListener('click', () => go('#dns'));
  $('#row-networks').addEventListener('click', () => go('#networks'));
  $('#row-settings').addEventListener('click', () => go('#settings'));
  $('#row-storage').addEventListener('click', openStorageSheet);
  $('#storage-banner').addEventListener('click', openStorageSheet);
  const degradedRestart = $('#degraded-restart');
  if (degradedRestart) degradedRestart.addEventListener('click', () => startReboot());
  $('#row-library').addEventListener('click', () => {
    const v = libraryView(S.state);
    if (v.mode === 'active' || v.mode === 'missing') { if (v.mode === 'active') go('#library'); else go('#library'); }
    else openLibrarySetupSheet();
  });
  $('#library-banner').addEventListener('click', () => {
    const v = libraryView(S.state);
    if (v.mode === 'formatting') openLibrarySetupSheet(); else go('#library');
  });
  $$('[data-lib-tab]').forEach((b) => b.addEventListener('click', () => selectLibTab(b.dataset.libTab)));
  $('#library-settings-btn').addEventListener('click', openLibrarySettingsSheet);
  $('#mp-open').addEventListener('click', openNowPlayingSheet);
  $('#mp-play').addEventListener('click', togglePlay);
  $('#mp-prev').addEventListener('click', prevTrack);
  $('#mp-next').addEventListener('click', nextTrack);
  $('#lib-file-input').addEventListener('change', (e) => {
    const files = e.target.files;
    if (files && files.length) startUploadFiles(files, U.lib.uploadDir);
    e.target.value = '';
  });
  $('#row-install').addEventListener('click', installClick);
  $('#update-banner').addEventListener('click', openUpdateSheet);

  $('#status-action').addEventListener('click', () => {
    const act = $('#status-action').dataset.act;
    if (act === 'portal') openPortal(S.state.portal_url);
    else go('#networks');
  });
  $('#portal-recheck').addEventListener('click', checkPortal);

  $('#saved-list').addEventListener('click', (e) => {
    const chip = e.target.closest('.trust-chip');
    const row = e.target.closest('button[data-saved-ssid]');
    if (!chip && !row) return;
    const ssid = chip ? chip.dataset.savedTrustSsid : row.dataset.savedSsid;
    const saved = (S.state.saved_networks || []).find((s) => s.ssid === ssid);
    openTrustSheet(ssid, saved ? !!saved.trusted : false);
  });
  $('#net-list').addEventListener('click', (e) => {
    const chip = e.target.closest('.trust-chip');
    if (chip) {
      const n = (S.state.networks || [])[Number(chip.dataset.trustIdx)];
      if (n) {
        const saved = (S.state.saved_networks || []).find((s) => s.ssid === n.ssid);
        openTrustSheet(n.ssid, saved ? !!saved.trusted : n.trusted === true);
      }
      return;
    }
    const row = e.target.closest('button[data-idx]');
    if (!row) return;
    const n = (S.state.networks || [])[Number(row.dataset.idx)];
    if (n) joinNetwork(n);
  });
  $('#btn-rescan').addEventListener('click', () => rescan());   // a plain tap: the click event must not read as "automatic"

  $('#row-led').addEventListener('click', toggleLed);
  $('#row-update').addEventListener('click', openUpdateSheet);
  $('#row-setup-again').addEventListener('click', openSetupAgainSheet);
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
loadWifiPwPending();
loadWifiRejoin();
loadScanAsked();
wire();
restorePlayer();
route();
render();
tick();
