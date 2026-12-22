#!/usr/bin/env node
/* simulate-web.mjs — PWA onboarding/uplink reliability regression tests (no deps; Node 22+ WebSocket).
 * Serves web/ at /travelcat/ with a controllable mock /cgi-bin/tc-api and drives headless Chrome via CDP.
 * Usage: node tools/simulate-web.mjs   (CHROME overrides google-chrome-stable)
 * Covers: finish-setup save lag/failure must not bounce back to setup (incl. reload), transient join
 * failures keep position + retry, state poll reflects uplink Online within ~2 s, done persists, and
 * (section P) install-as-app in real Chrome on a secure origin and on a plain-http non-localhost origin,
 * and that an installed extra's own page script is loaded and may draw a screen (the extras hooks).
 * Sections S–W are what a recipient meets: the Library's files per origin — http://travel.cat and the app's real
 * https address, both opened in a browser (the LAN address is a live cat here and is never opened: its derivation
 * is checked as a function) — the picker that looks for networks by itself and holds across the knock, who to
 * ask (Settings → About, the updater's dead ends), the honest join failure and the wired uplink, the cards' timed
 * next steps, the open-Wi-Fi sentence, readable versions. Needs openssl for the https origin.
 */
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';
import { spawn, execFileSync } from 'node:child_process';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const WEB = path.join(ROOT, 'web');
const CHROME = process.env.CHROME || 'google-chrome-stable';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// A request the page has just been told to make reaches the simulator's own server a moment later, and on a
// loaded box later than a single read (build 202612220230's proof: two of these checks red, each once; green
// alone). Every check that reads a hit list waits for its hit within a budget, like every other timing check.
const hitArrives = async (hits, needle, ms = 2500) => {
  let waited = 0;
  while (!hits.includes(needle) && waited < ms) { await sleep(50); waited += 50; }
  return hits.includes(needle);
};

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => resolve(p)); });
    s.on('error', reject);
  });
}

/* ---------------- mock device + static server ---------------- */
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
function libWith(over = {}) {
  const l = { ...freshLibrary(), ...over };
  l.scan = { ...freshLibrary().scan, ...(over.scan || {}) };
  l.services = { ...freshLibrary().services, ...(over.services || {}) };
  return l;
}
function emptyIndex() {
  return { version: 1, generated_at: 0, counts: { files: 0, photos: 0, songs: 0, videos: 0, other: 0 },
    truncated: false, entries: [], playlists: {} };
}
function kindOf(name) {
  const ext = (String(name).split('.').pop() || '').toLowerCase();
  if (['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif'].includes(ext)) return 'image';
  if (['mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav'].includes(ext)) return 'audio';
  if (['mp4', 'm4v', 'mov', 'webm', 'mkv', 'avi', 'wmv'].includes(ext)) return 'video';
  return 'other';
}
const DEFAULTS = {
  state: 'OFFLINE', uplink_ssid: null, portal_url: null, joining: null,
  dns_profile: 'adguard', dns_degraded: false, uptime: 120, cat: 'Unit A',
  display_name: 'Unit A', hostname: 'unit-a', tier: 'simple', led_night: false,
  family_name: null, walkthrough_done: false, networks: [],
  wifi_password_set: false, wifi_password_rev: 0, admin: { unlocked: false, seconds_left: 0 },
  uplink_trusted: null, protection: 'paused', saved_networks: [],
  blocklist: { active: false, source: 'off', entries: 0, updated: 0, busy: false, error: null },
  vpn: { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null,
    action: { id: null, type: null, status: 'idle', profile_id: null, error: null }, profiles: [] },
  ota: { auto: true, supported: true, unit: 'A', channel: 'stable', busy: null,
    current: { version: '1.0.0', build_id: 202612190956, openwrt: '25.12.6', commit: '772a85d' },
    available: null, last_check: 0, outcome: null, problem: null },
  storage: {
    present: false, device: null, model: null, size: 0, degraded: false,
    extroot: { configured: false, active: false, state: 'none', label: 'travelcat-extroot',
      uuid: null, free: 0, error: null, busy: null },
    extras: {
      tailscale: { installed: false, connected: false, enabled: false, state: 'not_installed',
        auth_url: null, error: null },
      adguardhome: { installed: false, running: false },
    },
    library: freshLibrary(),
  },
};
function storageState(over = {}) {
  const s = structuredClone(DEFAULTS.storage);
  const { extroot, extras, library, ...rest } = over;
  Object.assign(s, rest);
  if (extroot) s.extroot = { ...s.extroot, ...extroot };
  if (extras) {
    s.extras = { ...s.extras, ...extras };
    s.extras.tailscale = { ...structuredClone(DEFAULTS.storage.extras.tailscale), ...(extras.tailscale || {}) };
    s.extras.adguardhome = { ...structuredClone(DEFAULTS.storage.extras.adguardhome), ...(extras.adguardhome || {}) };
  }
  if (library) s.library = libWith(library);
  return s;
}
function activeStorage(tsOver = {}, exOver = {}) {
  return storageState({
    present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
    extroot: { configured: true, active: true, state: 'active', label: 'travelcat-extroot',
      uuid: 'u-1', free: 63900000000, error: null, busy: null, ...exOver },
    extras: {
      tailscale: { installed: false, connected: false, enabled: false, state: 'not_installed',
        auth_url: null, error: null, ...tsOver },
    },
  });
}
const dev = {
  state: structuredClone(DEFAULTS),
  doneDelayMs: 0, doneFailures: 0, joinDelayMs: 0, joinFailures: 0, stateFailures: 0,
  donePosts: 0, joinPosts: 0, stateHits: 0,
  trustFailures: 0, trustPosts: 0, blocklistFailures: 0, blocklistPosts: 0,
  mullvadPosts: 0, importPosts: 0, vpnConnectPosts: 0, vpnDisconnectPosts: 0, vpnForgetPosts: 0,
  mullvadError: '', importError: '', blocklistEngineError: '',
  mullvadDelayMs: 650, importDelayMs: 450,
  adminGranted: false, adminRequests: 0, tierAdminError: 0, tierPosts: 0, restartPosts: 0, restartDelayMs: 500,
  otaCheckPosts: 0, otaInstallPosts: 0, otaAutoPosts: 0, otaInstallError: 0, otaEngineDrops: false, opsPosted: [],
  ledPosts: 0, ledDelayMs: 0,
  wifiPasswordPosts: 0, wifiClearPosts: 0, wifiFailures: 0, wifiEngineDelayMs: 500,
  lastWifiPassword: '',
  lastVpnSetup: null, lastImport: null, lastImportRid: '', importSeq: 0,
  storageEnablePosts: 0, storageDisablePosts: 0, extrasInstallPosts: 0, extrasConnectPosts: 0,
  extrasDisconnectPosts: 0, extrasRemovePosts: 0, rebootPosts: 0,
  lastStorageEnable: null, lastExtrasInstall: null, lastExtrasRemove: null,
  storageAdminRequired: true, storageEnableError: '', storageDisableError: '',
  scanPosts: 0, mediaHits: [],
  engineDrops: false,
  storageDelayMs: 700, extrasInstallError: '', extrasRemoveError: '', extrasDelayMs: 600,
  extrasInstallInstalledOnly: false,
  extrasAuthUrl: 'https://login.tailscale.com/a/sim-login',
  libraryEnablePosts: 0, libraryDisablePosts: 0, libraryPasswordPosts: 0, libraryDlnaPosts: 0,
  libraryUploadPosts: 0, libraryMkdirPosts: 0, libraryRenamePosts: 0, libraryMovePosts: 0,
  libraryDeletePosts: 0, libraryPlaylistPosts: 0, libraryPlaylistListGets: 0, libraryPlaylistLoadGets: 0,
  lastPlaylistLoadName: '',
  libraryDelayMs: 500, libraryEnableError: '', libraryUploadError: '',
  libNewPassword: 'tc-sim-4f2a-9b1c', libToken: '', libIndex: emptyIndex(),
  lastLibraryEnable: null, lastLibraryPassword: '',
  timers: [],
  extraHits: [],   // every request for an extra's own files, as "extras/<name>/extra.js?v=<version>"
  channelExtra: null,   // a name the static server answers for with the throwaway extra's page script, as its bundle would
  channelError: '',     // when set, extras.install for a channel extra is refused with this hint
};
function resetDev(over = {}) {
  for (const t of dev.timers) clearTimeout(t);
  Object.assign(dev, {
    state: Object.assign(structuredClone(DEFAULTS), over),
    doneDelayMs: 0, doneFailures: 0, joinDelayMs: 0, joinFailures: 0, stateFailures: 0,
    donePosts: 0, joinPosts: 0, stateHits: 0,
    trustFailures: 0, trustPosts: 0, blocklistFailures: 0, blocklistPosts: 0,
    mullvadPosts: 0, importPosts: 0, vpnConnectPosts: 0, vpnDisconnectPosts: 0, vpnForgetPosts: 0,
    mullvadError: '', importError: '', blocklistEngineError: '',
    mullvadDelayMs: 650, importDelayMs: 450,
    adminGranted: false, adminRequests: 0, tierAdminError: 0, tierPosts: 0, restartPosts: 0, restartDelayMs: 500,
    otaCheckPosts: 0, otaInstallPosts: 0, otaAutoPosts: 0, otaInstallError: 0, otaEngineDrops: false, opsPosted: [],
    ledPosts: 0, ledDelayMs: 0,
    wifiPasswordPosts: 0, wifiClearPosts: 0, wifiFailures: 0, wifiEngineDelayMs: 500,
    lastWifiPassword: '',
    lastVpnSetup: null, lastImport: null, lastImportRid: '', importSeq: 0,
    storageEnablePosts: 0, storageDisablePosts: 0, extrasInstallPosts: 0, extrasConnectPosts: 0,
    extrasDisconnectPosts: 0, extrasRemovePosts: 0, rebootPosts: 0,
    lastStorageEnable: null, lastExtrasInstall: null, lastExtrasRemove: null,
    storageAdminRequired: true, storageEnableError: '', storageDisableError: '',
    scanPosts: 0, mediaHits: [],
    engineDrops: false,
    storageDelayMs: 700, extrasInstallError: '', extrasRemoveError: '', extrasDelayMs: 600,
    extrasInstallInstalledOnly: false,
    extrasAuthUrl: 'https://login.tailscale.com/a/sim-login',
    libraryEnablePosts: 0, libraryDisablePosts: 0, libraryPasswordPosts: 0, libraryDlnaPosts: 0,
    libraryUploadPosts: 0, libraryMkdirPosts: 0, libraryRenamePosts: 0, libraryMovePosts: 0,
    libraryDeletePosts: 0, libraryPlaylistPosts: 0, libraryPlaylistListGets: 0, libraryPlaylistLoadGets: 0,
    lastPlaylistLoadName: '',
    libraryDelayMs: 500, libraryEnableError: '', libraryUploadError: '',
    libNewPassword: 'tc-sim-4f2a-9b1c', libToken: '', libIndex: emptyIndex(),
    lastLibraryEnable: null, lastLibraryPassword: '',
    timers: [],
    channelExtra: null, channelError: '',
  });
}
function later(ms, fn) { dev.timers.push(setTimeout(fn, ms)); }
function syncTrustState(st) {
  st.saved_networks = Array.isArray(st.saved_networks) ? st.saved_networks : [];
  const active = st.uplink_ssid || null;
  const activeSaved = st.saved_networks.find((s) => s.ssid === active);
  st.uplink_trusted = active ? !!(activeSaved && activeSaved.trusted) : null;
  for (const s of st.saved_networks) s.current = s.ssid === active;
  for (const n of (st.networks || [])) {
    n.current = n.ssid === active;
    const s = st.saved_networks.find((x) => x.ssid === n.ssid);
    n.saved = !!s;
    n.trusted = !!(s && s.trusted);
  }
  const prevUp = Number(st.blocklist && st.blocklist.updated) || 0;
  if (st.state === 'ONLINE') {
    st.protection = st.uplink_trusted ? 'lenient' : 'strict';
    st.blocklist = st.protection === 'strict'
      ? { active: true, source: 'live', entries: 363000, updated: prevUp, busy: false, error: null }
      : { active: false, source: 'off', entries: 0, updated: prevUp, busy: false, error: null };
  } else {
    st.protection = 'paused';
    st.blocklist = { active: false, source: 'off', entries: 0, updated: prevUp, busy: false, error: null };
  }
}
function syncVpnState(st) {
  if (!st.vpn || typeof st.vpn !== 'object') {
    st.vpn = { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null,
      action: { id: null, type: null, status: 'idle', profile_id: null, error: null }, profiles: [] };
  }
  const v = st.vpn;
  if (!Array.isArray(v.profiles)) v.profiles = [];
  if (!v.action || typeof v.action !== 'object') v.action = { id: null, type: null, status: 'idle', profile_id: null, error: null };
  if (!('failed_id' in v)) v.failed_id = null;
  if (v.connected) v.state = 'connected';
  else if (v.active) v.state = 'connecting';
  else if (v.error) v.state = 'error';
  else v.state = 'off';
}

// qxextra: a throwaway installed extra, standing for any. It has the shape a bundle's page script has (the Live TV
// page has it): it draws one row on Home through extrasRender, owns one screen through extrasScreens, echoes what
// extrasRoute hands it, and routes again when the page was opened straight onto its screen. None of it is the app's.
const QX_EXTRA = `(() => {
  const NAME = 'qxextra';
  let renders = 0;
  const on = (st) => !!(st.extras_channel && (st.extras_channel.installed || []).some((x) => x && x.name === NAME && !x.missing));
  const draw = (st) => {
    renders++;
    const row = document.getElementById('row-qxextra'), home = document.getElementById('screen-home');
    if (!on(st)) {
      if (row) row.remove();
      if (location.hash.replace(/^#\\/?/, '').split('/')[0] === NAME) location.hash = '#home';
      return;
    }
    if (row) return;
    const b = document.createElement('button');
    b.id = 'row-qxextra'; b.className = 'row'; b.type = 'button';
    b.innerHTML = '<span class="row-main"><span class="row-label">QX extra</span></span><span class="chev" aria-hidden="true">›</span>';
    b.addEventListener('click', () => { location.hash = '#' + NAME + '/guide/a'; });
    const settings = document.getElementById('row-settings');
    if (settings) settings.parentNode.insertBefore(b, settings); else home.append(b);
  };
  if (!document.getElementById('screen-qxextra')) {
    const s = document.createElement('section');
    s.className = 'screen'; s.id = 'screen-qxextra'; s.hidden = true;
    s.innerHTML = '<h1 class="screen-title">QX extra</h1><p id="qx-path"></p>';
    document.getElementById('screen-home').after(s);
  }
  window.extrasScreens = (window.extrasScreens || []).concat(NAME);
  const prevRender = window.extrasRender, prevRoute = window.extrasRoute;
  window.extrasRender = (st) => { if (prevRender) prevRender(st); draw(st); };
  window.extrasRoute = (name, sub) => { if (prevRoute) prevRoute(name, sub); if (name === NAME) document.getElementById('qx-path').textContent = sub; };
  window.__qxRenders = () => renders;
  if (location.hash.replace(/^#\\/?/, '').split('/')[0] === NAME && typeof route === 'function') route();   // opened straight onto this screen: the app routed before this script was here
})();`;

const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css',
  '.json': 'application/json', '.webmanifest': 'application/manifest+json', '.png': 'image/png',
  '.svg': 'image/svg+xml' };

let serverDown = false;   // tests flip this to make the "router" unreachable (service-worker shell check)
const server = http.createServer((req, res) => {
  if (serverDown) { req.socket.destroy(); return; }
  const u = new URL(req.url, 'http://x');
  if (u.pathname === '/cgi-bin/tc-api') {
    const op = u.searchParams.get('op');
    if (req.method === 'GET' && op === 'state') {
      if (dev.stateFailures > 0) { dev.stateFailures--; req.socket.destroy(); return; }
      dev.stateHits++;
      const body = JSON.stringify(dev.state);
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(body);
      return;
    }
    if (req.method === 'GET' && op === 'library.index') {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(dev.libIndex || emptyIndex()));
      return;
    }
    if (req.method === 'GET' && op === 'library.playlist.list') {
      dev.libraryPlaylistListGets++;
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify((dev.libIndex && dev.libIndex.playlists) || {}));
      return;
    }
    if (req.method === 'GET' && op === 'library.playlist.load') {
      dev.libraryPlaylistLoadGets++;
      const name = String(u.searchParams.get('name') || '');
      dev.lastPlaylistLoadName = name;
      const map = (dev.libIndex && dev.libIndex.playlists) || {};
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(Array.isArray(map[name]) ? map[name] : { error: 'missing' }));
      return;
    }
    if (req.method === 'POST' && op === 'library.upload') {
      dev.libraryUploadPosts++;
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        const raw = Buffer.concat(chunks);
        const dir = String(u.searchParams.get('dir') || 'Files');
        const name = String(u.searchParams.get('name') || 'file');
        const l = dev.state.storage && dev.state.storage.library;
        const auth = String(req.headers.authorization || '');
        const fail = (error, hint) => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error, hint }));
        };
        if (l && l.password_set && !dev.adminGranted && auth !== ('Basic ' + dev.libToken)) {
          return fail('auth', 'Enter the family password to add files.');
        }
        if (dev.libraryUploadError) return fail('library', dev.libraryUploadError);
        if (raw.length > 4294967296) return fail('library', 'Files can be up to 4 GB.');
        if (l && l.free > 0 && l.free < raw.length + 268435456) return fail('library', 'Storage full — delete something to make room.');
        if (dev.libIndex.entries.length >= 20000) return fail('library', 'Library is full (20,000 files).');
        later(120, () => {
          dev.libIndex.entries.push({ p: `${dir}/${name}`, size: raw.length, mtime: Math.floor(Date.now() / 1000), kind: kindOf(name) });
          const c = { files: 0, photos: 0, songs: 0, videos: 0, other: 0 };
          for (const e of dev.libIndex.entries) {
            c.files++;
            if (e.kind === 'image') c.photos++;
            else if (e.kind === 'audio') c.songs++;
            else if (e.kind === 'video') c.videos++;
            else c.other++;
          }
          dev.libIndex.counts = c;
          if (l) {
            l.files = c.files; l.photos = c.photos; l.songs = c.songs; l.videos = c.videos; l.other = c.other;
            l.free = Math.max(0, (Number(l.free) || 0) - raw.length);
            l.used = (Number(l.used) || 0) + raw.length;
            l.scan = { state: 'idle', last: Math.floor(Date.now() / 1000) };
          }
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"ok":true,"queued":true}');
        });
      });
      return;
    }
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      let body = {};
      try { body = JSON.parse(Buffer.concat(chunks).toString() || '{}'); } catch {}
      dev.opsPosted.push(op);   // every op the PWA posts, in order: what it must never post again is asserted on this
      if (op === 'walkthrough.done') {
        dev.donePosts++;
        if (dev.doneFailures > 0) { dev.doneFailures--; req.socket.destroy(); return; }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(dev.doneDelayMs, () => { dev.state.walkthrough_done = true; });
        return;
      }
      if (op === 'walkthrough.restart') {   // the tc-api gate stands in here too: no grant, refused
        dev.restartPosts++;
        if (!dev.adminGranted) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"admin","hint":"flip the side switch (60s)"}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        if (dev.engineDrops) return;   // the engine drops an action it finds no grant for
        later(dev.restartDelayMs, () => {
          const s = dev.state;
          s.walkthrough_done = false; s.uplink_ssid = null; s.state = 'OFFLINE'; s.joining = null;
          s.saved_networks = [];
          s.networks = (s.networks || []).map((n) => ({ ...n, current: false, saved: false, trusted: false }));
          syncTrustState(s);
        });
        return;
      }
      if (op === 'network.join') {
        dev.joinPosts++;
        if (dev.joinFailures > 0) { dev.joinFailures--; req.socket.destroy(); return; }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        const ssid = body.ssid || 'network';
        later(150, () => { dev.state.joining = ssid; dev.state.state = 'OFFLINE'; dev.state.uplink_ssid = null; });
        later(Math.max(300, dev.joinDelayMs), () => {
          dev.state.joining = null; dev.state.state = 'ONLINE'; dev.state.uplink_ssid = ssid;
          dev.state.networks = (dev.state.networks || []).map((n) => ({ ...n, current: n.ssid === ssid }));
        });
        return;
      }
      if (op === 'reboot') {
        dev.rebootPosts++;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'ota.check') {   // the updater asks the signed channel and stops there: the status answers "checked now"
        dev.otaCheckPosts++;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(400, () => { dev.state.ota = { ...(dev.state.ota || {}), last_check: Math.floor(Date.now() / 1000), outcome: 'up-to-date' }; });
        return;
      }
      if (op === 'ota.auto') {
        dev.otaAutoPosts++;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(150, () => { dev.state.ota = { ...(dev.state.ota || {}), auto: !!body.auto }; });
        return;
      }
      if (op === 'network.scan' || op === 'portal.check') {
        if (op === 'network.scan') dev.scanPosts++;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'storage.enable') {
        dev.storageEnablePosts++;
        dev.lastStorageEnable = body;
        const st = dev.state.storage;
        if (dev.storageAdminRequired && !dev.adminGranted) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"admin","hint":"flip the side switch (60s)"}');
          return;
        }
        if (!st || body.confirm !== 'erase' || !/^sd[a-z]$/.test(String(body.device || ''))
          || body.device !== st.device
          || (body.size != null && Number(body.size) !== Number(st.size))) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"storage","hint":"That USB stick changed — close this and try again."}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        if (dev.engineDrops) return;   // the engine drops a queued action it finds no grant for, without a word
        st.extroot.state = 'formatting'; st.extroot.busy = 'format'; st.extroot.error = null;
        st.extroot.configured = false; st.extroot.active = false;
        later(dev.storageDelayMs, () => {
          const s2 = dev.state.storage;
          if (!s2 || !s2.extroot) return;
          s2.extroot.busy = null;
          if (dev.storageEnableError) {
            s2.extroot.state = 'error'; s2.extroot.error = dev.storageEnableError;
            s2.extroot.configured = false; s2.extroot.active = false;
          } else {
            s2.extroot.state = 'reboot_required';
            s2.extroot.configured = true; s2.extroot.active = false;
          }
        });
        return;
      }
      if (op === 'storage.disable') {
        dev.storageDisablePosts++;
        if (dev.storageDisableError) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: dev.storageDisableError }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        const st = dev.state.storage;
        if (st && st.extroot) {
          st.extroot.error = null; st.extroot.busy = null;
          if (st.extroot.active) {
            st.extroot.state = 'reboot_required';
          } else {
            st.extroot.configured = false; st.extroot.active = false;
            st.extroot.free = 0;
            st.extroot.state = st.present ? 'offer' : 'none';
          }
        }
        return;
      }
      if (op === 'extras.install') {
        dev.extrasInstallPosts++;
        dev.lastExtrasInstall = body;
        const st = dev.state.storage;
        const t = st && st.extras && st.extras.tailscale;
        const channel = body.name !== 'tailscale' && dev.state.extras_channel;
        const offer = channel && Array.isArray(channel.available) ? channel.available.find((x) => x && x.name === body.name) : null;
        if (body.name !== 'tailscale' && !offer) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'That extra isn’t available.' }));
          return;
        }
        if (dev.state.state !== 'ONLINE') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'online', hint: 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' }));
          return;
        }
        if (offer) {
          // as the unit does: no admin token needed; the extra is downloaded, then moves from offered to installed
          res.writeHead(200, { 'Content-Type': 'application/json' });
          if (dev.channelError) { res.end(JSON.stringify({ error: 'storage', hint: dev.channelError })); return; }
          res.end('{"ok":true,"queued":true}');
          later(dev.extrasDelayMs, () => {
            const c = dev.state.extras_channel;
            c.available = c.available.filter((x) => x !== offer);
            c.installed = (c.installed || []).filter((x) => x && x.name !== body.name)
              .concat({ ...offer, installed: true, update: false });
          });
          return;
        }
        if (!st || !st.extroot || !st.extroot.active) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'Extra storage isn’t active yet — restart Travel Cat first.' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        st.extroot.busy = 'install';
        t.error = null; t.state = 'connecting';
        later(dev.extrasDelayMs, () => {
          const s2 = dev.state.storage;
          if (!s2 || !s2.extroot) return;
          s2.extroot.busy = null;
          const t2 = s2.extras.tailscale;
          if (dev.extrasInstallError) {
            t2.installed = false; t2.connected = false; t2.enabled = false;
            t2.state = 'error'; t2.auth_url = null; t2.error = dev.extrasInstallError;
          } else if (dev.extrasInstallInstalledOnly) {
            t2.installed = true; t2.enabled = true; t2.connected = false;
            t2.state = 'installed'; t2.auth_url = null; t2.error = null;
          } else {
            t2.installed = true; t2.enabled = true; t2.connected = false;
            t2.state = 'needs_login'; t2.auth_url = dev.extrasAuthUrl; t2.error = null;
          }
        });
        return;
      }
      if (op === 'extras.connect') {
        dev.extrasConnectPosts++;
        const st = dev.state.storage;
        const t = st && st.extras && st.extras.tailscale;
        if (body.name !== 'tailscale') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'That extra isn’t available.' }));
          return;
        }
        if (dev.state.state !== 'ONLINE') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'online', hint: 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' }));
          return;
        }
        if (!t || (!t.installed && t.state === 'not_installed')) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'Tailscale isn’t added yet.' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        t.error = null; t.state = 'connecting'; t.auth_url = null;
        later(dev.extrasDelayMs, () => {
          const t2 = dev.state.storage && dev.state.storage.extras && dev.state.storage.extras.tailscale;
          if (!t2) return;
          t2.state = 'needs_login'; t2.auth_url = dev.extrasAuthUrl;
        });
        return;
      }
      if (op === 'extras.disconnect') {
        dev.extrasDisconnectPosts++;
        const st = dev.state.storage;
        const t = st && st.extras && st.extras.tailscale;
        if (body.name !== 'tailscale' || !t) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'That extra isn’t available.' }));
          return;
        }
        t.connected = false; t.enabled = false;
        t.state = t.installed ? 'installed' : 'not_installed';
        t.auth_url = null; t.error = null;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'extras.remove') {
        dev.extrasRemovePosts++;
        dev.lastExtrasRemove = body;
        if (dev.extrasRemoveError) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: dev.extrasRemoveError }));
          return;
        }
        if (body.name !== 'tailscale') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'storage', hint: 'That extra isn’t available.' }));
          return;
        }
        const st = dev.state.storage;
        if (st) {
          if (st.extroot) st.extroot.busy = null;
          st.extras.tailscale = { installed: false, connected: false, enabled: false,
            state: 'not_installed', auth_url: null, error: null };
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'library.enable') {
        dev.libraryEnablePosts++;
        dev.lastLibraryEnable = body;
        const st = dev.state.storage;
        const l = st && st.library;
        if (dev.storageAdminRequired && !dev.adminGranted) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"admin","hint":"flip the side switch (60s)"}');
          return;
        }
        if (!l || body.confirm !== 'erase' || !/^sd[a-z]$/.test(String(body.device || ''))
          || body.device !== (st && st.device)
          || (body.size != null && Number(body.size) !== Number(st.size))) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"library","hint":"That USB stick request was not valid — reload and try again."}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: true, queued: true, password: dev.libNewPassword }));
        if (dev.engineDrops) return;
        l.mode = 'formatting'; l.busy = 'format'; l.error = null;
        l.configured = false; l.mounted = false;
        later(dev.libraryDelayMs, () => {
          const s2 = dev.state.storage;
          const l2 = s2 && s2.library;
          if (!l2) return;
          l2.busy = null;
          if (dev.libraryEnableError) {
            l2.mode = 'error'; l2.error = dev.libraryEnableError;
            l2.configured = false; l2.mounted = false;
            return;
          }
          l2.mode = 'active'; l2.configured = true; l2.mounted = true;
          l2.password_set = true;
          l2.total = Number(s2.size) || 64000000000;
          l2.free = 61000000000; l2.used = l2.total - l2.free;
          l2.share = 'TravelCat'; l2.dlna = true;
          l2.scan = { state: 'idle', last: Math.floor(Date.now() / 1000) };
          l2.services = { ...freshLibrary().services, smb: true, dlna: true, webdav: true };
          l2.services.smb_addr = 'travel.cat';
          dev.libToken = Buffer.from('family:' + dev.libNewPassword).toString('base64');
        });
        return;
      }
      if (op === 'library.disable') {
        dev.libraryDisablePosts++;
        const l = dev.state.storage && dev.state.storage.library;
        if (l) {
          l.mode = 'paused'; l.configured = false; l.mounted = false; l.busy = null; l.error = null;
          l.services = { ...l.services, smb: false, dlna: false, webdav: false };
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'library.password') {
        dev.libraryPasswordPosts++;
        const pw = String(body.password || '');
        const l = dev.state.storage && dev.state.storage.library;
        const auth = String(req.headers.authorization || '');
        const fail = (error, hint) => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error, hint }));
        };
        if (pw.length < 6 || pw.length > 63 || /[^\x20-\x7e]/.test(pw)) {
          return fail('password', 'Family passwords must be 6–63 printable characters.');
        }
        if (l && l.password_set && !dev.adminGranted && auth !== ('Basic ' + dev.libToken) && body.current !== dev.libNewPassword) {
          return fail('auth', 'Enter the current family password or flip the side switch.');
        }
        dev.lastLibraryPassword = pw;
        dev.libNewPassword = pw;
        dev.libToken = Buffer.from('family:' + pw).toString('base64');
        if (l) l.password_set = true;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'library.dlna') {
        dev.libraryDlnaPosts++;
        const l = dev.state.storage && dev.state.storage.library;
        if (typeof body.enabled !== 'boolean') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"library","hint":"That DLNA request was not valid."}');
          return;
        }
        if (l) { l.dlna = body.enabled; l.services = { ...l.services, dlna: body.enabled && l.mounted }; }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'library.mkdir' || op === 'library.rename' || op === 'library.move' || op === 'library.delete'
        || op === 'library.playlist.save' || op === 'library.playlist.delete') {
        const l = dev.state.storage && dev.state.storage.library;
        const auth = String(req.headers.authorization || '');
        if (l && l.password_set && !dev.adminGranted && auth !== ('Basic ' + dev.libToken)) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"auth","hint":"Enter the family password to change the library."}');
          return;
        }
        if (op === 'library.mkdir') dev.libraryMkdirPosts++;
        else if (op === 'library.rename') {
          dev.libraryRenamePosts++;
          const e = dev.libIndex.entries.find((x) => x.p === body.path);
          if (e) { const dir = e.p.includes('/') ? e.p.slice(0, e.p.lastIndexOf('/') + 1) : ''; const kind = e.kind; e.p = dir + body.name; e.kind = kindOf(body.name) || kind; }
        } else if (op === 'library.move') {
          dev.libraryMovePosts++;
          const e = dev.libIndex.entries.find((x) => x.p === body.path);
          if (e) { const base = e.p.slice(e.p.lastIndexOf('/') + 1); e.p = `${body.dir}/${base}`; }
        } else if (op === 'library.delete') {
          dev.libraryDeletePosts++;
          dev.libIndex.entries = dev.libIndex.entries.filter((x) => x.p !== body.path);
          const c = { files: 0, photos: 0, songs: 0, videos: 0, other: 0 };
          for (const e of dev.libIndex.entries) {
            c.files++; if (e.kind === 'image') c.photos++; else if (e.kind === 'audio') c.songs++;
            else if (e.kind === 'video') c.videos++; else c.other++;
          }
          dev.libIndex.counts = c;
          if (l) { l.files = c.files; l.photos = c.photos; l.songs = c.songs; l.videos = c.videos; l.other = c.other; l.scan = { state: 'idle', last: Math.floor(Date.now() / 1000) }; }
        } else if (op === 'library.playlist.save') {
          dev.libraryPlaylistPosts++;
          dev.libIndex.playlists[body.name] = Array.isArray(body.tracks) ? body.tracks : [];
        } else if (op === 'library.playlist.delete') {
          dev.libraryPlaylistPosts++;
          delete dev.libIndex.playlists[body.name];
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'admin.request') {
        dev.adminRequests++;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(dev.adminGranted ? '{"granted":true}' : '{"granted":false,"hint":"flip the side switch (60s)"}');
        return;
      }
      if (op === 'tier.set') {
        dev.tierPosts++;
        const denied = body.tier === 'advanced' && (!dev.adminGranted || dev.tierAdminError > 0);
        if (body.tier === 'advanced' && dev.tierAdminError > 0) {
          dev.tierAdminError--;
          dev.adminGranted = false; // the grant expires/refuses the action
        }
        if (denied) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"admin","hint":"flip the side switch (60s)"}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        if (!dev.engineDrops) later(80, () => { if (body.tier) dev.state.tier = body.tier; });   // engineDrops: queued, and never taken
        return;
      }
      if (op === 'ota.install') {   // queued whatever the side switch says: the release key's signature is the gate
        dev.otaInstallPosts++;
        if (dev.otaInstallError > 0) {
          dev.otaInstallError--;
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"ota","hint":"the engine could not start it"}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        if (dev.otaEngineDrops) return;   // queued, and the updater never takes it: the PWA must say so, not stay silent
        later(400, () => { dev.state.ota = { ...(dev.state.ota || {}), busy: 'checking' }; });   // tc-ota run --force was taken
        later(900, () => { dev.state.ota = { ...(dev.state.ota || {}), busy: 'installing' }; });   // download, verify, flash
        later(3200, () => { dev.state.ota = { ...(dev.state.ota || {}), busy: null, available: null, outcome: 'updated', last_check: Math.floor(Date.now() / 1000) }; });
        return;
      }
      if (op === 'wifi.password.set' || op === 'wifi.password.clear') {
        const isSet = op === 'wifi.password.set';
        if (isSet) {
          dev.wifiPasswordPosts++;
          dev.lastWifiPassword = String(body.password || '');
          const pw = String(body.password || '');
          if (pw.length < 8 || pw.length > 63 || /[\x00-\x1f\x7f]/.test(pw)) {
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end('{"error":"password","hint":"Wi-Fi passwords must be 8–63 printable characters."}');
            return;
          }
        } else {
          dev.wifiClearPosts++;
        }
        if (dev.wifiFailures > 0) { dev.wifiFailures--; req.socket.destroy(); return; }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(dev.wifiEngineDelayMs, () => {
          dev.state.wifi_password_set = isSet;
          dev.state.wifi_password_rev = (Number(dev.state.wifi_password_rev) || 0) + 1;
        });
        return;
      }
      if (op === 'network.trust.set') {
        dev.trustPosts++;
        if (dev.trustFailures > 0) {
          dev.trustFailures--;
          res.writeHead(503, { 'Content-Type': 'application/json' });
          res.end('{"error":"offline"}');
          return;
        }
        dev.state.saved_networks = Array.isArray(dev.state.saved_networks) ? dev.state.saved_networks : [];
        let saved = dev.state.saved_networks.find((s) => s.ssid === body.ssid);
        if (!saved) { saved = { ssid: body.ssid, trusted: false, current: false }; dev.state.saved_networks.push(saved); }
        saved.trusted = !!body.trusted;
        syncTrustState(dev.state);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'blocklist.update') {
        dev.blocklistPosts++;
        if (dev.blocklistFailures > 0) {
          dev.blocklistFailures--;
          res.writeHead(503, { 'Content-Type': 'application/json' });
          res.end('{"error":"offline"}');
          return;
        }
        dev.state.blocklist = { ...(dev.state.blocklist || { active: false, source: 'off', entries: 0 }), busy: true, error: null };
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(180, () => {
          if (dev.blocklistEngineError) {
            dev.state.blocklist = { ...dev.state.blocklist, busy: false, error: dev.blocklistEngineError };
            return;
          }
          if (dev.state.protection === 'strict') {
            dev.state.blocklist = { active: true, source: 'live', entries: 400000, updated: Math.floor(Date.now() / 1000), busy: false, error: null };
          } else {
            dev.state.blocklist = { ...dev.state.blocklist, busy: false, error: null };
          }
        });
        return;
      }
      if (op === 'vpn.mullvad.setup') {
        dev.mullvadPosts++;
        dev.lastVpnSetup = body;
        const digits = String(body.account || '').replace(/\D/g, '');
        syncVpnState(dev.state);
        dev.state.vpn.error = null;
        if (digits.length !== 16) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"ok":true,"queued":true}');
          later(200, () => { dev.state.vpn.error = 'Enter your 16-digit Mullvad account number'; syncVpnState(dev.state); });
          return;
        }
        dev.state.vpn.busy = true;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(dev.mullvadDelayMs, () => {
          dev.state.vpn.busy = false;
          if (dev.mullvadError) { dev.state.vpn.error = dev.mullvadError; syncVpnState(dev.state); return; }
          dev.state.vpn.error = null;
          dev.state.vpn.failed_id = null;
          const profiles = dev.state.vpn.profiles;
          let prof = profiles.find((p) => p.id === 'mullvad');
          if (!prof) {
            prof = { id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: false, connected: false, endpoint: '185.65.134.2:51820', country: String(body.country || 'us').toLowerCase() || 'us' };
            profiles.push(prof);
          } else {
            prof.country = String(body.country || 'us').toLowerCase() || 'us';
            prof.endpoint = '185.65.134.2:51820';
          }
          syncVpnState(dev.state);
        });
        return;
      }
      if (op === 'vpn.import') {
        dev.importPosts++;
        dev.lastImport = body;
        const cfg = String(body.config || '');
        syncVpnState(dev.state);
        const rid = 'imp-' + (++dev.importSeq);
        dev.lastImportRid = rid;
        dev.state.vpn.action = { id: rid, type: 'import', status: 'busy', profile_id: null, error: null };
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: true, queued: true, request_id: rid }));
        later(dev.importDelayMs, () => {
          const fail = (msg) => {
            dev.state.vpn.error = msg;
            dev.state.vpn.action = { id: rid, type: 'import', status: 'error', profile_id: null, error: msg };
            syncVpnState(dev.state);
          };
          if (dev.importError) return fail(dev.importError);
          if (!/\[Interface\]/.test(cfg) || !/PrivateKey\s*=/.test(cfg) || !/\[Peer\]/.test(cfg)) {
            return fail('That VPN file is not a valid WireGuard config');
          }
          const name = String(body.name || 'My VPN').slice(0, 32) || 'My VPN';
          const profiles = dev.state.vpn.profiles;
          const base = name.toLowerCase().replace(/[^a-z0-9]+/g, '').slice(0, 12) || 'home';
          let id = base, n = 1;
          while (profiles.some((p) => p.id === id)) id = base + (++n);
          const ep = cfg.match(/Endpoint\s*=\s*([^\s]+)/);
          profiles.push({ id, provider: 'wireguard', name, active: false, connected: false, endpoint: ep ? ep[1] : 'vpn.example.net:51820', country: null });
          dev.state.vpn.error = null;
          dev.state.vpn.failed_id = null;
          dev.state.vpn.action = { id: rid, type: 'import', status: 'done', profile_id: id, error: null };
          syncVpnState(dev.state);
        });
        return;
      }
      if (op === 'vpn.connect') {
        dev.vpnConnectPosts++;
        syncVpnState(dev.state);
        const prof = dev.state.vpn.profiles.find((p) => p.id === body.id);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        if (!prof) { dev.state.vpn.error = 'That VPN profile is missing'; syncVpnState(dev.state); return; }
        dev.state.vpn.error = null;
        dev.state.vpn.failed_id = null;
        dev.state.vpn.active = prof.id;
        dev.state.vpn.connected = false;
        for (const p of dev.state.vpn.profiles) { p.active = p.id === prof.id; p.connected = false; }
        syncVpnState(dev.state);
        later(350, () => {
          if (dev.state.vpn && dev.state.vpn.active === prof.id) {
            prof.connected = true;
            dev.state.vpn.connected = true;
            syncVpnState(dev.state);
          }
        });
        return;
      }
      if (op === 'vpn.disconnect') {
        dev.vpnDisconnectPosts++;
        syncVpnState(dev.state);
        dev.state.vpn.active = null;
        dev.state.vpn.connected = false;
        dev.state.vpn.error = null;
        dev.state.vpn.failed_id = null;
        for (const p of dev.state.vpn.profiles) { p.active = false; p.connected = false; }
        syncVpnState(dev.state);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'vpn.forget') {
        dev.vpnForgetPosts++;
        syncVpnState(dev.state);
        dev.state.vpn.profiles = dev.state.vpn.profiles.filter((p) => p.id !== body.id);
        if (dev.state.vpn.active === body.id) {
          dev.state.vpn.active = null;
          dev.state.vpn.connected = false;
        }
        dev.state.vpn.error = null;
        dev.state.vpn.failed_id = null;
        syncVpnState(dev.state);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        return;
      }
      if (op === 'led.set') {
        dev.ledPosts++;
        const night = !!body.night;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(dev.ledDelayMs, () => { dev.state.led_night = night; });
        return;
      }
      if (op === 'dns.set') {
        if (body.profile) dev.state.dns_profile = body.profile;
      } else if (op === 'rename') {
        dev.state.family_name = body.family_name || null;
      } else if (op === 'network.forget') {
        dev.state.saved_networks = (dev.state.saved_networks || []).filter((s) => s.ssid !== body.ssid);
        dev.state.networks = (dev.state.networks || []).filter((n) => n.ssid !== body.ssid);
        if (dev.state.uplink_ssid === body.ssid) { dev.state.uplink_ssid = null; dev.state.state = 'OFFLINE'; }
        syncTrustState(dev.state);
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end('{"ok":true,"queued":true}');
    });
    return;
  }
  // an extra's own page script, as a signed bundle serves it: /travelcat/extras/<name>/extra.js. Only qxextra exists
  // (and, under its own name, the channel extra being installed in this run).
  if (u.pathname.startsWith('/travelcat/extras/') || /\/extra\.js$/.test(u.pathname)) {
    dev.extraHits.push(u.pathname.replace('/travelcat/', '') + u.search);
    const extra = /^\/travelcat\/extras\/([a-z][a-z0-9_-]{0,31})\/extra\.js$/.exec(u.pathname);
    if (!extra || (extra[1] !== 'qxextra' && extra[1] !== dev.channelExtra)) { res.writeHead(404); res.end('not found'); return; }
    res.writeHead(200, { 'Content-Type': MIME['.js'], 'Cache-Control': 'no-store' });
    res.end(extra[1] === 'qxextra' ? QX_EXTRA : QX_EXTRA.replace(/qxextra/g, extra[1]));
    return;
  }
  if (u.pathname === '/') { res.writeHead(302, { Location: '/travelcat/' }); res.end(); return; }
  let rel = u.pathname.startsWith('/travelcat/') ? u.pathname.slice('/travelcat/'.length) : u.pathname.slice(1);
  if (rel === '') rel = 'index.html';
  const full = path.resolve(WEB, rel);
  if (!full.startsWith(WEB) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
    res.writeHead(404); res.end('not found'); return;
  }
  res.writeHead(200, { 'Content-Type': MIME[path.extname(full)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
  fs.createReadStream(full).pipe(res);
});

/* ---------------- CDP ---------------- */
/* The Library's files live on another port of the page's own host (app.js MEDIA_PORT: 8081 over http, 8082 over
 * TLS). Nothing binds those ports here — 8082 is another service's on this machine — so what a test Chrome asks
 * of them is answered in flight (CDP Fetch), before any socket: by then the page's CSP and its mixed-content
 * rule have let the URL through or blocked it, which is what the tests are about. One fixture answers per path;
 * every request's origin and path are kept in dev.mediaHits. The bytes themselves — static files, Range — are
 * the media server's, proved by tools/simulate-firstboot.sh (http) with the image's own lighttpd. */
const tinyPng = () => {   // a 2x2 opaque PNG built here: no fixture file, and Chrome decodes it (naturalWidth 2)
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    const crc = Buffer.alloc(4); crc.writeUInt32BE(zlib.crc32(td) >>> 0);
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(2, 0); ihdr.writeUInt32BE(2, 4); ihdr[8] = 8; ihdr[9] = 6;   // 2x2, 8-bit RGBA
  const raw = Buffer.from([0, 255, 0, 0, 255, 255, 0, 0, 255, 0, 255, 0, 0, 255, 255, 0]);
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
};
const MEDIA_TYPES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', heic: 'image/heic', mp3: 'audio/mpeg',
  flac: 'audio/flac', mp4: 'video/mp4', mkv: 'video/x-matroska', txt: 'text/plain; charset=utf-8', pdf: 'application/pdf' };
const mediaFor = (pathname) => {
  const type = MEDIA_TYPES[pathname.split('.').pop().toLowerCase()];
  if (!type) return null;
  return { type, body: /^(png|jpe?g)$/.test(pathname.split('.').pop().toLowerCase()) ? tinyPng() : Buffer.from(`fixture: ${pathname}\n`) };
};
const NO_SERVICE_WORKER = `Object.defineProperty(Navigator.prototype, 'serviceWorker', { configurable: true,   // a test that wants the network, not the shell cache
  get() { return { register: () => Promise.reject(new Error('no service worker in this test')) }; } });`;

async function launchChrome(url, extraArgs = [], opts = {}) {
  const port = await freePort();
  const profile = `/tmp/tc-web-sim-${process.pid}-${port}`;
  const args = [...extraArgs, '--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
    `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`, '--hide-scrollbars',
    '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--disable-sync',
    '--window-size=390,664', 'about:blank'];
  const child = spawn(CHROME, args, { stdio: ['ignore', 'ignore', 'pipe'] });
  let err = '';
  child.stderr.on('data', (d) => { err += d; });
  let page = null;
  for (let i = 0; i < 100 && !page; i++) {
    await sleep(100);
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      page = list.find((t) => t.type === 'page');
    } catch {}
  }
  if (!page) throw new Error('chrome failed to start: ' + err.slice(0, 300));
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  let seq = 0;
  const pending = new Map();
  const errors = [];
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id) {
      const p = pending.get(m.id); pending.delete(m.id);
      if (p) m.error ? p.reject(new Error(JSON.stringify(m.error))) : p.resolve(m.result);
    } else if (m.method === 'Fetch.requestPaused') {
      const u = new URL(m.params.request.url);
      dev.mediaHits.push(u.origin + decodeURIComponent(u.pathname));
      const hit = mediaFor(u.pathname);
      const headers = hit
        ? [{ name: 'Content-Type', value: hit.type }, { name: 'Content-Length', value: String(hit.body.length) }]
        : [{ name: 'Content-Type', value: 'text/plain' }];
      const body = hit ? hit.body : Buffer.from('not found');
      send('Fetch.fulfillRequest', { requestId: m.params.requestId, responseCode: hit ? 200 : 404, responseHeaders: headers,
        body: body.toString('base64') }).catch(() => {});   // a request the page gave up on answers nothing
    } else if (m.method === 'Runtime.exceptionThrown') {
      errors.push('EXC: ' + (m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text));
    } else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
      errors.push('CONSOLE: ' + m.params.args.map((a) => a.value ?? a.description).join(' '));
    }
  };
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++seq; pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
  await send('Page.enable'); await send('Runtime.enable');
  await send('Fetch.enable', { patterns: [{ urlPattern: '*://*:8081/*' }, { urlPattern: '*://*:8082/*' }] });   // the media ports only
  if (opts.noServiceWorker) await send('Page.addScriptToEvaluateOnNewDocument', { source: NO_SERVICE_WORKER });
  await send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  const ev = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result?.value;
  };
  const goto = async (pathname) => {
    const u = new URL(pathname, url);
    u.searchParams.set('t', String(Date.now()) + '-' + Math.random().toString(36).slice(2, 6));
    await send('Page.navigate', { url: u.toString() });
    await sleep(500);
  };
  const waitFor = async (expr, timeout = 6000, step = 80) => {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      // An expression that reads a screen that is not there yet (a bare `.hidden` on null) is a page still in
      // motion, not the end of the suite: on a loaded box it once was (build 202612220230, under load). It is
      // asked again until the budget is spent; anything else an expression throws still ends the run.
      try { if (await ev(expr)) return true; } catch (e) { if (!/Cannot read propert/.test(String(e.message))) throw e; }
      await sleep(step);
    }
    return false;
  };
  const tap = async (selector) => {   // real pointer press/release through Chrome hit-testing, not element.click()
    const pos = JSON.parse(await ev(`(() => {
      const e = document.querySelector(${JSON.stringify(selector)});
      if (!e) return 'null';
      e.scrollIntoView({ block: 'center' });
      const r = e.getBoundingClientRect();
      return JSON.stringify({ x: r.left + r.width / 2, y: r.top + r.height / 2 });
    })()`));
    if (!pos) throw new Error('tap: missing ' + selector);
    await sleep(70);
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: pos.x, y: pos.y, button: 'left', clickCount: 1 });
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: pos.x, y: pos.y, button: 'left', clickCount: 1 });
    await sleep(90);
  };
  const close = async () => {
    try { ws.close(); } catch {}
    child.kill('SIGKILL');
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch {}
  };
  return { send, ev, goto, waitFor, tap, errors, close };
}

/* ---------------- tests ---------------- */
const results = [];
function ck(name, ok, detail = '') {
  results.push({ name, ok: !!ok, detail: String(detail).slice(0, 240) });
  console.log(`  ${ok ? 'PASS' : 'FAIL'} ${name}${ok || !detail ? '' : ' — ' + detail}`);
}

const port = await freePort();
await new Promise((r) => server.listen(port, '127.0.0.1', r));
const base = `http://localhost:${port}`;
/* The app's trusted https address (DESIGN §install) as a test origin: the same handler over TLS, under a
 * throwaway certificate made here for its name (never a real pair), trusted only by the test Chrome that is told
 * to ignore certificate errors. What is under test is the page's behaviour per origin; the cat's real
 * certificate and listener are tools/simulate-firstboot.sh's. */
const TLS_HOST = 'travelcat.tyler-browning.com';
const MEDIA_HTTP = ['http://travel.cat:8081', 'http://192.168.77.1:8081'], MEDIA_TLS = `https://${TLS_HOST}:8082`;
const securePort = await freePort();
let secureBase = '';
let secureServer = null;
try {
  const dir = fs.mkdtempSync('/tmp/tc-web-sim-tls-');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', '2',
    '-subj', `/CN=${TLS_HOST}`, '-addext', `subjectAltName=DNS:${TLS_HOST}`, '-keyout', `${dir}/key.pem`, '-out', `${dir}/cert.pem`],
    { stdio: 'ignore' });
  secureServer = https.createServer({ key: fs.readFileSync(`${dir}/key.pem`), cert: fs.readFileSync(`${dir}/cert.pem`) },
    server.listeners('request')[0]);
  fs.rmSync(dir, { recursive: true, force: true });
  await new Promise((r) => secureServer.listen(securePort, '127.0.0.1', r));
  secureBase = `https://${TLS_HOST}:${securePort}`;
} catch (err) { secureBase = ''; }
const chrome = await launchChrome(base);
try {
  /* A. finish setup: first POST fails, state lags, reload inside grace stays on home, then confirms */
  resetDev({ walkthrough_done: false });
  dev.doneFailures = 1;      // first walkthrough.done POST dropped
  dev.doneDelayMs = 3000;    // accepted write lands in state after the grace-window checks
  await chrome.goto('/travelcat/#home');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#home');
  ck('setup opens when not done', await chrome.waitFor(`!document.querySelector('#walkthrough').hidden`, 4000));
  for (const sel of ['#wt-begin', '#wt-name-next', '#wt-dns-next', '#wt-net-later']) {
    await chrome.ev(`document.querySelector('${sel}').click()`); await sleep(140);
  }
  // click Done and sample every 120 ms for 1.1 s: overlay must stay hidden (no bounce back to setup)
  await chrome.ev(`document.querySelector('#wt-done').click()`);
  let bounced = false;
  for (let i = 0; i < 9; i++) {
    await sleep(120);
    if (await chrome.ev(`!document.querySelector('#walkthrough').hidden`)) bounced = true;
  }
  ck('finish: overlay stays closed while done POST fails/lags (no setup bounce)', !bounced);
  ck('finish: local completion marker is pending while server is behind', await chrome.ev(`!!localStorage.getItem('tc-wt-pending')`));
  ck('finish: state GET still lags at walkthrough_done=false here', dev.state.walkthrough_done === false);
  // reload inside the grace window while server still false: must stay on home, not reopen setup
  await chrome.goto('/travelcat/#home');
  await sleep(450);
  ck('reload inside grace: setup does NOT reopen', await chrome.ev(`document.querySelector('#walkthrough').hidden && location.hash === '#home'`));
  ck('finish POST retried after failure', dev.donePosts >= 2, `donePosts=${dev.donePosts}`);
  // wait for server truth + client confirmation
  const confirmed = await chrome.waitFor(`!localStorage.getItem('tc-wt-pending')`, 8000);
  ck('done save confirms once state catches up (marker cleared)', confirmed && dev.state.walkthrough_done === true, `server=${dev.state.walkthrough_done}`);
  for (let i = 0; i < 6; i++) { await sleep(150); if (await chrome.ev(`!document.querySelector('#walkthrough').hidden`)) bounced = true; }
  ck('confirmed: overlay still hidden after polls', !bounced);
  await chrome.goto('/travelcat/#home'); await sleep(400);
  ck('reload after confirmed: stays on home', await chrome.ev(`document.querySelector('#walkthrough').hidden`));

  /* B. join: POST lost once (AP drop), poll fails once, UI keeps place/retries → Connecting → Online */
  resetDev({
    walkthrough_done: true,
    networks: [
      { ssid: 'CoffeeShop_Free', bars: 3, locked: false },
      { ssid: 'Hilton Honors', bars: 2, locked: true },
    ],
  });
  dev.joinFailures = 1;    // first network.join POST dies with the AP drop
  dev.joinDelayMs = 1400;  // engine: joining 150 ms, Online 1.4 s later
  await chrome.goto('/travelcat/#networks');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#networks');
  ck('networks list ready', await chrome.waitFor(`document.querySelectorAll('#net-list button').length === 2`, 3000));
  await chrome.ev(`document.querySelectorAll('#net-list button')[0].click()`);
  const connecting = await chrome.waitFor(`location.hash === '#home' && /Connecting/.test(document.querySelector('#status-title').textContent)`, 2500);
  ck('lost join POST: still lands on home showing Connecting (position kept)', connecting, await chrome.ev(`document.querySelector('#status-title').textContent`));
  for (let i = 0; i < 40 && dev.joinPosts < 2; i++) await sleep(80);
  ck('join POST retried automatically after drop', dev.joinPosts >= 2, `joinPosts=${dev.joinPosts}`);
  // force one state poll fetch failure while joining (should show reconnecting, not lose the join)
  dev.stateFailures = 1;
  const online = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Online' && document.querySelector('#pill-text').textContent === 'Online'`, 9000);
  ck('transient poll loss + join retry → Connected when uplink really up', online && dev.state.uplink_ssid === 'CoffeeShop_Free', `state=${JSON.stringify({ state: dev.state.state, uplink: dev.state.uplink_ssid, joining: dev.state.joining })}`);
  ck('home shows the joined network', await chrome.ev(`document.querySelector('#row-net-value').textContent === 'CoffeeShop_Free'`));

  /* B2. WPA3: a WPA3-only network joins through the same picker and the same sentence. The app
   * promises no Wi-Fi version anywhere (the engine picks sae from the scan list — the tcstate
   * wpa3 scenario proves the join's uci); the sheet's one sentence is what can happen. */
  resetDev({
    walkthrough_done: true, state: 'OFFLINE', uplink_ssid: null, joining: null,
    networks: [
      { ssid: 'WPA3 Only Home', bars: 4, locked: true, sae: true, psk: false },
      { ssid: 'HomeMix', bars: 3, locked: true, sae: true, psk: true },
      { ssid: 'OldTrusty', bars: 2, locked: true, sae: false, psk: true },
    ],
  });
  dev.joinDelayMs = 0;
  await chrome.goto('/travelcat/#networks');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#networks');
  ck('wpa3 picker lists all three kinds', await chrome.waitFor(`document.querySelectorAll('#net-list button').length === 3`, 3000));
  await chrome.ev(`document.querySelectorAll('#net-list button')[0].click()`);
  ck('a WPA3-only network opens the ordinary password sheet', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Join “WPA3 Only Home”'`, 2500), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  const pskCopy = await chrome.ev(`document.querySelector('#sheet-body').innerText.replace(/\\s+/g, ' ')`);
  ck('the password sheet says what can happen — no Wi-Fi version promised or blamed', pskCopy.includes('This network needs a password. Travel Cat keeps it on the router only — never online.') && !/WPA/.test(pskCopy), pskCopy);
  await chrome.ev(`document.querySelector('#psk-input').value = 'new-home-psk-1'`);
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  ck('a WPA3-only network joins, end to end', await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Online'`, 6000) && dev.state.uplink_ssid === 'WPA3 Only Home', JSON.stringify({ state: dev.state.state, uplink: dev.state.uplink_ssid }));
  const joinSsid = async (name) => {
    await sleep(250);   // let the previous join's polls settle before re-rendering the picker
    await chrome.goto('/travelcat/#networks');
    let idx = -1;   // waitFor answers booleans: the row's index comes from ev, polled here
    for (let i = 0; i < 20 && idx < 0; i++) {
      idx = Number(await chrome.ev(`(Array.from(document.querySelectorAll('#net-list button')).findIndex((b) => b.querySelector('.net-name').textContent === ${JSON.stringify(name)}))`));
      if (!(idx >= 0)) await sleep(150);
    }
    if (!(idx >= 0)) return `no row for ${name}`;
    await chrome.ev(`document.querySelectorAll('#net-list button')[${idx}].click()`);
    const sheet = await chrome.waitFor(`document.querySelector('#sheet-title').textContent === ${JSON.stringify(`Join “${name}”`)}`, 3000);
    if (!sheet) return `no sheet for ${name}: ${await chrome.ev(`document.querySelector('#sheet-title').textContent`)}`;
    await chrome.ev(`document.querySelector('#psk-input').value = 'a-typical-psk'`);
    await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
    const up = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Online'`, 6000);
    if (!up) return `never Online for ${name}: state=${dev.state.state} joining=${dev.state.joining}`;
    for (let i = 0; i < 30 && dev.state.uplink_ssid !== name; i++) await sleep(100);   // the Online pill may predate the uplink's own name
    return dev.state.uplink_ssid === name ? true : `uplink=${dev.state.uplink_ssid}`;
  };
  const mixJoin = await joinSsid('HomeMix');
  ck('a transition-mode (WPA2+WPA3) network joins as before', mixJoin === true, String(mixJoin));
  const oldJoin = await joinSsid('OldTrusty');
  ck('a WPA2 network joins as before', oldJoin === true, String(oldJoin));

  /* C. status poll reflects uplink truth within ~2 s (foreground poll 1.5 s) */
  resetDev({ walkthrough_done: true, state: 'OFFLINE', uplink_ssid: null, joining: null });
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Not connected'`, 2500);
  const t0 = Date.now();
  dev.state.state = 'ONLINE'; dev.state.uplink_ssid = 'Lobby_WiFi';
  const sawOnline = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Online'`, 4000, 40);
  const dt = Date.now() - t0;
  ck('uplink up reflected as Online within ~2.5 s', sawOnline && dt <= 2600, `${dt} ms`);
  const hits0 = dev.stateHits;
  await sleep(3200);
  ck('foreground polling ~1.5 s (2-3 state GETs in 3.2 s)', dev.stateHits - hits0 >= 2 && dev.stateHits - hits0 <= 4, `hits=${dev.stateHits - hits0}`);

  /* D. 4xx/error on done shouldn't reopen; failed join shows retry state */
  resetDev({ walkthrough_done: true, state: 'OFFLINE', uplink_ssid: null,
    networks: [{ ssid: 'Locked_Net', bars: 3, locked: false }] });
  dev.joinDelayMs = 500;
  await chrome.goto('/travelcat/#networks');
  await chrome.waitFor(`document.querySelectorAll('#net-list button').length === 1`, 3000);
  await chrome.ev(`document.querySelectorAll('#net-list button')[0].click()`);
  const up = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Online'`, 5000);
  ck('second join completes normally', up);
  // timeout path: engine clears joining without online -> UI surfaces a retry, not silent
  resetDev({ walkthrough_done: true, state: 'OFFLINE', uplink_ssid: null,
    networks: [{ ssid: 'Dead_Net', bars: 2, locked: false }] });
  dev.joinDelayMs = 99999; // never online; simulate engine clearing joining at timeout
  await chrome.goto('/travelcat/#networks');
  await chrome.waitFor(`document.querySelectorAll('#net-list button').length === 1`, 3000);
  await chrome.ev(`document.querySelectorAll('#net-list button')[0].click()`);
  ck('timeout test: Connecting first', await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Connecting…'`, 2500));
  for (let i = 0; i < 30 && dev.state.joining !== 'Dead_Net'; i++) await sleep(50);
  await sleep(1300); // let a poll confirm the server's joining state
  dev.state.joining = null; // engine timeout clears joining (no online)
  const failedUi = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Couldn’t join' && document.querySelector('#status-action').textContent === 'Try again'`, 5000);
  ck('join timeout surfaces retry state (title + Try again)', failedUi, await chrome.ev(`document.querySelector('#status-title').textContent`));
  const joinWhy = await chrome.ev(`document.querySelector('#status-sub').textContent`);
  ck('…and does not blame the password alone: a sign-in or security type the cat cannot use is named as the other reason', joinWhy === 'Check the password for “Dead_Net”, or this network uses a sign-in or security type Travel Cat can’t use.', joinWhy);

  /* ===== E: saved-network trust toggle + protection status / blocklist update ===== */
  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'Hilton Honors',
    saved_networks: [
      { ssid: 'Hilton Honors', trusted: false, current: true },
      { ssid: 'HomeNet', trusted: false, current: false },
    ],
    networks: [
      { ssid: 'Hilton Honors', bars: 4, locked: true, current: true, saved: true, trusted: false },
      { ssid: 'HomeNet', bars: 3, locked: true, current: false, saved: true, trusted: false },
      { ssid: 'Cafe Free', bars: 2, locked: false, current: false, saved: false, trusted: false },
    ],
    uplink_trusted: false, protection: 'strict',
    blocklist: { active: true, source: 'live', entries: 363000, updated: Math.floor(Date.now() / 1000) - 7200, busy: false, error: null },
  });
  await chrome.goto('/travelcat/#networks');
  ck('saved networks are listed separately on the picker, each with a trust control', await chrome.waitFor(`document.querySelectorAll('#saved-list .saved-row').length === 2 && document.querySelectorAll('#saved-list .saved-item .trust-chip').length === 2 && [...document.querySelectorAll('#saved-list .trust-chip')].every((c) => c.textContent === 'Strict')`, 3000), await chrome.ev(`document.querySelector('#saved-list').innerText`));
  ck('saved list explains strict vs home in plain words', await chrome.ev(`document.querySelector('#saved-list').innerText.includes('strict protection') && document.querySelector('#saved-list').innerText.includes('2 saved') === false`));
  ck('saved scan rows get a trust chip; unsaved rows do not', await chrome.waitFor(`document.querySelectorAll('#net-list .trust-chip').length === 2 && document.querySelector('#net-list .trust-chip').textContent === 'Strict'`, 3000));
  await chrome.ev(`document.querySelector('#net-list .trust-chip').click()`);
  ck('trust chip opens confirmation sheet with home/public explanations', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Protection for this network' && document.querySelector('#sheet-body').innerText.includes('Home network — trusted') && document.querySelector('#sheet-body').innerText.includes('Strict protection') && document.querySelector('#sheet-body').innerText.includes('spyware')`, 2500));
  await chrome.ev(`document.querySelector('#sheet-body input[name="trust-choice"][value="yes"]').click(); document.querySelector('#trust-save').click()`);
  const trustedHome = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#row-protection-value').textContent === 'Home · lighter'`, 5000);
  ck('marking a saved network Home applies lenient protection and turns the blocklist off', trustedHome && dev.state.protection === 'lenient' && dev.state.uplink_trusted === true && dev.state.blocklist.active === false && dev.state.blocklist.source === 'off', JSON.stringify({ prot: dev.state.protection, bl: dev.state.blocklist }));
  ck('scan row chip reflects Home after state confirms', await chrome.waitFor(`document.querySelector('#net-list .trust-chip').textContent === 'Home'`, 4000), await chrome.ev(`document.querySelector('#net-list .trust-chip').textContent`));
  ck('saved network trust control reflects Home after state confirms', await chrome.waitFor(`document.querySelector('#saved-list .trust-chip').textContent === 'Home'`, 4000), await chrome.ev(`document.querySelector('#saved-list .trust-chip').textContent`));

  await chrome.ev(`document.querySelector('#saved-list .saved-row').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Protection for this network'`, 2000);
  await chrome.ev(`document.querySelector('#sheet-body input[name="trust-choice"][value="no"]').click()`);
  dev.trustFailures = 1;
  await chrome.ev(`document.querySelector('#trust-save').click()`);
  ck('trust save failure stays in sheet with plain error and retry enabled', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#trust-error').hidden && document.querySelector('#trust-error').textContent.includes('Can’t reach Travel Cat') && !document.querySelector('#trust-save').disabled`, 3000), await chrome.ev(`document.querySelector('#trust-error').textContent`));
  await chrome.ev(`document.querySelector('#trust-save').click()`);
  const strictAgain = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#row-protection-value').textContent === 'Strict ON'`, 5000);
  ck('retry marks the network public/untrusted → strict protection and blocklist on', strictAgain && dev.state.protection === 'strict' && dev.state.uplink_trusted === false && dev.state.blocklist.active === true && dev.state.blocklist.source === 'live' && dev.trustPosts >= 3, JSON.stringify({ posts: dev.trustPosts, bl: dev.state.blocklist }));

  await chrome.goto('/travelcat/#protection');
  ck('protection screen shows strict status, uplink and blocklist entries', await chrome.waitFor(`document.querySelector('#prot-headline').textContent === 'Protection is ON' && document.querySelector('#prot-summary').textContent.includes('Hilton Honors') && document.querySelector('#prot-list-value').textContent.includes('363,000 sites')`, 3500), await chrome.ev(`document.querySelector('#prot-card').innerText`));
  ck('protection screen shows the last blocklist update time', await chrome.waitFor(`!document.querySelector('#prot-updated').hidden && /Last updated .*(just now|min ago|h ago)/.test(document.querySelector('#prot-updated').textContent)`, 2500), await chrome.ev(`document.querySelector('#prot-updated').textContent`));
  dev.state.blocklist = { ...dev.state.blocklist, updated: 0 };
  ck('blocklist with no successful update reads Last updated never', await chrome.waitFor(`!document.querySelector('#prot-updated').hidden && document.querySelector('#prot-updated').textContent.includes('Last updated never') && document.querySelector('#prot-updated').textContent.includes('checks for a newer list')`, 3500, 80), await chrome.ev(`document.querySelector('#prot-updated').textContent`));
  ck('protection explainer names spyware, malware, phishing, ads and trackers', await chrome.ev(`(() => { const t = document.querySelector('.explain-card').innerText; return /Spyware/.test(t) && /malware/.test(t) && /Phishing/.test(t) && /Ads/.test(t) && /trackers/.test(t); })()`), await chrome.ev(`document.querySelector('.explain-card').innerText`));
  dev.blocklistFailures = 1;
  await chrome.ev(`document.querySelector('#btn-blocklist-update').click()`);
  ck('manual blocklist update failure shows a plain error and re-enables the button', await chrome.waitFor(`!document.querySelector('#prot-err').hidden && document.querySelector('#prot-err').textContent.includes('Can’t reach Travel Cat') && !document.querySelector('#btn-blocklist-update').disabled`, 2500), await chrome.ev(`document.querySelector('#prot-err').textContent`));
  await chrome.ev(`document.querySelector('#btn-blocklist-update').click()`);
  const updBusy = await chrome.waitFor(`!document.querySelector('#prot-msg').hidden && document.querySelector('#prot-msg').textContent.includes('Checking for a newer list') && document.querySelector('#btn-blocklist-update').disabled && document.querySelector('#btn-blocklist-update').textContent === 'Updating…'`, 2500);
  ck('manual blocklist update posts blocklist.update and shows busy state', updBusy && dev.blocklistPosts === 2, `posts=${dev.blocklistPosts}`);
  ck('updated blocklist entries and timestamp appear when update finishes', await chrome.waitFor(`document.querySelector('#prot-list-value').textContent.includes('400,000 sites') && !document.querySelector('#prot-updated').hidden && /Last updated (just now|min ago)/.test(document.querySelector('#prot-updated').textContent) && !document.querySelector('#btn-blocklist-update').disabled && document.querySelector('#btn-blocklist-update').textContent === 'Update blocklist now'`, 5000), await chrome.ev(`document.querySelector('#prot-updated').textContent + ' / ' + document.querySelector('#btn-blocklist-update').textContent`));
  dev.blocklistEngineError = 'Could not download the blocklist — using the built-in backup list';
  await chrome.ev(`document.querySelector('#btn-blocklist-update').click()`);
  ck('engine blocklist failure appears in plain language and re-enables Update', await chrome.waitFor(`!document.querySelector('#prot-err').hidden && document.querySelector('#prot-err').textContent.includes('Could not download the blocklist') && !document.querySelector('#btn-blocklist-update').disabled`, 4500), await chrome.ev(`document.querySelector('#prot-err').textContent`));
  dev.blocklistEngineError = '';

  dev.state.protection = 'lenient'; dev.state.uplink_trusted = true; dev.state.blocklist = { active: false, source: 'off', entries: 0 };
  ck('protection screen shows the trusted-home lenient state', await chrome.waitFor(`document.querySelector('#prot-headline').textContent === 'Home network — lighter protection' && document.querySelector('#prot-list-value').textContent === 'Off on home network'`, 3500), await chrome.ev(`document.querySelector('#prot-card').innerText`));
  dev.state.state = 'PORTAL'; dev.state.protection = 'paused';
  ck('protection screen shows paused during hotel sign-in', await chrome.waitFor(`document.querySelector('#prot-headline').textContent === 'Protection is paused' && document.querySelector('#prot-summary').textContent.includes('finish signing in')`, 3500), await chrome.ev(`document.querySelector('#prot-summary').textContent`));

  /* ===== F: Mullvad novice flow, busy/error states, connect/disconnect ===== */
  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
  });
  await chrome.goto('/travelcat/#home');
  ck('home shows protection and VPN rows', await chrome.waitFor(`document.querySelector('#row-protection-value').textContent === 'Home · lighter' && document.querySelector('#row-vpn-value').textContent === 'Off'`, 3000));
  await chrome.ev(`document.querySelector('#row-vpn').click()`);
  ck('VPN screen is novice-friendly with honest Tailscale and kill-switch notes', await chrome.waitFor(`location.hash === '#vpn' && !document.querySelector('#screen-vpn').hidden && document.querySelector('#vpn-headline').textContent === 'VPN is off' && document.querySelector('#row-add-mullvad').innerText.includes('Mullvad VPN') && document.querySelector('#row-add-home').innerText.includes('Home VPN') && document.querySelector('#vpn-kill').innerText.includes('Kill switch') && document.querySelector('#vpn-tailscale summary').textContent.includes('USB stick') && /isn.t included/.test(document.querySelector('#vpn-tailscale').textContent)`, 3000), await chrome.ev(`document.querySelector('#vpn-tailscale').textContent`));

  await chrome.ev(`document.querySelector('#row-add-mullvad').click()`);
  ck('Mullvad sheet has account field, country picker and account help link', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Set up Mullvad VPN' && document.querySelector('#mv-account') && document.querySelector('#mv-country').options.length === 10 && !!document.querySelector('#sheet-body a[href*="mullvad.net"]')`, 2500));
  await chrome.ev(`document.querySelector('#mv-account').value = '123'; document.querySelector('#mv-submit').click()`);
  ck('invalid Mullvad account is rejected before posting with a plain explanation', await chrome.waitFor(`!document.querySelector('#mv-error').hidden && document.querySelector('#mv-error').textContent.includes('16-digit Mullvad account number')`, 1500) && dev.mullvadPosts === 0, `posts=${dev.mullvadPosts}`);
  await chrome.ev(`document.querySelector('#mv-account').value = '1234 5678 9012 3456'; document.querySelector('#mv-country').value = 'se'; document.querySelector('#mv-submit').click()`);
  ck('Mullvad setup shows busy/loading state while talking to Mullvad', await chrome.waitFor(`document.querySelector('#mv-submit').disabled && /Setting up/.test(document.querySelector('#mv-submit').textContent) && !!document.querySelector('.sheet-spinner-row:not([hidden])')`, 1800), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  const mvConnected = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-summary').textContent.includes('Connected via Mullvad VPN') && document.querySelector('#vpn-summary').textContent.includes('Sweden')`, 8000, 100);
  ck('Mullvad setup creates a profile, auto-connects and shows Connected via Sweden', mvConnected && dev.mullvadPosts === 1 && dev.vpnConnectPosts === 1 && dev.state.vpn.connected === true && dev.state.vpn.active === 'mullvad' && dev.state.vpn.profiles.some((p) => p.id === 'mullvad' && p.country === 'se'), JSON.stringify({ posts: dev.mullvadPosts, vpn: dev.state.vpn }));
  ck('Mullvad profile card shows provider, Connected, country and endpoint', await chrome.waitFor(`document.querySelector('#vpn-profiles .vpn-provider').textContent === 'Mullvad' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Connected' && document.querySelector('#vpn-profiles').innerText.includes('Sweden') && document.querySelector('#vpn-profiles').innerText.includes('185.65.134.2:51820')`, 4000), await chrome.ev(`document.querySelector('#vpn-profiles').innerText`));
  ck('home VPN row shows the connected country', await chrome.ev(`document.querySelector('#row-vpn-value').textContent.includes('Sweden')`), await chrome.ev(`document.querySelector('#row-vpn-value').textContent`));
  await chrome.ev(`document.querySelector('#vpn-profiles .vpn-actions button[aria-label^="Disconnect"]').click()`);
  ck('Disconnect turns the VPN off and updates the profile/card/home row', await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'VPN is off' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Off' && document.querySelector('#row-vpn-value').textContent === 'Off'`, 5000) && dev.vpnDisconnectPosts === 1);
  await chrome.ev(`document.querySelector('#vpn-profiles .vpn-actions button[aria-label^="Connect"]').click()`);
  ck('Connect brings the saved profile back up', await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Connected'`, 5000));

  dev.state.vpn = {
    connected: false, busy: false, error: null, active: 'mullvad', state: 'connecting', failed_id: null,
    action: { id: null, type: null, status: 'idle', profile_id: null, error: null },
    profiles: [{ id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: true, connected: false, endpoint: '185.65.134.2:51820', country: 'se' }],
  };
  const connectingUi = await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'Connecting VPN…' && document.querySelector('#vpn-badge').textContent === 'Connecting…' && document.querySelector('#vpn-card').dataset.tone === 'wait' && document.querySelector('#vpn-summary').textContent.includes('Mullvad VPN') && document.querySelector('#vpn-summary').textContent.includes('185.65.134.2:51820') && document.querySelector('#row-vpn-value').textContent === 'Connecting…' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Connecting…' && document.querySelector('#vpn-profiles .vpn-status').classList.contains('wait') && document.querySelector('#vpn-kill').textContent.includes('Kill switch is on while this VPN connects') && document.querySelector('#vpn-profiles .vpn-actions button[aria-label^="Disconnect"]') !== null`, 3500, 80);
  ck('state=connecting shows Connecting VPN…, waiting profile, kill switch and row', connectingUi, await chrome.ev(`document.querySelector('#vpn-card').innerText + ' / ' + document.querySelector('#vpn-profiles').innerText`));

  dev.state.vpn = {
    connected: false, busy: false, error: 'The VPN did not connect in time — check the VPN details and try again.',
    active: null, state: 'error', failed_id: 'mullvad',
    action: { id: null, type: null, status: 'idle', profile_id: null, error: null },
    profiles: [{ id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: false, connected: false, endpoint: '185.65.134.2:51820', country: 'se' }],
  };
  const failedConnect = await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'Couldn’t connect' && document.querySelector('#vpn-summary').textContent.includes('Mullvad VPN') && document.querySelector('#vpn-summary').textContent.includes('didn’t connect in time') && document.querySelector('#vpn-card').dataset.tone === 'error' && document.querySelector('#row-vpn-value').textContent === 'Check VPN' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Didn’t connect' && document.querySelector('#vpn-profiles .vpn-status').classList.contains('bad') && document.querySelector('#vpn-profiles .vpn-profile').classList.contains('bad') && !!document.querySelector('#vpn-profiles .vpn-profile-err') && document.querySelector('#vpn-profiles .vpn-profile-err').textContent.includes('The VPN didn’t connect in time') && document.querySelector('#vpn-profiles .vpn-actions button[aria-label="Try again Mullvad VPN"]') !== null`, 5000, 100);
  ck('terminal VPN connect failure shows plain state/reason, failed profile and Try again', failedConnect, await chrome.ev(`document.querySelector('#vpn-card').innerText + ' / ' + document.querySelector('#vpn-profiles').innerText`));
  await chrome.ev(`document.querySelector('#vpn-profiles .vpn-actions button[aria-label="Try again Mullvad VPN"]').click()`);
  ck('Try again reconnects the failed VPN and clears the error state', await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Connected' && document.querySelector('#row-vpn-value').textContent.includes('Sweden') && document.querySelector('#vpn-error').hidden`, 5500), await chrome.ev(`document.querySelector('#vpn-card').innerText`));

  dev.mullvadError = 'Mullvad account number was not accepted';
  await chrome.ev(`document.querySelector('#row-add-mullvad').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#mv-account')`, 2000);
  await chrome.ev(`document.querySelector('#mv-account').value = '1234567890123456'; document.querySelector('#mv-submit').click()`);
  ck('Mullvad refusal surfaces in plain language inside the sheet and allows retry', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#mv-error').hidden && document.querySelector('#mv-error').textContent.includes('Mullvad didn’t accept that account number') && !document.querySelector('#mv-submit').disabled`, 6000), await chrome.ev(`document.querySelector('#mv-error').textContent`));
  dev.mullvadError = '';
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);

  /* ===== G: Home WireGuard import, error/retry, profile management/forget ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 } });
  await chrome.goto('/travelcat/#vpn');
  await chrome.waitFor(`!document.querySelector('#screen-vpn').hidden`, 2000);
  await chrome.ev(`document.querySelector('#row-add-home').click()`);
  ck('Home VPN sheet explains the WireGuard file and has paste + file controls', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Set up Home VPN' && !!document.querySelector('#hv-config') && !!document.querySelector('#hv-file') && !!document.querySelector('label[for="hv-file"]') && document.querySelector('#sheet-body').innerText.includes('Keys stay on Travel Cat')`, 2500));
  await chrome.ev(`document.querySelector('#hv-config').value = 'hello'; document.querySelector('#hv-submit').click()`);
  ck('bad pasted config is rejected client-side with a plain explanation', await chrome.waitFor(`!document.querySelector('#hv-error').hidden && document.querySelector('#hv-error').textContent.includes('doesn’t look like a complete WireGuard file')`, 1500) && dev.importPosts === 0, `posts=${dev.importPosts}`);
  const wgKey = 'A'.repeat(43) + '=';
  const wgPub = 'B'.repeat(43) + '=';
  const wgCfg = `[Interface]\nPrivateKey = ${wgKey}\nAddress = 10.8.0.2/32\n\n[Peer]\nPublicKey = ${wgPub}\nEndpoint = vpn.example.net:51820\nAllowedIPs = 0.0.0.0/0, ::/0\n`;
  dev.importError = 'That VPN file has no valid private key';
  dev.importDelayMs = 1400;
  await chrome.ev(`document.querySelector('#hv-name').value = 'Home'; document.querySelector('#hv-config').value = ${JSON.stringify(wgCfg)}; document.querySelector('#hv-submit').click()`);
  const importBusyErr = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#hv-submit').disabled && !!document.querySelector('.sheet-spinner-row:not([hidden])') && document.querySelector('.sheet-spinner-row').textContent.includes('Still adding your Home VPN') && document.querySelector('#hv-error').hidden`, 2000, 60);
  ck('import busy→error path shows busy progress while vpn.action is busy', importBusyErr && dev.state.vpn.action.id === dev.lastImportRid && dev.state.vpn.action.status === 'busy', JSON.stringify({ rid: dev.lastImportRid, action: dev.state.vpn.action }));
  ck('bad VPN config from engine surfaces as plain error in the sheet and allows retry', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#hv-error').hidden && document.querySelector('#hv-error').textContent.includes('doesn’t look complete') && !document.querySelector('#hv-submit').disabled`, 5000), await chrome.ev(`document.querySelector('#hv-error').textContent`));
  ck('import failure correlates to the request_id action error', !!dev.lastImportRid && dev.state.vpn.action.id === dev.lastImportRid && dev.state.vpn.action.status === 'error' && dev.state.vpn.action.error === 'That VPN file has no valid private key', JSON.stringify(dev.state.vpn.action));
  dev.importError = '';
  dev.importDelayMs = 1200;
  await chrome.ev(`document.querySelector('#hv-submit').click()`);
  const importBusyDone = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#hv-submit').disabled && !!document.querySelector('.sheet-spinner-row:not([hidden])') && document.querySelector('.sheet-spinner-row').textContent.includes('Still adding your Home VPN')`, 2000, 60);
  ck('import busy→done path shows busy progress while vpn.action is busy', importBusyDone && dev.state.vpn.action.id === dev.lastImportRid && dev.state.vpn.action.status === 'busy', JSON.stringify({ rid: dev.lastImportRid, action: dev.state.vpn.action }));
  const homeVpnDone = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-summary').textContent.includes('Connected via Home') && document.querySelector('#vpn-summary').textContent.includes('vpn.example.net:51820')`, 8000, 100);
  ck('Home VPN import auto-connects and shows endpoint/status', homeVpnDone && dev.importPosts === 2 && dev.state.vpn.profiles.some((p) => p.provider === 'wireguard' && p.name === 'Home' && p.endpoint === 'vpn.example.net:51820') && dev.state.vpn.active === 'home', JSON.stringify(dev.state.vpn));
  ck('import success correlates to the request_id done action', !!dev.lastImportRid && dev.state.vpn.action.id === dev.lastImportRid && dev.state.vpn.action.status === 'done' && dev.state.vpn.action.profile_id === 'home' && dev.state.vpn.error === null, JSON.stringify(dev.state.vpn.action));
  ck('profile card shows WireGuard provider + endpoint + Connected', await chrome.waitFor(`document.querySelector('#vpn-profiles .vpn-provider').textContent === 'WireGuard' && document.querySelector('#vpn-profiles .vpn-status').textContent === 'Connected' && document.querySelector('#vpn-profiles').innerText.includes('vpn.example.net:51820')`, 4000), await chrome.ev(`document.querySelector('#vpn-profiles').innerText`));
  await chrome.ev(`document.querySelector('#vpn-profiles .btn-forget').click()`);
  ck('Forget opens a confirmation sheet', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === "Forget “Home”?"`, 2000), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  await chrome.ev(`document.querySelector('#vpn-forget-btn').click()`);
  ck('Forget removes the profile, disconnects and restores the empty VPN screen', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#vpn-headline').textContent === 'VPN is off' && !document.querySelector('#vpn-empty').hidden && document.querySelectorAll('#vpn-profiles .vpn-profile').length === 0`, 5000) && dev.vpnForgetPosts === 1 && dev.state.vpn.profiles.length === 0);

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
    vpn: { connected: false, busy: false, error: null, active: null, profiles: [
      { id: 'home', provider: 'wireguard', name: 'Home', active: false, connected: false, endpoint: 'vpn.example.net:51820', country: null },
      { id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: false, connected: false, endpoint: '185.65.134.2:51820', country: 'se' },
    ] } });
  await chrome.goto('/travelcat/#vpn');
  ck('VPN list shows provider badges for saved profiles', await chrome.waitFor(`document.querySelectorAll('#vpn-profiles .vpn-profile').length === 2 && [...document.querySelectorAll('#vpn-profiles .vpn-provider')].map((e) => e.textContent).sort().join('/') === 'Mullvad/WireGuard'`, 3000), await chrome.ev(`document.querySelector('#vpn-profiles').innerText`));
  await chrome.ev(`[...document.querySelectorAll('#vpn-profiles .vpn-actions button')].find((b) => b.getAttribute('aria-label') === 'Connect Home').click()`);
  ck('making Home active connects it', await chrome.waitFor(`document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-summary').textContent.includes('Connected via Home')`, 5000));
  await chrome.ev(`[...document.querySelectorAll('#vpn-profiles .vpn-actions button')].find((b) => b.getAttribute('aria-label') === 'Connect Mullvad VPN').click()`);
  ck('making Mullvad active switches the one active VPN', await chrome.waitFor(`document.querySelector('#vpn-summary').textContent.includes('Connected via Mullvad VPN') && document.querySelector('#vpn-summary').textContent.includes('Sweden')`, 5500) && dev.state.vpn.active === 'mullvad' && dev.state.vpn.profiles.filter((p) => p.active).length === 1, JSON.stringify(dev.state.vpn));

  /* ===== H: new screens + sheets a11y and 320x300 scroll/keyboard safety ===== */
  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'Hilton Honors',
    saved_networks: [
      { ssid: 'Hilton Honors', trusted: false, current: true },
      { ssid: 'HomeNet', trusted: true, current: false },
    ],
    networks: [
      { ssid: 'Hilton Honors', bars: 4, locked: true, current: true, saved: true, trusted: false },
      { ssid: 'HomeNet', bars: 3, locked: true, current: false, saved: true, trusted: true },
      { ssid: 'Cafe Free', bars: 2, locked: false, current: false, saved: false, trusted: false },
    ],
    uplink_trusted: false, protection: 'strict',
    blocklist: { active: true, source: 'live', entries: 363000, updated: Math.floor(Date.now() / 1000) - 3600, busy: false, error: null },
    vpn: { connected: true, busy: false, error: null, active: 'mullvad', state: 'connected', failed_id: null,
      action: { id: null, type: null, status: 'idle', profile_id: null, error: null }, profiles: [
      { id: 'mullvad', provider: 'mullvad', name: 'Mullvad VPN', active: true, connected: true, endpoint: '185.65.134.2:51820', country: 'se' },
      { id: 'home', provider: 'wireguard', name: 'Home', active: false, connected: false, endpoint: 'vpn.example.net:51820', country: null },
    ] },
  });
  for (const route of ['home', 'networks', 'protection', 'vpn', 'settings']) {
    await chrome.goto(`/travelcat/#${route}`);
    await sleep(300);
    const m = JSON.parse(await chrome.ev(`JSON.stringify({
      sw: document.documentElement.scrollWidth, iw: window.innerWidth,
      overflow: [...document.querySelectorAll('.screen:not([hidden]) *')].filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && (r.right > window.innerWidth + 1 || r.left < -1); }).map((e) => e.tagName + '.' + e.className).slice(0, 4),
      h1: document.querySelectorAll('.screen:not([hidden]) h1').length,
      nested: document.querySelectorAll('button button, button a, a button, button label').length,
      unnamed: [...document.querySelectorAll('.screen:not([hidden]) button')].filter((b) => b.offsetParent !== null && !(b.getAttribute('aria-label') || b.textContent.trim())).length,
      unlabeled: [...document.querySelectorAll('.screen:not([hidden]) input:not([type=radio]):not([type=checkbox]), .screen:not([hidden]) select, .screen:not([hidden]) textarea')].filter((i) => i.offsetParent !== null && !i.labels?.length && !i.getAttribute('aria-label')).length,
      small: [...document.querySelectorAll('.screen:not([hidden]) button, .screen:not([hidden]) a[href], .screen:not([hidden]) summary, .screen:not([hidden]) .back')].filter((e) => e.offsetParent !== null).map((e) => { const r = e.getBoundingClientRect(); return [e.id || String(e.className).split(' ')[0], Math.round(r.width), Math.round(r.height)]; }).filter((x) => x[2] < 44),
      dup: (() => { const ids = [...document.querySelectorAll('[id]')].map((e) => e.id); return ids.length - new Set(ids).size; })(),
    })`));
    ck(`${route}: no horizontal overflow at 390px`, m.sw <= m.iw + 1 && m.overflow.length === 0, JSON.stringify(m.overflow));
    ck(`${route}: a11y structure (one h1, no nested/unnamed buttons, labeled fields, unique ids)`, m.h1 === 1 && m.nested === 0 && m.unnamed === 0 && m.unlabeled === 0 && m.dup === 0, JSON.stringify(m));
    ck(`${route}: visible interactive targets are at least 44px tall`, m.small.length === 0, JSON.stringify(m.small.slice(0, 4)));
  }
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  const sheetFit = async (label) => {
    await sleep(320);
    const raw = await chrome.ev(`(() => { const s = document.querySelector('#sheet'); s.scrollTop = 0; const title = document.querySelector('#sheet-title').getBoundingClientRect(); const sr = s.getBoundingClientRect(); s.scrollTop = s.scrollHeight; const act = document.querySelector('#sheet-actions .btn-primary, #sheet-actions .btn-danger').getBoundingClientRect(); return JSON.stringify({ sw: document.documentElement.scrollWidth, iw: window.innerWidth, ssw: s.scrollWidth, scw: s.clientWidth, titleTop: Math.round(title.top), actBottom: Math.round(act.bottom), sheetBottom: Math.round(sr.bottom), vh: window.innerHeight, scrollable: s.scrollHeight > s.clientHeight }); })()`);
    const m = JSON.parse(raw);
    ck(`${label} sheet fits 320x300: title at top, primary action reachable, no horizontal overflow`, m.sw <= m.iw + 1 && m.ssw <= m.scw + 1 && m.titleTop >= 0 && m.actBottom <= m.sheetBottom + 1 && m.sheetBottom <= m.vh + 1 && m.scrollable, raw);
  };
  await chrome.goto('/travelcat/#networks');
  await chrome.waitFor(`document.querySelectorAll('#saved-list .saved-row').length === 2`, 2500);
  await chrome.ev(`document.querySelector('#saved-list .saved-row').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden`, 1500);
  await sheetFit('trust');
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.goto('/travelcat/#vpn');
  await chrome.waitFor(`!document.querySelector('#screen-vpn').hidden`, 1500);
  await chrome.ev(`document.querySelector('#row-add-mullvad').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#mv-account')`, 1500);
  await sheetFit('Mullvad');
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.ev(`document.querySelector('#row-add-home').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#hv-config')`, 1500);
  await sheetFit('Home VPN');
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.ev(`document.querySelector('#vpn-profiles .btn-forget').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent.includes('Forget')`, 1500);
  await sheetFit('forget VPN');
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#row-wifi-password')`, 1500);
  await chrome.ev(`document.querySelector('#row-wifi-password').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#ap-pw-input')`, 1500);
  await sheetFit('Wi-Fi password');
  await chrome.ev(`document.querySelector('#ap-pw-input').value = 'UnitA-Pass-2026'; document.querySelector('#ap-pw-submit').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#ap-pw-confirm')`, 1500);
  await sheetFit('Wi-Fi password confirm');
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });

  /* ===== I: Wi-Fi password — validation, confirm, pending across AP drop, clear ===== */
  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
    wifi_password_set: false, wifi_password_rev: 0, admin: { unlocked: false, seconds_left: 0 },
  });
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#settings');
  ck('settings shows the open Wi-Fi password row', await chrome.waitFor(`document.querySelector('#wifi-pw-value').textContent === 'Open' && document.querySelector('#row-wifi-password').innerText.includes('Wi-Fi password')`, 3000), await chrome.ev(`document.querySelector('#row-wifi-password').innerText`));
  await chrome.ev(`document.querySelector('#row-wifi-password').click()`);
  ck('password sheet has a hidden field, show/hide, 8–63 hint and Set password', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Set Wi-Fi password' && !!document.querySelector('#ap-pw-input') && document.querySelector('#ap-pw-input').type === 'password' && document.querySelector('#ap-pw-hint').textContent.includes('8–63') && document.querySelector('#ap-pw-submit').textContent === 'Set password'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#sheet-body .link-btn').click()`);
  ck('Show toggles the Wi-Fi password field to text and back', await chrome.ev(`document.querySelector('#ap-pw-input').type === 'text' && document.querySelector('#sheet-body .link-btn').textContent === 'Hide'`) && await chrome.ev(`document.querySelector('#sheet-body .link-btn').click(); document.querySelector('#ap-pw-input').type === 'password'`));
  await chrome.ev(`document.querySelector('#ap-pw-input').value = 'short'; document.querySelector('#ap-pw-submit').click()`);
  ck('short Wi-Fi password is rejected before posting', await chrome.waitFor(`!document.querySelector('#ap-pw-error').hidden && document.querySelector('#ap-pw-error').textContent.includes('8–63')`, 1500) && dev.wifiPasswordPosts === 0, `posts=${dev.wifiPasswordPosts}`);
  await chrome.ev(`document.querySelector('#ap-pw-input').value = '${'x'.repeat(64)}'; document.querySelector('#ap-pw-submit').click()`);
  ck('64-character Wi-Fi password is rejected before posting', await chrome.waitFor(`document.querySelector('#ap-pw-error').textContent.includes('8–63')`, 1500) && dev.wifiPasswordPosts === 0);
  await chrome.ev(`document.querySelector('#ap-pw-input').value = 'UnitA-Pass-2026'; document.querySelector('#ap-pw-submit').click()`);
  ck('confirm sheet warns this phone disconnects and how to reconnect', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Turn on Wi-Fi password?' && document.querySelector('#sheet-body').innerText.includes('disconnect') && document.querySelector('#sheet-body').innerText.includes('new password') && document.querySelector('#sheet-body').innerText.includes('travel.cat')`, 2000), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  dev.wifiFailures = 1;
  dev.wifiEngineDelayMs = 600;
  await chrome.ev(`document.querySelector('#ap-pw-confirm').click()`);
  ck('confirm posts and stores the pending password change across the link drop', await chrome.waitFor(`!!localStorage.getItem('tc-wifi-pw-pending') && !document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent.includes('Changing Wi-Fi password') && document.querySelector('#sheet-body').innerText.includes('reconnect') && document.querySelector('#sheet-body').innerText.includes('new password')`, 2500), await chrome.ev(`localStorage.getItem('tc-wifi-pw-pending')`));
  dev.stateFailures = 2;
  ck('link drop shows the reconnect hint rather than a generic error', await chrome.waitFor(`!document.querySelector('#conn-banner').hidden && document.querySelector('#conn-banner').textContent.includes('reconnect') && document.querySelector('#conn-banner').textContent.includes('new password') && document.querySelector('#conn-banner').textContent.includes('travel.cat')`, 5000), await chrome.ev(`document.querySelector('#conn-banner').textContent`));
  for (let i = 0; i < 50 && dev.wifiPasswordPosts < 2; i++) await sleep(100);
  ck('pending change retries after the lost POST', dev.wifiPasswordPosts >= 2, `posts=${dev.wifiPasswordPosts}`);
  const wifiSetConfirmed = await chrome.waitFor(`localStorage.getItem('tc-wifi-pw-pending') === null && document.querySelector('#sheet-title').textContent === 'Wi-Fi password is on' && document.querySelector('#sheet-body').innerText.includes('Reconnect')`, 8000, 100);
  ck('engine revision confirms the change and swaps to reconnect guidance', wifiSetConfirmed && dev.state.wifi_password_set === true && dev.lastWifiPassword === 'UnitA-Pass-2026' && dev.wifiPasswordPosts >= 2, JSON.stringify({ posts: dev.wifiPasswordPosts, set: dev.state.wifi_password_set }));
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  ck('settings row updates to Password on and rejoin hint remains after close', await chrome.waitFor(`document.querySelector('#wifi-pw-value').textContent === 'Password on' && !document.querySelector('#wifi-pw-note').hidden && document.querySelector('#wifi-pw-note').textContent.includes('new password')`, 3000), await chrome.ev(`document.querySelector('#wifi-pw-value').textContent + ' / ' + document.querySelector('#wifi-pw-note').textContent`));

  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
    wifi_password_set: true, wifi_password_rev: 4, admin: { unlocked: false, seconds_left: 0 },
  });
  dev.wifiEngineDelayMs = 2500;
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#wifi-pw-value').textContent === 'Password on'`, 3000);
  await chrome.ev(`document.querySelector('#row-wifi-password').click()`);
  await chrome.waitFor(`!!document.querySelector('#ap-pw-input')`, 1500);
  ck('existing password sheet offers Remove password (open Wi-Fi)', await chrome.ev(`document.querySelector('#ap-pw-remove').textContent.includes('Remove password')`));
  await chrome.ev(`document.querySelector('#ap-pw-input').value = 'Second-Pass-2026'; document.querySelector('#ap-pw-submit').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Change Wi-Fi password?' && document.querySelector('#sheet-body').innerText.includes('disconnect')`, 1500);
  await chrome.ev(`document.querySelector('#ap-pw-confirm').click()`);
  await sleep(350);
  ck('pending change is persisted before the phone disconnects', await chrome.ev(`!!localStorage.getItem('tc-wifi-pw-pending')`));
  dev.stateFailures = 2;
  await chrome.goto('/travelcat/#settings');
  await sleep(300);
  ck('reload keeps the pending change and shows the reconnect hint while offline', await chrome.ev(`!!localStorage.getItem('tc-wifi-pw-pending') && !document.querySelector('#conn-banner').hidden && document.querySelector('#conn-banner').textContent.includes('reconnect') && document.querySelector('#conn-banner').textContent.includes('new password')`), await chrome.ev(`document.querySelector('#conn-banner').textContent`));
  const afterReload = await chrome.waitFor(`localStorage.getItem('tc-wifi-pw-pending') === null && document.querySelector('#wifi-pw-value').textContent === 'Password on'`, 9000, 100);
  ck('server revision clears pending after reconnect and keeps Password on', afterReload && dev.state.wifi_password_set === true && dev.state.wifi_password_rev > 4, JSON.stringify({ rev: dev.state.wifi_password_rev, posts: dev.wifiPasswordPosts }));

  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true }],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
    wifi_password_set: true, wifi_password_rev: 7, admin: { unlocked: false, seconds_left: 0 },
  });
  dev.wifiEngineDelayMs = 200;
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#wifi-pw-value').textContent === 'Password on'`, 3000);
  await chrome.ev(`document.querySelector('#row-wifi-password').click()`);
  await chrome.waitFor(`!!document.querySelector('#ap-pw-remove')`, 1500);
  await chrome.ev(`document.querySelector('#ap-pw-remove').click()`);
  ck('clear confirm warns anyone nearby can join and this phone disconnects', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Remove Wi-Fi password?' && document.querySelector('#sheet-body').innerText.includes('anyone nearby') && document.querySelector('#sheet-body').innerText.includes('disconnect') && document.querySelector('#sheet-body').innerText.includes('no password')`, 1500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#ap-pw-confirm').click()`);
  ck('clear posts wifi.password.clear and completes to Wi-Fi is open again', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Wi-Fi is open again' && document.querySelector('#sheet-body').innerText.includes('no password')`, 7000, 100) && dev.wifiClearPosts === 1 && dev.state.wifi_password_set === false && dev.state.wifi_password_rev === 8, JSON.stringify({ clr: dev.wifiClearPosts, open: !dev.state.wifi_password_set, rev: dev.state.wifi_password_rev }));
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  ck('settings row returns to Open for revert-to-open', await chrome.waitFor(`document.querySelector('#wifi-pw-value').textContent === 'Open' && localStorage.getItem('tc-wifi-pw-pending') === null`, 3000));

  /* ===== J: admin slider grant unlocks Advanced; the update flow needs no grant ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', tier: 'simple', admin: { unlocked: false, seconds_left: 0 } });
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#tier-list input[value="advanced"]')`, 2000);
  ck('admin note is hidden while locked', await chrome.ev(`document.querySelector('#admin-note').hidden`));
  await chrome.ev(`document.querySelector('#tier-list input[value="advanced"]').click()`);
  ck('Advanced asks for the physical side switch', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Unlock Advanced' && document.querySelector('#sheet-body').innerText.includes('side of Travel Cat') && document.querySelector('#admin-wait').textContent.includes('Waiting')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('slider grant unlocks Advanced via admin.request and shows state.admin note', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#settings-advanced').hidden && document.querySelector('#admin-note').textContent === 'Admin unlocked by switch — 60 s' && !document.querySelector('#admin-note').hidden`, 7000, 100) && dev.tierPosts === 1, JSON.stringify({ tierPosts: dev.tierPosts, tier: dev.state.tier, note: await chrome.ev(`document.querySelector('#admin-note').textContent`) }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', admin: { unlocked: false, seconds_left: 0 } });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#tier-list input[value="advanced"]')`, 2000);
  await chrome.ev(`document.querySelector('#tier-list input[value="advanced"]').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Unlock Advanced'`, 2000);
  dev.adminGranted = true;
  dev.tierAdminError = 1;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('Advanced error from expired grant shows a plain message', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('unlock expired')`, 5000, 100), await chrome.ev(`document.querySelector('#sheet-error').textContent`));
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  const advancedRetryUi = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#settings-advanced').hidden`, 9000, 100);
  for (let i = 0; i < 20 && dev.state.tier !== 'advanced'; i++) await sleep(50);
  ck('Advanced retries and succeeds once the grant is accepted', advancedRetryUi && dev.tierPosts >= 2 && dev.state.tier === 'advanced', JSON.stringify({ tierPosts: dev.tierPosts, tier: dev.state.tier }));

  // A flip of the switch lasts a fraction of a second: the sheet has to catch it while it happens.
  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', admin: { unlocked: false, seconds_left: 0 } });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#tier-list input[value="advanced"]')`, 2000);
  await chrome.ev(`document.querySelector('#tier-list input[value="advanced"]').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Unlock Advanced'`, 2000);
  let flicks = 0;
  while (flicks < 4 && dev.tierPosts === 0) { dev.adminGranted = true; later(400, () => { dev.adminGranted = false; }); flicks++; await sleep(1200); }
  ck('a 400 ms flip of the switch is caught the first time, and unlocks Advanced', flicks === 1 && dev.tierPosts === 1 && await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#settings-advanced').hidden`, 7000, 100) && dev.state.tier === 'advanced', JSON.stringify({ flicks, posts: dev.tierPosts, tier: dev.state.tier }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', admin: { unlocked: false, seconds_left: 0 } });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#tier-list input[value="advanced"]')`, 2000);
  await chrome.ev(`document.querySelector('#tier-list input[value="advanced"]').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Unlock Advanced'`, 2000);
  await sleep(9000);
  const slowHint = await chrome.ev(`document.querySelector('#admin-wait').textContent + ' | error hidden: ' + document.querySelector('#sheet-error').hidden`);
  ck('no flip for 9 s: the sheet is still waiting, with no error, and says how to re-arm the switch', slowHint.includes('slide it back and flip it again') && slowHint.endsWith('error hidden: true') && dev.tierPosts === 0, slowHint);
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('…and a flip that late still unlocks — the wait is not the tap’s own 60 s', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#settings-advanced').hidden`, 7000, 100) && dev.tierPosts === 1 && dev.state.tier === 'advanced', JSON.stringify({ posts: dev.tierPosts, tier: dev.state.tier }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', admin: { unlocked: false, seconds_left: 0 } });
  dev.engineDrops = true;
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!!document.querySelector('#tier-list input[value="advanced"]')`, 2000);
  await chrome.ev(`document.querySelector('#tier-list input[value="advanced"]').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Unlock Advanced'`, 2000);
  dev.adminGranted = true;
  for (let i = 0; i < 60 && dev.tierPosts < 1; i++) await sleep(50);
  dev.adminGranted = false;   // the slider went back: nothing is granted by the time the engine looks
  const holding = await chrome.waitFor(`document.querySelector('#admin-wait').textContent === 'Unlocked — switching to Advanced…' && !document.querySelector('#sheet-backdrop').hidden`, 3000, 50);
  ck('queued is not unlocked: the sheet holds at “Unlocked — switching…” until the cat’s own state says Advanced', holding && dev.tierPosts === 1 && dev.state.tier !== 'advanced', JSON.stringify({ posts: dev.tierPosts, tier: dev.state.tier, wait: await chrome.ev(`document.querySelector('#admin-wait').textContent`) }));
  ck('…and when the engine never takes it, that is said and the sheet waits for the next flip', await chrome.waitFor(`!document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('went back before Travel Cat could switch') && document.querySelector('#admin-wait').textContent === 'Flip the side switch again to retry.' && document.querySelector('#sheet-title').textContent === 'Unlock Advanced'`, 9000, 100) && dev.tierPosts === 1, JSON.stringify({ posts: dev.tierPosts, error: await chrome.ev(`document.querySelector('#sheet-error').textContent`) }));
  dev.engineDrops = false;
  dev.adminGranted = true;
  ck('…and the next flip switches for real', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#settings-advanced').hidden`, 7000, 100) && dev.tierPosts === 2 && dev.state.tier === 'advanced', JSON.stringify({ posts: dev.tierPosts, tier: dev.state.tier }));

  /* Hand-over: Set up again (Advanced, side-slider gated). The walkthrough opens again from the
   * start, pre-filled; the saved uplink is forgotten; identity, extras, Live TV, Library, TLS pair
   * and the update channel all stay — read before and after, field by field. */
  const handoverState = () => resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', tier: 'advanced',
    family_name: 'The Millers', dns_profile: 'quad9', wifi_password_set: true, wifi_password_rev: 3,
    networks: [{ ssid: 'HomeNet', bars: 4, locked: true }],
    saved_networks: [{ ssid: 'HomeNet', trusted: true, current: true }],
    admin: { unlocked: false, seconds_left: 0 },
  });
  const keptFields = (s) => JSON.stringify({
    cat: s.cat, display_name: s.display_name, hostname: s.hostname, family_name: s.family_name,
    dns_profile: s.dns_profile, wifi_password_set: s.wifi_password_set, wifi_password_rev: s.wifi_password_rev, tier: s.tier,
    ota: { channel: s.ota.channel, current: s.ota.current, auto: s.ota.auto },
    extroot: { configured: s.storage.extroot.configured, active: s.storage.extroot.active },
    library: { mode: s.storage.library.mode, files: s.storage.library.files, password_set: s.storage.library.password_set },
  });
  handoverState();
  const keptBefore = keptFields(dev.state);   // read before: what the recipient must inherit
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#settings');
  ck('Advanced shows the Set up again row', await chrome.waitFor(`!!document.querySelector('#row-setup-again')`, 2000));
  await chrome.ev(`document.querySelector('#row-setup-again').click()`);
  const sheetCopy = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Set up again'`, 2500);
  const copy = await chrome.ev(`document.querySelector('#sheet-body').innerText.replace(/\\s+/g, ' ')`);
  ck('the confirmation says in plain words what stays and what the recipient does',
    /forgets the Wi-Fi network it joins/.test(copy) && /first-run guide opens again/.test(copy)
    && /picks their own Wi-Fi/.test(copy) && /Everything else stays/.test(copy)
    && /extras and Live TV/.test(copy) && /Library on its USB stick/.test(copy) && /automatic updates/.test(copy)
    && /filled in/.test(copy), copy);
  // refused: no grant — the sheet waits, nothing is posted, nothing changes
  await sleep(900);
  ck('without the grant nothing is posted and nothing changed', dev.restartPosts === 0 && dev.state.walkthrough_done === true && dev.state.uplink_ssid === 'HomeNet', JSON.stringify({ posts: dev.restartPosts }));
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);   // Cancel
  await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 2000);
  // the grant is live but the engine drops it: said in plain words, the sheet waits for the next flip
  handoverState();
  dev.engineDrops = true;
  await chrome.goto('/travelcat/#settings');
  await chrome.ev(`document.querySelector('#row-setup-again').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Set up again'`, 2000);
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('queued is not done: the sheet holds at “Unlocked — setting up again…”', await chrome.waitFor(`document.querySelector('#admin-wait').textContent === 'Unlocked — setting up again…' && !document.querySelector('#sheet-backdrop').hidden`, 4000, 50) && dev.restartPosts === 1, JSON.stringify({ posts: dev.restartPosts, wait: await chrome.ev(`document.querySelector('#admin-wait').textContent`) }));
  dev.adminGranted = false;   // the slider went back: nothing is granted by the time the engine looks
  ck('…and when the engine never takes it, the sheet says so and waits for the next flip', await chrome.waitFor(`!document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('went back before Travel Cat could set it up') && document.querySelector('#admin-wait').textContent === 'Flip the side switch again to retry.'`, 12000, 100), await chrome.ev(`document.querySelector('#sheet-error').textContent`));
  // the next flip: the sheet's retry loop is already waiting for the switch again (the error branch
  // re-armed it — no button to press) — the engine takes it this time: uplink gone, everything
  // kept, guide opens by itself, pre-filled
  dev.engineDrops = false;
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  const opened = await chrome.waitFor(`!document.querySelector('#walkthrough').hidden`, 12000, 100);
  ck('after the grant: the first-run guide opens by itself, from the start', opened && await chrome.ev(`!document.querySelector('.wt-step[data-step="0"]').hidden`), JSON.stringify({ posts: dev.restartPosts }));
  ck('the cat is offline with no uplink: the Wi-Fi step is the one that needs input', dev.state.state === 'OFFLINE' && dev.state.uplink_ssid === null && dev.state.joining === null && (dev.state.saved_networks || []).length === 0, JSON.stringify({ state: dev.state.state, uplink: dev.state.uplink_ssid, saved: dev.state.saved_networks }));
  ck('the guide is pre-filled with what the family chose (name, internet helper)', await chrome.ev(`document.querySelector('#wt-family').value`) === 'The Millers' && await chrome.waitFor(`document.querySelector('#wt-dns-list input[value="quad9"]').checked === true`, 3000, 100), JSON.stringify({ name: await chrome.ev(`document.querySelector('#wt-family').value`), quad9: await chrome.ev(`document.querySelector('#wt-dns-list input[value="quad9"]').checked`) }));
  const keptAfter = keptFields(dev.state);   // read after: the same fields, byte for byte
  ck('every kept thing is still there (identity, AP security, extras/storage, Library, update channel)', keptAfter === keptBefore, `before=${keptBefore} after=${keptAfter}`);

  const noSwitch = (text) => !/switch|unlock/i.test(text);

  /* Software update is the firmware's own update — tc-ota through ota.check / ota.install / ota.auto — and no side
   * switch is anywhere in it: what gets flashed is whatever the release key signed. The package-list flow it replaced
   * (update.check / update.install) must never be posted again; dev.opsPosted holds every op the PWA posts. */
  const nowS = () => Math.floor(Date.now() / 1000);
  const otaState = (over = {}) => ({ auto: true, supported: true, unit: 'A', channel: 'stable', busy: null,
    current: { version: '1.0.0', build_id: 202612190956, openwrt: '25.12.6', commit: '772a85d' },
    available: null, last_check: 0, outcome: null, problem: null, ...over });
  const OFFER = { build_id: 202612191923, version: '1.0.0', notes: 'Stable OTA build 202612191923 — generic public channel image', size: 11206931 };
  const withOffer = (over = {}) => ({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', admin: { unlocked: false, seconds_left: 0 }, ...over,
    ota: otaState({ available: OFFER, last_check: nowS() - 1800, outcome: 'update-available', ...(over.ota || {}) }) });
  const noPackagePost = () => !dev.opsPosted.some((o) => o.startsWith('update.'));
  const rowIs = (text) => chrome.waitFor(`document.querySelector('#update-state').textContent === ${JSON.stringify(text)}`, 3000);
  const openUpdate = async () => { await chrome.ev(`document.querySelector('#row-update').click()`); };
  const updSheetText = () => chrome.ev(`document.querySelector('#sheet').innerText`);

  // the phone these run on: American English, Mountain time — a release is named by its version and the date it
  // was built, in the phone's own time zone (a build stamp is UTC, the channel's clock)
  await chrome.send('Emulation.setLocaleOverride', { locale: 'en-US' });
  await chrome.send('Emulation.setTimezoneOverride', { timezoneId: 'America/Denver' });
  resetDev(withOffer());
  dev.adminGranted = false;
  await chrome.goto('/travelcat/#settings');
  ck('an offer: the row says Update available', await rowIs('Update available'));
  ck('…and the Home banner does too', await chrome.ev(`(() => { const b = document.querySelector('#update-banner'); return !b.hidden && document.querySelector('#update-banner-title').textContent === 'Update available' && document.querySelector('#update-banner-sub').textContent === 'Tap to update — takes a few minutes'; })()`));
  await openUpdate();
  const ready = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Update ready'`, 2000);
  const readyText = await updSheetText();
  ck('Update ready names the release by its version and when it was built — the one on offer and the one this cat runs, in the phone\'s time zone — with no switch and no package rows in sight', ready && /Travel Cat 1\.0\.0 · Dec 19, 2026, 12:23 PM is ready/.test(readyText) && /This one is on Travel Cat 1\.0\.0 · Dec 19, 2026, 2:56 AM\./.test(readyText) && !/\d{4}-\d{2}-\d{2} \d{2}:\d{2}/.test(readyText) && /Update now/.test(readyText) && noSwitch(readyText) && !/package|OpenWrt/i.test(readyText), JSON.stringify(readyText));
  ck('…it asks the channel nothing while an offer is already waiting', dev.otaCheckPosts === 0 && noPackagePost(), JSON.stringify(dev.opsPosted));
  ck('…and the automatic-updates control is there, on', await chrome.ev(`document.querySelector('#update-auto-toggle').getAttribute('aria-checked') === 'true' && document.querySelector('#update-auto-toggle').innerText.includes('On — Travel Cat updates itself each night')`));
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  const starting = await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Starting the update…'`, 2000, 20);
  const startText = await updSheetText();
  ck('Update now starts the update at once: one ota.install, no admin.request, no package op, no switch to flip', starting && dev.otaInstallPosts === 1 && dev.adminRequests === 0 && noPackagePost() && noSwitch(startText), JSON.stringify({ starting, posts: dev.opsPosted, adminRequests: dev.adminRequests, text: startText }));
  ck('…and shows Updating Travel Cat once the updater is at work', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Updating Travel Cat…' && document.querySelector('#sheet-body').innerText.includes('Keep Travel Cat plugged in')`, 7000, 100) && dev.state.ota.busy === 'installing', JSON.stringify({ posts: dev.opsPosted, busy: dev.state.ota.busy }));
  ck('…the row and the banner follow', await chrome.ev(`document.querySelector('#update-state').textContent === 'Updating…' && !document.querySelector('#update-banner').hidden && document.querySelector('#update-banner-title').textContent === 'Updating Travel Cat…'`));
  ck('…and when the cat is back: All done, still with no switch ever asked for', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'All done!' && document.querySelector('#sheet-actions .btn-primary').textContent === 'Done'`, 7000, 100) && dev.adminRequests === 0);

  resetDev(withOffer());
  dev.adminGranted = false;
  await chrome.goto('/travelcat/#settings');
  await rowIs('Update available');
  await openUpdate();
  await chrome.waitFor(`document.querySelector('#sheet-actions .btn-primary').textContent === 'Update now'`, 2000);
  dev.otaInstallError = 1;
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  const failed = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('Couldn’t start the update') && document.querySelector('#sheet-title').textContent === 'Update ready' && document.querySelector('#sheet-actions .btn-primary').textContent === 'Update now'`, 6000, 100);
  const failText = await updSheetText();
  ck('ota.install failing shows a plain error and Update now again — never the switch', failed && dev.otaInstallPosts === 1 && dev.adminRequests === 0 && noPackagePost() && noSwitch(failText), JSON.stringify({ posts: dev.opsPosted, adminRequests: dev.adminRequests, text: failText }));

  resetDev(withOffer());
  dev.adminGranted = false;
  dev.otaEngineDrops = true;
  await chrome.goto('/travelcat/#settings');
  await rowIs('Update available');
  await openUpdate();
  await chrome.waitFor(`document.querySelector('#sheet-actions .btn-primary').textContent === 'Update now'`, 2000);
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  const notStarted = await chrome.waitFor(`!document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('The update didn’t start') && document.querySelector('#sheet-title').textContent === 'Update ready' && document.querySelector('#sheet-actions .btn-primary').textContent === 'Update now'`, 25000, 200);
  const notStartedText = await updSheetText();
  dev.otaEngineDrops = false;
  ck('queued, and the updater never takes it: that is said out loud (20 s), with Update now to try again — never silence, never the switch', notStarted && dev.otaInstallPosts === 1 && dev.adminRequests === 0 && noSwitch(notStartedText), JSON.stringify({ posts: dev.opsPosted, adminRequests: dev.adminRequests, text: notStartedText }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', admin: { unlocked: false, seconds_left: 0 }, ota: otaState({ last_check: nowS() - 1800, outcome: 'up-to-date' }) });
  dev.adminGranted = false;
  await chrome.goto('/travelcat/#settings');
  ck('up to date: the row says so, and when it last looked', await rowIs('Up to date · checked 30 min ago'), await chrome.ev(`document.querySelector('#update-state').textContent`));
  ck('…with no banner', await chrome.ev(`document.querySelector('#update-banner').hidden`));
  await openUpdate();
  ck('opening the sheet asks the channel itself when the last look is stale: one ota.check, no install', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Checking for updates…'`, 2000) && dev.otaCheckPosts === 1 && dev.otaInstallPosts === 0 && noPackagePost(), JSON.stringify(dev.opsPosted));
  ck('…then says up to date, by its version, checked just now', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Travel Cat is up to date' && document.querySelector('#sheet-body').innerText.includes('Checked just now.') && document.querySelector('#sheet-body').innerText.includes('Travel Cat 1.0.0 · Dec 19, 2026, 2:56 AM')`, 5000, 100) && dev.adminRequests === 0, await updSheetText());
  await chrome.ev(`document.querySelector('#update-auto-toggle').click()`);
  ck('the automatic-updates control posts ota.auto and reads Off', await chrome.waitFor(`document.querySelector('#update-auto-toggle').getAttribute('aria-checked') === 'false' && document.querySelector('#update-auto-toggle').innerText.includes('Off — updates only when you tap Update now')`, 4000, 100) && dev.otaAutoPosts === 1 && dev.state.ota.auto === false, JSON.stringify({ posts: dev.otaAutoPosts, auto: dev.state.ota.auto, body: await chrome.ev(`document.querySelector('#update-auto-toggle').innerText`) }));
  await chrome.ev(`document.querySelector('#update-auto-toggle').click()`);
  ck('…and back on', await chrome.waitFor(`document.querySelector('#update-auto-toggle').getAttribute('aria-checked') === 'true'`, 4000, 100) && dev.otaAutoPosts === 2 && dev.state.ota.auto === true);

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', ota: otaState({ last_check: nowS(), outcome: 'failed', problem: 'The update channel did not pass its security check. Nothing was changed.' }) });
  await chrome.goto('/travelcat/#settings');
  ck('a failed check: the row says Needs attention', await rowIs('Needs attention'));
  await openUpdate();
  const problemSheet = await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Software update needs attention' && document.querySelector('#sheet-body').innerText.includes('The update channel did not pass its security check. Nothing was changed.')`, 2000);
  ck('…and the sheet shows the updater’s own sentence, as it is, with no switch', problemSheet && noSwitch(await updSheetText()) && dev.otaCheckPosts === 0, await updSheetText());

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', ota: otaState({ last_check: nowS(), outcome: 'unreachable' }) });
  await chrome.goto('/travelcat/#settings');
  ck('no channel: the row says Couldn’t check', await rowIs('Couldn’t check'));
  await openUpdate();
  ck('…and the sheet says the update server can’t be reached, with Try again', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Software update' && document.querySelector('#sheet-body').innerText.includes('can’t reach the update server') && document.querySelector('#sheet-actions .btn-primary').textContent === 'Try again'`, 2000), await updSheetText());

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', ota: otaState({ supported: false, last_check: nowS() }) });
  await chrome.goto('/travelcat/#settings');
  ck('a cat with no identity: the row still offers a look', await rowIs('Check for updates'));
  await openUpdate();
  ck('…and the sheet says who to ask — nothing to tap that could fail later', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Software update' && document.querySelector('#sheet-body').innerText.includes('This Travel Cat can’t update itself. Ask the person who gave you Travel Cat to update it for you.')`, 2000) && dev.otaCheckPosts === 0 && dev.otaInstallPosts === 0 && await chrome.ev(`[...document.querySelectorAll('#sheet-actions .btn')].map((b) => b.textContent).join()`) === 'Close', await updSheetText());
  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', support: 'Aunt Robin (call or text 555-0100)', ota: otaState({ supported: false, last_check: nowS() }) });
  await chrome.goto('/travelcat/#settings'); await openUpdate();
  ck('…with a support contact in the identity, that sentence names the person and how to reach them', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-body').innerText.includes('Ask Aunt Robin (call or text 555-0100) to update it for you.')`, 2000), await updSheetText());

  /* Software update is every tier's: it once sat in the Basic-only group, so the default tier had no
   * way to update at all. At the default tier the row is on the screen and taps, at either phone width. */
  for (const [phone, w, h] of [['iPhone', 390, 664], ['Android', 412, 915]]) {
    await chrome.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 2, mobile: true });
    resetDev(withOffer({ tier: 'simple' }));
    await chrome.goto('/travelcat/#settings');
    await rowIs('Update available');
    await chrome.ev(`document.querySelector('#row-update').scrollIntoView({ block: 'center' })`); await sleep(150);
    const own = JSON.parse(await chrome.ev(`(() => {
      const row = document.querySelector('#row-update'), r = row.getBoundingClientRect(), at = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
      return JSON.stringify({ shown: row.offsetParent !== null && r.height >= 44 && r.left >= 0 && r.right <= window.innerWidth + 1 && !!at && (at === row || row.contains(at)),
        value: document.querySelector('#update-state').textContent, rows: document.querySelectorAll('#row-update').length,
        light: document.querySelector('#row-led').offsetParent !== null, sw: document.documentElement.scrollWidth, iw: window.innerWidth }); })()`));
    ck(`default tier, ${w}px ${phone}: the Software update row is on screen (Update available) with nothing over it and no overflow, while the status light stays Basic's`,
      own.shown && own.value === 'Update available' && own.rows === 1 && own.light === false && own.sw <= own.iw + 1, JSON.stringify(own));
    await chrome.tap('#row-update');
    ck(`default tier, ${w}px ${phone}: one tap opens Update ready`, await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Update ready'`, 2500));
  }
  resetDev(withOffer());
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await chrome.goto('/travelcat/#settings');
  ck('Basic still has the row, once, with the status light above it', await chrome.waitFor(`document.querySelector('#row-led').offsetParent !== null && document.querySelectorAll('#row-update').length === 1`, 3000)
    && await chrome.ev(`!!(document.querySelector('#row-led').compareDocumentPosition(document.querySelector('#row-update')) & Node.DOCUMENT_POSITION_FOLLOWING)`));

  /* A rollback is the system working — the cat is well again, on its previous version — and must read that way:
   * not "Needs attention", which was a fault under another name. */
  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'simple', ota: otaState({ last_check: nowS(), outcome: 'rolled-back',
    problem: 'Travel Cat went back to its previous version because the update did not work well here. Everything is working as before — there is nothing for you to do.' }) });
  await chrome.goto('/travelcat/#settings');
  ck('a rolled-back cat: the row says what happened, not "Needs attention"', await rowIs('Went back to the previous version'), await chrome.ev(`document.querySelector('#update-state').textContent`));
  await openUpdate();
  ck('…and the sheet is headed as the system working — undone, nothing to do — over the updater\'s own calm sentence, with nothing to tap but Check again', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Update was undone — nothing to do' && document.querySelector('#sheet-body').innerText.includes('there is nothing for you to do')`, 2000) && !/attention/i.test(await updSheetText()) && dev.otaCheckPosts === 0 && dev.otaInstallPosts === 0, await updSheetText());
  // the same release on a phone set elsewhere: the build time moves with the phone, as any time shown to a person does
  await chrome.send('Emulation.setTimezoneOverride', { timezoneId: 'Pacific/Auckland' });
  resetDev(withOffer()); await chrome.goto('/travelcat/#settings'); await rowIs('Update available'); await openUpdate();
  ck('…on a phone set to Auckland the same release was built on Dec 20, 8:23 AM — the phone\'s time zone, never a raw UTC stamp', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-body').innerText.includes('Travel Cat 1.0.0 · Dec 20, 2026, 8:23 AM is ready')`, 2500), await updSheetText());
  await chrome.send('Emulation.setTimezoneOverride', { timezoneId: '' });
  await chrome.send('Emulation.setLocaleOverride', { locale: '' });

  /* ===== K: extra storage — none, offer, admin-gated destructive format, busy, reboot ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: storageState() });
  await chrome.goto('/travelcat/#settings');
  ck('storage none: quiet row in Settings, no Home chip', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage' && document.querySelector('#storage-sub').textContent === 'No USB stick plugged in' && document.querySelector('#row-storage').dataset.tone === 'none' && document.querySelector('#storage-banner').hidden`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  ck('storage none: info sheet explains USB port and no automatic formatting', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Extra storage' && document.querySelector('#sheet-body').innerText.includes('No USB stick plugged in') && document.querySelector('#sheet-body').innerText.includes('only USB port') && document.querySelector('#sheet-body').innerText.includes('Nothing happens automatically')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#storage-close').click()`);
  ck('storage none: nothing posted automatically', dev.storageEnablePosts === 0 && await chrome.ev(`document.querySelector('#sheet-backdrop').hidden`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { state: 'offer' } }) });
  await chrome.goto('/travelcat/#settings');
  ck('storage offer: row shows model, size and Add features copy', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Add features with this USB stick' && document.querySelector('#storage-sub').textContent === 'PNY USB 3.0 FD · 64 GB' && document.querySelector('#storage-banner').hidden`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));
  await sleep(450);
  ck('storage offer: detection alone never formats', dev.storageEnablePosts === 0);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  ck('storage offer: confirm sheet has exact stick, destructive warning and Erase & enable', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add features with this USB stick' && document.querySelector('#storage-stick-line').textContent === 'PNY USB 3.0 FD · 64 GB' && document.querySelector('#sheet-body').innerText.includes('Everything on this stick will be erased') && document.querySelector('#sheet-body').innerText.includes('only USB port') && document.querySelector('#sheet-body').innerText.includes('Nothing happens automatically') && document.querySelector('#storage-erase-confirm').textContent === 'Erase & enable' && document.querySelector('#storage-cancel').textContent === 'Cancel'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('storage confirm');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  dev.adminGranted = false;
  await chrome.ev(`document.querySelector('#storage-erase-confirm').click()`);
  ck('storage enable requires admin: waits for side switch before posting', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'One quick switch' && document.querySelector('#sheet-body').innerText.includes('Flip the switch on the side of Travel Cat') && document.querySelector('#storage-admin-wait').textContent.includes('Waiting for the side switch') && !!document.querySelector('#storage-admin-cancel')`, 2500) && dev.storageEnablePosts === 0, JSON.stringify({ posts: dev.storageEnablePosts }));
  await chrome.ev(`document.querySelector('#storage-admin-cancel').click()`);
  await sleep(250);
  ck('storage enable cancel: closes sheet, posts nothing, no format', dev.storageEnablePosts === 0 && await chrome.ev(`document.querySelector('#sheet-backdrop').hidden`));
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-erase-confirm')`, 2000);
  await chrome.ev(`document.querySelector('#storage-erase-confirm').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'One quick switch'`, 2500);
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('storage enable posts device/size/confirm after side-switch grant', await chrome.waitFor(`!!document.querySelector('#storage-busy') && document.querySelector('#sheet-title').textContent === 'Setting up your USB stick' && document.querySelector('#sheet-body').innerText.includes('Setting up your USB stick') && document.querySelector('#sheet-body').innerText.includes('keep the stick plugged in')`, 5000) && dev.storageEnablePosts === 1 && dev.lastStorageEnable.device === 'sda' && dev.lastStorageEnable.size === 64000000000 && dev.lastStorageEnable.confirm === 'erase', JSON.stringify({ posts: dev.storageEnablePosts, body: dev.lastStorageEnable }));
  ck('storage formatting: busy progress in detail sheet (aria-busy, spinner, no cancel)', await chrome.ev(`document.querySelector('#storage-sheet-body').getAttribute('aria-busy') === 'true' && document.querySelector('#storage-busy').textContent.includes('Setting up your USB stick') && !document.querySelector('#storage-erase-confirm')`));
  ck('storage formatting → reboot_required: Restart Travel Cat offered', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Restart to turn on extras' && document.querySelector('#sheet-body').innerText.includes('Travel Cat will restart to finish') && document.querySelector('#storage-restart').textContent === 'Restart Travel Cat'`, 5000), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  ck('storage reboot_required: settings row and home chip prompt restart', await chrome.ev(`document.querySelector('#storage-label').textContent === 'Restart to turn on extras' && !document.querySelector('#storage-banner').hidden && document.querySelector('#storage-banner-title').textContent === 'Restart to turn on extras'`), await chrome.ev(`document.querySelector('#storage-banner').innerText`));
  await chrome.ev(`document.querySelector('#storage-restart').click()`);
  // the reboot POST is async and the box can be busy: wait on the post within a budget, never
  // count it at one instant (a loaded box once turned this into a false red)
  for (let i = 0; i < 40 && dev.rebootPosts < 1; i++) await sleep(100);
  ck('storage restart uses existing reboot op and returns home', await chrome.waitFor(`location.hash === '#home' && document.querySelector('#status-title').textContent === 'Back in a moment' && document.querySelector('#pill-text').textContent === 'Restarting…'`, 4000) && dev.rebootPosts === 1, JSON.stringify({ posts: dev.rebootPosts }));

  // The engine drops a queued format without a word when the switch goes back before it looks: the
  // sheet must not spin for a while and quietly turn back into an offer.
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { state: 'offer' } }) });
  dev.engineDrops = true;
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Add features with this USB stick'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-erase-confirm')`, 2000);
  dev.adminGranted = true;
  await chrome.ev(`document.querySelector('#storage-erase-confirm').click()`);
  ck('a format the engine never takes: the sheet holds “Setting up your USB stick…” while the engine has its time', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Setting up your USB stick' && !!document.querySelector('#storage-busy')`, 4000, 100) && dev.storageEnablePosts === 1, JSON.stringify({ posts: dev.storageEnablePosts }));
  ck('…then says Travel Cat didn’t start, with Erase & enable there to try again', await chrome.waitFor(`!document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('Travel Cat didn’t start') && !!document.querySelector('#storage-erase-confirm') && document.querySelector('#sheet-title').textContent === 'Add features with this USB stick'`, 17000, 200) && dev.storageEnablePosts === 1, JSON.stringify({ posts: dev.storageEnablePosts, error: await chrome.ev(`document.querySelector('#sheet-error').textContent`) }));

  /* ===== L: missing / active / stop / error storage states ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: false, model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { configured: true, active: false, state: 'missing' } }) });
  await chrome.goto('/travelcat/#home');
  ck('storage missing: amber Home chip explains disconnected extras', await chrome.waitFor(`!document.querySelector('#storage-banner').hidden && document.querySelector('#storage-banner-title').textContent.includes('USB stick disconnected') && document.querySelector('#storage-banner-sub').textContent.includes('Plug it back in and restart Travel Cat')`, 3000), await chrome.ev(`document.querySelector('#storage-banner').innerText`));
  await chrome.ev(`document.querySelector('#storage-banner').click()`);
  ck('storage missing: sheet says router still works and offers Restart Travel Cat', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'USB stick disconnected' && document.querySelector('#sheet-body').innerText.includes('USB stick disconnected — extras are off') && document.querySelector('#sheet-body').innerText.includes('Plug it back in and restart Travel Cat') && document.querySelector('#sheet-body').innerText.includes('still works normally') && document.querySelector('#storage-restart').textContent === 'Restart Travel Cat'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#storage-close').click()`);
  await chrome.goto('/travelcat/#settings');
  ck('storage missing: settings row is amber with plain copy', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'USB stick disconnected' && document.querySelector('#storage-sub').textContent.includes('plug it back in') && document.querySelector('#row-storage').dataset.tone === 'warn'`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { configured: true, active: false, state: 'reboot_required' } }) });
  await chrome.goto('/travelcat/#settings');
  ck('storage reboot_required (stick inserted after boot): row says Restart to turn on extras', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Restart to turn on extras' && !document.querySelector('#storage-banner').hidden && document.querySelector('#storage-banner-sub').textContent.includes('Restart Travel Cat')`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: activeStorage() });
  await chrome.goto('/travelcat/#settings');
  ck('storage active: row shows active + free space and Home chip is quiet', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active' && document.querySelector('#storage-sub').textContent === 'PNY USB 3.0 FD · 63.9 GB free' && document.querySelector('#row-storage').dataset.tone === 'on' && document.querySelector('#storage-banner').hidden`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  ck('storage active: sheet lists free space, port note, honest experimental Tailscale, restart/stop', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Extra storage' && document.querySelector('#storage-active-line').textContent === 'Extra storage active · 63.9 GB free' && document.querySelector('#sheet-body').innerText.includes('only USB port') && document.querySelector('#storage-tailscale').innerText.includes('Experimental') && document.querySelector('#storage-tailscale-caveat').textContent.includes('Needs internet (downloads 10 MB)') && document.querySelector('#storage-tailscale-caveat').textContent.includes('This uses a lot of Travel Cat’s memory and may make it slow') && !!document.querySelector('#storage-add-tailscale') && !!document.querySelector('#storage-restart-sheet') && !!document.querySelector('#storage-stop') && !/AdGuard Home|Pi-hole/i.test(document.querySelector('#sheet-body').innerText)`, 3000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sleep(320);
  const activeFit = JSON.parse(await chrome.ev(`(() => { const s = document.querySelector('#sheet'); s.scrollTop = 0; const title = document.querySelector('#sheet-title').getBoundingClientRect(); const sr = s.getBoundingClientRect(); s.scrollTop = s.scrollHeight; const stop = document.querySelector('#storage-stop').getBoundingClientRect(); const close = document.querySelector('#storage-close').getBoundingClientRect(); const small = [...document.querySelectorAll('#sheet button, #sheet a.btn')].filter((e) => e.offsetParent !== null).map((e) => { const r = e.getBoundingClientRect(); return [e.id || e.textContent.trim().slice(0, 12), Math.round(r.width), Math.round(r.height)]; }).filter((x) => x[2] < 44); return JSON.stringify({ sw: document.documentElement.scrollWidth, iw: window.innerWidth, ssw: s.scrollWidth, scw: s.clientWidth, titleTop: Math.round(title.top), stopBottom: Math.round(stop.bottom), closeBottom: Math.round(close.bottom), sheetBottom: Math.round(sr.bottom), vh: window.innerHeight, small }); })()`));
  ck('storage active sheet fits 320x300: title/actions reachable, no overflow, 44px targets', activeFit.sw <= activeFit.iw + 1 && activeFit.ssw <= activeFit.scw + 1 && activeFit.titleTop >= 0 && activeFit.stopBottom <= activeFit.sheetBottom + 1 && activeFit.closeBottom <= activeFit.sheetBottom + 1 && activeFit.sheetBottom <= activeFit.vh + 1 && activeFit.small.length === 0, JSON.stringify(activeFit));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await chrome.ev(`document.querySelector('#storage-stop').click()`);
  ck('storage stop confirm explains nothing is erased', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Stop using this stick?' && document.querySelector('#sheet-body').innerText.includes('Nothing on the USB stick is erased') && document.querySelector('#sheet-body').innerText.includes('Tailscale') && document.querySelector('#storage-disable-btn').textContent === 'Stop using this stick'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  dev.storageDisableError = 'That stick is busy — wait a moment and try again.';
  await chrome.ev(`document.querySelector('#storage-disable-btn').click()`);
  ck('storage stop failure shows plain error in sheet and allows retry', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('busy') && !document.querySelector('#storage-disable-btn').disabled`, 4000), await chrome.ev(`document.querySelector('#sheet-error').textContent`));
  dev.storageDisableError = '';
  await chrome.ev(`document.querySelector('#storage-disable-btn').click()`);
  ck('storage stop posts storage.disable and shows restart-to-finish pending disable', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#storage-label').textContent === 'Restart to finish stopping extras' && document.querySelector('#storage-banner-title').textContent === 'Restart to finish stopping extras'`, 5000) && dev.storageDisablePosts === 2, JSON.stringify({ posts: dev.storageDisablePosts, row: await chrome.ev(`document.querySelector('#storage-label').textContent`) }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { configured: false, active: false, state: 'error', error: 'mkfs failed: format failed' } }) });
  await chrome.goto('/travelcat/#settings');
  ck('storage error: settings row and Home chip show plain message', await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage needs attention' && document.querySelector('#storage-sub').textContent === 'That stick could not be formatted — try another USB stick.' && document.querySelector('#row-storage').dataset.tone === 'error' && !document.querySelector('#storage-banner').hidden && document.querySelector('#storage-banner-sub').textContent.includes('could not be formatted')`, 3000), await chrome.ev(`document.querySelector('#row-storage').innerText`));
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  ck('storage error: sheet shows plain alert message and offers erase & try again', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Extra storage needs attention' && document.querySelector('#storage-error-text').textContent === 'That stick could not be formatted — try another USB stick.' && document.querySelector('#storage-error-text').getAttribute('role') === 'alert' && document.querySelector('#storage-retry-enable').textContent === 'Erase & try again'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#storage-close').click()`);

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { state: 'offer' } }) });
  dev.adminGranted = true; dev.storageDelayMs = 250; dev.storageEnableError = 'mkfs failed: exit code 1';
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Add features with this USB stick'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-erase-confirm')`, 2000);
  await chrome.ev(`document.querySelector('#storage-erase-confirm').click()`);
  ck('storage format failure after POST lands on plain error sheet with retry', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage needs attention' && document.querySelector('#storage-error-text').textContent === 'That stick could not be formatted — try another USB stick.' && !!document.querySelector('#storage-retry-enable')`, 5000) && dev.storageEnablePosts === 1, JSON.stringify({ posts: dev.storageEnablePosts, title: await chrome.ev(`document.querySelector('#sheet-title').textContent`) }));
  await chrome.ev(`document.querySelector('#storage-close').click()`);

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sdb', model: 'PNY USB 3.0 FD', size: 64000000000,
      extroot: { configured: true, active: true, state: 'active' }, degraded: true }) });
  await chrome.goto('/travelcat/#settings');
  ck('storage degraded: loud restart banner on every screen', await chrome.waitFor(`!document.querySelector('#degraded-banner').hidden && document.querySelector('#degraded-banner').getAttribute('role') === 'alert' && document.querySelector('#degraded-banner-title').textContent === 'Travel Cat needs a restart' && document.querySelector('#degraded-banner-sub').textContent.includes('USB storage was removed') && document.querySelector('#degraded-restart').textContent === 'Restart Travel Cat' && document.querySelector('#storage-label').textContent === 'Travel Cat needs a restart' && document.querySelector('#row-storage').dataset.tone === 'error'`, 3000), await chrome.ev(`document.querySelector('#degraded-banner').innerText`));
  await chrome.ev(`document.querySelector('#degraded-restart').click()`);
  for (let i = 0; i < 40 && dev.rebootPosts < 1; i++) await sleep(100);   // wait on the post, as above
  ck('storage degraded: restart button posts reboot', await chrome.waitFor(`location.hash === '#home'`, 3000) && dev.rebootPosts === 1, JSON.stringify({ posts: dev.rebootPosts }));
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: activeStorage() });
  await chrome.goto('/travelcat/#settings');
  ck('storage degraded: banner disappears once state reports healthy', await chrome.waitFor(`document.querySelector('#degraded-banner').hidden && document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000), await chrome.ev(`document.querySelector('#degraded-banner').hidden`));

  /* ===== M: Tailscale extra — ONLINE gate, install, sign-in URL, connect, disconnect, remove, errors ===== */
  resetDev({ walkthrough_done: true, state: 'OFFLINE', uplink_ssid: null, storage: activeStorage() });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-add-tailscale')`, 2000);
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  ck('Tailscale install sheet (offline): ONLINE gate, 10 MB and memory caveat', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add Tailscale' && document.querySelector('#sheet-body').innerText.includes('Needs internet (downloads 10 MB)') && document.querySelector('#sheet-body').innerText.includes('This uses a lot of Travel Cat’s memory and may make it slow') && document.querySelector('#tailscale-offline-note').textContent.includes('No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB)') && document.querySelector('#tailscale-install-btn').disabled && document.querySelector('#tailscale-install-btn').textContent === 'Connect to Wi-Fi first' && !!document.querySelector('#tailscale-goto-wifi')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  ck('Tailscale offline: cannot tap to install', dev.extrasInstallPosts === 0);
  await chrome.ev(`document.querySelector('#tailscale-cancel').click()`);
  dev.state.state = 'ONLINE'; dev.state.uplink_ssid = 'HomeNet';
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-add-tailscale')`, 2000);
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add Tailscale' && !document.querySelector('#tailscale-install-btn').disabled`, 2500);
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('Tailscale install');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('Tailscale install posts extras.install {name:tailscale} and shows busy progress in detail sheet', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage' && !!document.querySelector('#storage-tailscale-busy') && document.querySelector('#storage-tailscale-busy').textContent.includes('Adding Tailscale') && document.querySelector('#storage-tailscale-status').textContent === 'Adding…'`, 3000) && dev.extrasInstallPosts === 1 && dev.lastExtrasInstall.name === 'tailscale' && dev.state.storage.extroot.busy === 'install', JSON.stringify({ posts: dev.extrasInstallPosts, body: dev.lastExtrasInstall }));
  ck('Tailscale install returns sign-in URL + link with honest caveat', await chrome.waitFor(`!!document.querySelector('#storage-auth-url') && document.querySelector('#storage-auth-url').textContent === 'https://login.tailscale.com/a/sim-login' && !!document.querySelector('#storage-auth-link') && document.querySelector('#storage-auth-link').getAttribute('href') === 'https://login.tailscale.com/a/sim-login' && document.querySelector('#storage-tailscale-status').textContent === 'Needs sign-in' && document.querySelector('#storage-tailscale-caveat').textContent.includes('may make it slow')`, 6000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  const tinyQr = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
  dev.state.storage.extras.tailscale.qr = tinyQr;
  ck('Tailscale sign-in QR renders when state carries an optional QR image', await chrome.waitFor(`!!document.querySelector('#storage-auth-qr') && document.querySelector('#storage-auth-qr').getAttribute('src').startsWith('data:image/png') && document.querySelector('#storage-auth-qr').getAttribute('alt') === 'Tailscale sign-in QR code'`, 4000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  delete dev.state.storage.extras.tailscale.qr;
  await chrome.ev(`document.querySelector('#storage-connect-tailscale').click()`);
  ck('Tailscale connect sheet restates ONLINE/memory caveats', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Connect Tailscale' && document.querySelector('#tailscale-install-btn').textContent === 'Connect Tailscale' && document.querySelector('#sheet-body').innerText.includes('Needs internet (downloads 10 MB)') && document.querySelector('#sheet-body').innerText.includes('memory')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('Tailscale connect posts extras.connect and shows connecting state', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage' && !!document.querySelector('#storage-tailscale-busy') && document.querySelector('#storage-tailscale-busy').textContent.includes('Connecting Tailscale')`, 3000) && dev.extrasConnectPosts === 1, JSON.stringify({ posts: dev.extrasConnectPosts }));
  ck('Tailscale connect returns a fresh sign-in link', await chrome.waitFor(`!!document.querySelector('#storage-auth-url') && document.querySelector('#storage-auth-url').textContent === 'https://login.tailscale.com/a/sim-login'`, 5000), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  dev.state.storage.extras.tailscale.connected = true;
  dev.state.storage.extras.tailscale.enabled = true;
  dev.state.storage.extras.tailscale.state = 'connected';
  dev.state.storage.extras.tailscale.auth_url = null;
  ck('Tailscale connected state shows connected + Disconnect + Remove', await chrome.waitFor(`document.querySelector('#storage-tailscale-status').textContent === 'Connected' && document.querySelector('#storage-tailscale-state').textContent.includes('Tailscale is connected') && !!document.querySelector('#storage-disconnect-tailscale') && !!document.querySelector('#storage-remove-tailscale') && !document.querySelector('#storage-connect-tailscale')`, 4000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  await chrome.ev(`document.querySelector('#storage-disconnect-tailscale').click()`);
  ck('Disconnect Tailscale posts extras.disconnect and returns to Connected/Remove controls as added', await chrome.waitFor(`document.querySelector('#storage-tailscale-status').textContent === 'Added' && !!document.querySelector('#storage-connect-tailscale') && !!document.querySelector('#storage-remove-tailscale')`, 5000) && dev.extrasDisconnectPosts === 1, JSON.stringify({ disc: dev.extrasDisconnectPosts, status: await chrome.ev(`document.querySelector('#storage-tailscale-status').textContent`) }));
  await chrome.ev(`document.querySelector('#storage-remove-tailscale').click()`);
  ck('Remove Tailscale opens explicit confirm (nothing posts automatically)', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Remove Tailscale?' && document.querySelector('#sheet-body').innerText.includes('turned off and removed from the USB stick') && !!document.querySelector('#tailscale-remove-btn')`, 2500) && dev.extrasRemovePosts === 0, await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('Tailscale remove confirm');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await chrome.ev(`document.querySelector('#tailscale-remove-cancel').click()`);
  ck('Tailscale remove cancel closes without posting', await chrome.ev(`document.querySelector('#sheet-backdrop').hidden`) && dev.extrasRemovePosts === 0);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-remove-tailscale')`, 2500);
  await chrome.ev(`document.querySelector('#storage-remove-tailscale').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Remove Tailscale?'`, 2000);
  await chrome.ev(`document.querySelector('#tailscale-remove-btn').click()`);
  ck('Remove Tailscale posts extras.remove and restores Not added', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage' && document.querySelector('#storage-tailscale-status').textContent === 'Not added' && !!document.querySelector('#storage-add-tailscale') && !document.querySelector('#storage-remove-tailscale')`, 5000) && dev.extrasRemovePosts === 1 && dev.lastExtrasRemove.name === 'tailscale' && dev.state.storage.extras.tailscale.installed === false, JSON.stringify({ rem: dev.extrasRemovePosts, status: await chrome.ev(`document.querySelector('#storage-tailscale-status').textContent`) }));
  dev.extrasInstallError = 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB)';
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add Tailscale' && !document.querySelector('#tailscale-install-btn').disabled`, 2500);
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('Tailscale install engine error surfaces in plain words in the card and allows retry', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage' && !!document.querySelector('#storage-tailscale-error') && document.querySelector('#storage-tailscale-error').textContent === 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' && document.querySelector('#storage-tailscale-status').textContent === 'Didn’t work' && !document.querySelector('#storage-add-tailscale').disabled`, 7000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  dev.extrasInstallError = '';
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add Tailscale'`, 2000);
  dev.state.state = 'OFFLINE';
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('Tailscale server refusal (went offline) shows plain error in sheet and keeps retry enabled', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent === 'No internet — connect Travel Cat to Wi-Fi first to download Tailscale (10 MB).' && !document.querySelector('#tailscale-install-btn').disabled`, 4000), await chrome.ev(`document.querySelector('#sheet-error').textContent`));
  await chrome.ev(`document.querySelector('#tailscale-cancel').click()`);

  /* ===== N: Tailscale vs WireGuard mutual exclusion both directions ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: activeStorage(),
    vpn: { connected: true, busy: false, error: null, active: 'home', state: 'connected', failed_id: null,
      action: { id: null, type: null, status: 'idle', profile_id: null, error: null },
      profiles: [{ id: 'home', provider: 'wireguard', name: 'Home', active: true, connected: true, endpoint: 'vpn.example.net:51820', country: null }] } });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-add-tailscale')`, 2000);
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  ck('Tailscale install with active VPN warns they are mutually exclusive', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#tailscale-vpn-warn') && document.querySelector('#tailscale-vpn-warn').textContent.includes('Home VPN is on') && document.querySelector('#tailscale-vpn-warn').textContent.includes('can’t run at the same time') && document.querySelector('#tailscale-install-btn').textContent === 'Turn off VPN & add Tailscale'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('Confirming Tailscale install turns off WireGuard first, then installs Tailscale', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Extra storage' && document.querySelector('#storage-tailscale-status').textContent === 'Adding…'`, 4000) && dev.vpnDisconnectPosts === 1 && dev.extrasInstallPosts === 1 && dev.state.vpn.connected === false && dev.state.vpn.active === null, JSON.stringify({ disc: dev.vpnDisconnectPosts, inst: dev.extrasInstallPosts, vpn: dev.state.vpn }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: activeStorage({ installed: true, connected: true, enabled: true, state: 'connected', auth_url: null }),
    vpn: { connected: false, busy: false, error: null, active: null, state: 'off', failed_id: null,
      action: { id: null, type: null, status: 'idle', profile_id: null, error: null },
      profiles: [{ id: 'home', provider: 'wireguard', name: 'Home', active: false, connected: false, endpoint: 'vpn.example.net:51820', country: null }] } });
  await chrome.goto('/travelcat/#vpn');
  await chrome.waitFor(`document.querySelectorAll('#vpn-profiles .vpn-profile').length === 1`, 3000);
  await chrome.ev(`document.querySelector('#vpn-profiles .vpn-actions button[aria-label="Connect Home"]').click()`);
  ck('VPN connect while Tailscale is on asks to turn off Tailscale first', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Turn off Tailscale first?' && document.querySelector('#sheet-body').innerText.includes('Tailscale and a VPN can’t run at the same time') && document.querySelector('#sheet-body').innerText.includes('Home') && document.querySelector('#vpn-conflict-btn').textContent === 'Turn off Tailscale & connect'`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#vpn-conflict-btn').click()`);
  ck('Confirming conflict removes Tailscale then connects the VPN', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#vpn-headline').textContent === 'VPN is on' && document.querySelector('#vpn-summary').textContent.includes('Connected via Home')`, 6000) && dev.extrasRemovePosts === 1 && dev.vpnConnectPosts === 1 && dev.state.vpn.connected === true && dev.state.storage.extras.tailscale.installed === false, JSON.stringify({ rem: dev.extrasRemovePosts, conn: dev.vpnConnectPosts, vpn: dev.state.vpn.connected, ts: dev.state.storage.extras.tailscale }));
  /* ===== O: real-engine contract states (install step separate from connect; error text) ===== */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: activeStorage() });
  dev.extrasInstallInstalledOnly = true;
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  await chrome.waitFor(`!!document.querySelector('#storage-add-tailscale')`, 2000);
  await chrome.ev(`document.querySelector('#storage-add-tailscale').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add Tailscale' && !document.querySelector('#tailscale-install-btn').disabled`, 2500);
  await chrome.ev(`document.querySelector('#tailscale-install-btn').click()`);
  ck('engine-style install (installed, no auth_url yet) shows Added + Connect Tailscale without a 15s spinner lock', await chrome.waitFor(`!!document.querySelector('#storage-connect-tailscale') && document.querySelector('#storage-tailscale-status').textContent === 'Added' && !document.querySelector('#storage-connect-tailscale').disabled && !document.querySelector('#storage-tailscale-busy')`, 4000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: activeStorage({ installed: true, connected: false, enabled: true, state: 'error', auth_url: null,
      error: 'Tailscale sign-in timed out — try again.' }) });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#storage-label').textContent === 'Extra storage active'`, 3000);
  await chrome.ev(`document.querySelector('#row-storage').click()`);
  ck('engine Tailscale timeout error maps to sign-in timeout (not install failure)', await chrome.waitFor(`!!document.querySelector('#storage-tailscale-error') && document.querySelector('#storage-tailscale-error').textContent === 'Tailscale sign-in timed out — try again.'`, 3000), await chrome.ev(`document.querySelector('#storage-tailscale').innerText`));
  /* ===== P: Travel Cat Library — setup, tabs, sheets, uploads, a11y/320px ===== */
  const libIndexFixture = {
    version: 1, generated_at: 1766000000, truncated: false,
    counts: { files: 13, photos: 5, songs: 3, videos: 2, other: 3 },
    entries: [
      { p: 'Photos/Beach/a.jpg', size: 120000, mtime: 1765990000, kind: 'image' },
      { p: 'Photos/Beach/b.heic', size: 900000, mtime: 1765990100, kind: 'image' },
      { p: 'Photos/Beach/Cover.jpg', size: 1000, mtime: 1765990200, kind: 'image' },
      { p: 'Music/Album One/Cover.jpg', size: 1000, mtime: 1765990000, kind: 'image' },
      { p: 'Music/Album One/01 First.mp3', size: 3000000, mtime: 1765990000, kind: 'audio' },
      { p: 'Music/Album One/02 Second.mp3', size: 3200000, mtime: 1765990100, kind: 'audio' },
      { p: 'Music/Album Two/01 Third.flac', size: 8000000, mtime: 1765990000, kind: 'audio' },
      { p: 'Videos/clip.mp4', size: 50000000, mtime: 1765990000, kind: 'video' },
      { p: 'Videos/old.mkv', size: 70000000, mtime: 1765990000, kind: 'video' },
      { p: 'Files/notes.txt', size: 500, mtime: 1765990000, kind: 'other' },
      { p: 'Files/report.pdf', size: 5000, mtime: 1765990000, kind: 'other' },
      { p: 'Backups/backup.zip', size: 9000, mtime: 1765990000, kind: 'other' },
      { p: 'Shared/incoming.jpg', size: 8000, mtime: 1765990000, kind: 'image' },
    ],
    playlists: { 'Road Trip': ['Music/Album One/01 First.mp3', 'Music/Album Two/01 Third.flac'] },
  };
  const libActiveStorage = (libOver = {}, extraOver = {}) => storageState({
    present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000,
    library: {
      mode: 'active', configured: true, mounted: true, password_set: true, dlna: true,
      total: 64000000000, used: 3000000000, free: 61000000000,
      files: 13, photos: 5, songs: 3, videos: 2, other: 3,
      scan: { state: 'idle', last: 1766000000 },
      services: { smb: true, dlna: true, webdav: true },
      ...libOver,
    },
    ...extraOver,
  });
  const shotDir = path.join(ROOT, 'build/sim-web/screens');
  fs.mkdirSync(shotDir, { recursive: true });
  const shot = async (name) => {
    try {
      const r = await chrome.send('Page.captureScreenshot', { format: 'png' });
      fs.writeFileSync(path.join(shotDir, name), Buffer.from(r.data, 'base64'));
    } catch {}
  };

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: storageState() });
  await chrome.goto('/travelcat/#home');
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#home');
  ck('Library none: Home row invites setup, no banner', await chrome.waitFor(`document.querySelector('#library-row-sub').textContent.includes('Add a USB stick') && document.querySelector('#library-row-value').textContent === 'Set up' && document.querySelector('#library-banner').hidden`, 3000), await chrome.ev(`document.querySelector('#row-library').innerText`));
  await chrome.ev(`document.querySelector('#row-library').click()`);
  ck('Library none sheet explains the USB port and never auto-formats', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Library' && document.querySelector('#sheet-body').innerText.includes('only USB port') && document.querySelector('#sheet-body').innerText.includes('never formats') && !!document.querySelector('#library-close')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#library-close').click()`);

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000, library: { mode: 'offer' } }) });
  dev.libIndex = structuredClone(libIndexFixture);
  await chrome.goto('/travelcat/#home');
  ck('Library offer: Home row names the stick and size', await chrome.waitFor(`document.querySelector('#library-row-sub').textContent.includes('PNY USB 3.0 FD') && document.querySelector('#library-row-value').textContent === 'Set up'`, 3000), await chrome.ev(`document.querySelector('#row-library').innerText`));
  await chrome.ev(`document.querySelector('#row-library').click()`);
  ck('Library offer sheet: erase warning, stick line, Layout A copy, Erase & set up', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Set up Travel Cat Library' && document.querySelector('#library-stick-line').textContent === 'PNY USB 3.0 FD · 64 GB' && document.querySelector('#sheet-body').innerText.includes('Everything on this stick will be erased') && document.querySelector('#sheet-body').innerText.includes('no restart') && !!document.querySelector('#library-erase-confirm')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('library setup confirm');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  dev.adminGranted = false;
  await chrome.ev(`document.querySelector('#library-erase-confirm').click()`);
  ck('Library enable waits for the physical side switch', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'One quick switch' && document.querySelector('#library-admin-wait').textContent.includes('Waiting for the side switch') && !!document.querySelector('#library-admin-cancel') && document.querySelector('#sheet-body').innerText.includes('Flip the switch')`, 2500) && dev.libraryEnablePosts === 0, JSON.stringify({ posts: dev.libraryEnablePosts }));
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('Library enable posts device/size/confirm after switch grant and shows formatting', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Setting up your Library' && !!document.querySelector('#library-busy') && document.querySelector('#sheet-body').innerText.includes('Keep the stick plugged in')`, 5000) && dev.libraryEnablePosts === 1 && dev.lastLibraryEnable.device === 'sda' && dev.lastLibraryEnable.size === 64000000000 && dev.lastLibraryEnable.confirm === 'erase', JSON.stringify({ posts: dev.libraryEnablePosts, body: dev.lastLibraryEnable }));
  await chrome.ev(`document.querySelector('#sheet-body') && 0`);
  ck('Library ready sheet shows the default family password once + Wi-Fi password prompt', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Your Library is ready' && document.querySelector('#library-default-password').textContent === 'tc-sim-4f2a-9b1c' && document.querySelector('#sheet-body').innerText.includes('shown only once') && !!document.querySelector('#library-wifi-prompt') && document.querySelector('#sheet-body').innerText.includes('Your Wi-Fi is open')`, 6000), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  ck('ready sheet stored family auth for uploads', await chrome.ev(`!!localStorage.getItem('tc-library-auth')`));
  await shot('library-ready.png');
  await chrome.ev(`document.querySelector('#library-open').click()`);
  ck('Library screen: storage card, 4 tabs, Photos grid from index', await chrome.waitFor(`location.hash === '#library' && !document.querySelector('#screen-library').hidden && document.querySelector('#library-card-free').textContent.includes('free of') && document.querySelectorAll('#lib-panel-photos .photo-cell').length === 5 && document.querySelector('#lib-tab-photos').getAttribute('aria-selected') === 'true'`, 5000), await chrome.ev(`document.querySelector('#screen-library').innerText.slice(0,300)`));
  ck('photo tiles use the lighttpd media plane and lazy loading', await chrome.ev(`(() => { const im = document.querySelector('#lib-panel-photos button[aria-label="Open photo a.jpg"] img'); return !!im && im.getAttribute('src').includes('Photos/Beach/a.jpg') && im.getAttribute('loading') === 'lazy'; })()`));
  await shot('library-photos.png');
  await chrome.ev(`document.querySelector('#lib-panel-photos button[aria-label="Open photo a.jpg"]').click()`);
  ck('photo viewer opens with full image + download + next', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'a.jpg' && !!document.querySelector('#lib-photo-img') && document.querySelector('#lib-photo-img').getAttribute('src').includes('Photos/Beach/a.jpg') && !!document.querySelector('#lib-photo-next')`, 2500), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  await chrome.ev(`document.querySelector('#lib-photo-next').click()`);
  ck('HEIC photo viewer explains HEIC on non-Apple browsers', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'b.heic' && !!document.querySelector('#lib-heic-note') && document.querySelector('#lib-heic-note').textContent.includes('HEIC photos open in Safari')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-photo-close').click()`);

  await chrome.ev(`document.querySelector('#lib-tab-music').click()`);
  ck('Music tab: folder albums with folder cover art + all songs + playlists', await chrome.waitFor(`document.querySelectorAll('#lib-panel-music .album-card').length === 2 && document.querySelectorAll('#lib-panel-music .track-row').length >= 4 && document.querySelector('#lib-panel-music').innerText.includes('Road Trip')`, 4000), await chrome.ev(`document.querySelector('#lib-panel-music').innerText.slice(0,300)`));
  ck('album cover art comes from Cover.jpg in the album folder', await chrome.ev(`(() => { const im = document.querySelector('#lib-panel-music .album-art img'); return !!im && im.getAttribute('src').includes('Music/Album%20One/Cover.jpg'); })()`));
  ck('each album card has Play all in folder and Queue folder actions', await chrome.ev(`(() => { const cards = [...document.querySelectorAll('#lib-panel-music .album-card')]; return cards.length === 2 && cards.every((c) => { const p = c.querySelector('.album-play-all'); const q = c.querySelector('.album-queue'); return p && p.textContent === 'Play all in folder' && q && q.textContent === 'Queue folder'; }); })()`), await chrome.ev(`document.querySelector('#lib-panel-music .album-shelf').innerText`));
  await chrome.ev(`document.querySelector('#lib-panel-music .album-queue[aria-label="Queue folder Album One"]').click()`);
  ck('Queue folder appends the album paused and persists queue+idx', await chrome.waitFor(`!document.querySelector('#mini-player').hidden && document.querySelector('#mp-title').textContent === '01 First' && document.querySelector('#mp-play').getAttribute('aria-label') === 'Play' && (() => { const p = JSON.parse(localStorage.getItem('tc-player') || 'null'); return p && p.queue.length === 2 && p.idx === 0; })()`, 2500) && await chrome.ev(`U.player.playing === false && U.player.queue.length === 2 && U.player.queue[0].p === 'Music/Album One/01 First.mp3'`), await chrome.ev(`localStorage.getItem('tc-player')`));
  await chrome.ev(`document.querySelector('#lib-panel-music .album-play-all[aria-label="Play all in folder Album Two"]').click()`);
  ck('Play all in folder replaces the queue with that folder and starts it', await chrome.waitFor(`document.querySelector('#mp-title').textContent === '01 Third' && document.querySelector('#mp-sub').textContent === 'Music/Album Two' && document.querySelector('#lib-audio').getAttribute('src').includes('Music/Album%20Two/01%20Third.flac') && (() => { const p = JSON.parse(localStorage.getItem('tc-player') || 'null'); return p && p.queue.length === 1 && p.idx === 0; })()`, 2500) && await chrome.ev(`U.player.playing === true && U.player.queue.length === 1`), await chrome.ev(`document.querySelector('#mini-player').innerText + ' / ' + localStorage.getItem('tc-player')`));
  await chrome.ev(`document.querySelector('#lib-panel-music .track-main').click()`);
  ck('song tap plays queue: mini-player appears with title/sub and audio src', await chrome.waitFor(`!document.querySelector('#mini-player').hidden && document.querySelector('#mp-title').textContent === '01 First' && document.querySelector('#mp-sub').textContent === 'Music/Album One' && document.querySelector('#lib-audio').getAttribute('src').includes('Music/Album%20One/01%20First.mp3')`, 2500), await chrome.ev(`document.querySelector('#mini-player').innerText + ' / ' + document.querySelector('#lib-audio').getAttribute('src')`));
  const msTitle = await chrome.ev(`(('mediaSession' in navigator) && navigator.mediaSession.metadata) ? navigator.mediaSession.metadata.title : ''`);
  ck('MediaSession metadata mirrors the current track', msTitle === '01 First', msTitle);
  await chrome.ev(`document.querySelector('#mp-open').click()`);
  ck('Now playing sheet shows track controls and playlist save', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Now playing' && document.querySelector('#lib-now-title').textContent === '01 First' && !!document.querySelector('#lib-playlist-name') && !!document.querySelector('#lib-playlist-save')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-playlist-name').value = 'Favorites'; document.querySelector('#lib-playlist-save').click()`);
  const plSaved = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 4000);
  ck('saving a playlist posts tracks JSON and refreshes the index', plSaved && dev.libraryPlaylistPosts === 1 && Array.isArray(dev.libIndex.playlists.Favorites) && dev.libIndex.playlists.Favorites.length === 3, JSON.stringify({ posts: dev.libraryPlaylistPosts, pl: dev.libIndex.playlists.Favorites }));
  await chrome.waitFor(`document.querySelector('#lib-panel-music').innerText.includes('Favorites')`, 3000);
  await chrome.ev(`document.querySelector('#mp-open').click()`);
  const plPickerReady = await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Now playing' && !!document.querySelector('#lib-now-playlist') && !!document.querySelector('#lib-now-playlist-load') && [...document.querySelectorAll('#lib-now-playlist option')].map((o) => o.value).includes('Road Trip') && [...document.querySelectorAll('#lib-now-playlist option')].map((o) => o.value).includes('Favorites')`, 3000);
  for (let i = 0; i < 20 && dev.libraryPlaylistListGets < 1; i++) await sleep(50);
  ck('Now playing sheet lists playlists from library.playlist.list', plPickerReady && dev.libraryPlaylistListGets >= 1, JSON.stringify({ gets: dev.libraryPlaylistListGets, options: await chrome.ev(`[...document.querySelectorAll('#lib-now-playlist option')].map((o) => o.value).join(',')`) }));
  await chrome.ev(`(() => { const s = document.querySelector('#lib-now-playlist'); s.value = 'Road Trip'; s.dispatchEvent(new Event('change', { bubbles: true })); document.querySelector('#lib-now-playlist-load').click(); })()`);
  ck('picking a playlist loads its tracks via library.playlist.load and plays them', await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#mp-title').textContent === '01 First' && (() => { const p = JSON.parse(localStorage.getItem('tc-player') || 'null'); return p && p.queue.length === 2 && p.idx === 0; })()`, 3000) && dev.libraryPlaylistLoadGets === 1 && dev.lastPlaylistLoadName === 'Road Trip' && await chrome.ev(`U.player.queue.length === 2 && U.player.queue[1].p === 'Music/Album Two/01 Third.flac'`), JSON.stringify({ gets: dev.libraryPlaylistLoadGets, name: dev.lastPlaylistLoadName, q: await chrome.ev(`U.player.queue.map((e) => e.p).join('|')`) }));
  await chrome.goto('/travelcat/#library/music');
  await chrome.waitFor(`!document.querySelector('#screen-library').hidden && document.querySelectorAll('#lib-panel-music .album-card').length === 2`, 4000);
  ck('mini-player queue+idx survives page reload and restores paused', await chrome.waitFor(`!document.querySelector('#mini-player').hidden && document.querySelector('#mp-title').textContent === '01 First' && document.querySelector('#mp-play').getAttribute('aria-label') === 'Play' && document.querySelector('#lib-audio').getAttribute('src').includes('Music/Album%20One/01%20First.mp3')`, 3000) && await chrome.ev(`U.player.playing === false && U.player.queue.length === 2 && U.player.idx === 0`), await chrome.ev(`document.querySelector('#mini-player').innerText + ' / ' + document.querySelector('#mp-play').getAttribute('aria-label')`));
  ck('music search filters the index', await chrome.ev(`(() => { const i = document.querySelector('#lib-music-search'); i.value = 'Third'; i.dispatchEvent(new Event('input', { bubbles: true })); return true; })()`) && await chrome.waitFor(`document.querySelectorAll('#lib-panel-music .track-main:not(.playlist-play)').length === 1 && document.querySelector('#lib-panel-music').innerText.includes('Third')`, 2500), await chrome.ev(`document.querySelector('#lib-panel-music').innerText.slice(0,200)`));
  await shot('library-music.png');

  await chrome.ev(`document.querySelector('#lib-tab-videos').click()`);
  await chrome.waitFor(`document.querySelectorAll('#lib-panel-videos .video-card').length === 2`, 2500);
  await chrome.ev(`[...document.querySelectorAll('#lib-panel-videos .video-card')].find((b) => b.innerText.includes('clip.mp4')).click()`);
  ck('supported video opens in the video player with src', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'clip.mp4' && !!document.querySelector('#lib-video-player') && document.querySelector('#lib-video-player').getAttribute('src').includes('Videos/clip.mp4')`, 2500), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  await chrome.ev(`document.querySelector('#lib-video-close').click()`);
  await chrome.ev(`[...document.querySelectorAll('#lib-panel-videos .video-card')].find((b) => b.innerText.includes('old.mkv')).click()`);
  ck('unsupported video shows calm message, download and VLC hint', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !!document.querySelector('#lib-video-unsupported') && document.querySelector('#lib-video-unsupported').textContent.includes('transcode') && document.querySelector('#sheet-body').innerText.includes('VLC') && !!document.querySelector('#sheet-body a.lib-download-link')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-video-close').click()`);

  await chrome.ev(`document.querySelector('#lib-tab-files').click()`);
  ck('Files tab: Shared QR tile and tgz folder grid', await chrome.waitFor(`!!document.querySelector('#library-shared-tile') && document.querySelector('#library-shared-qr').getAttribute('src') === 'icons/qr-shared.svg' && document.querySelectorAll('#lib-panel-files .folder-card').length >= 6 && document.querySelector('#lib-panel-files').innerText.includes('Send me files')`, 3000), await chrome.ev(`document.querySelector('#lib-panel-files').innerText.slice(0,200)`));
  await shot('library-files.png');
  await chrome.ev(`document.querySelector('#lib-panel-files button[aria-label="Open folder Files"]').click()`);
  ck('Files folder opens with rows and breadcrumb', await chrome.waitFor(`document.querySelector('#lib-panel-files').innerText.includes('notes.txt') && document.querySelector('#lib-panel-files').innerText.includes('report.pdf') && !!document.querySelector('#lib-add-btn') && !!document.querySelector('#lib-sort-btn')`, 3000), await chrome.ev(`document.querySelector('#lib-panel-files').innerText`));
  await chrome.ev(`document.querySelector('#lib-add-btn').click()`);
  ck('+ Add sheet offers uploads and new folder', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Add to Library' && !!document.querySelector('#lib-add-upload-files') && !!document.querySelector('#lib-add-upload-photos') && !!document.querySelector('#lib-add-new-folder')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-add-new-folder').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'New folder' && !!document.querySelector('#lib-newfolder-input')`, 2000);
  await chrome.ev(`document.querySelector('#lib-newfolder-input').value = 'Trips'; document.querySelector('#lib-newfolder-save').click()`);
  const mkOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 3000);
  ck('new folder posts library.mkdir', mkOk && dev.libraryMkdirPosts === 1, JSON.stringify({ mk: dev.libraryMkdirPosts }));
  await chrome.ev(`window.startUploadFiles([new File(['hello world'], 'hello.txt', { type: 'text/plain' })], 'Files'); true`);
  ck('upload starts inline in Files with progress row', await chrome.waitFor(`!!document.querySelector('#lib-uploads') && document.querySelector('#lib-uploads').innerText.includes('hello.txt')`, 2500), await chrome.ev(`(document.querySelector('#lib-uploads') || {}).innerText || ''`));
  const upDone = await chrome.waitFor(`document.querySelector('#lib-uploads').innerText.includes('Done') && document.querySelector('#lib-panel-files').innerText.includes('hello.txt')`, 5000);
  ck('upload completes through tc-api, index refreshes and row appears', upDone && dev.libraryUploadPosts === 1, JSON.stringify({ posts: dev.libraryUploadPosts, free: dev.state.storage.library.free }));
  await chrome.ev(`[...document.querySelectorAll('#lib-panel-files .file-main')].find((b) => b.innerText.includes('notes.txt')).click()`);
  ck('text/PDF preview opens in a browser frame with Download', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'notes.txt' && !!document.querySelector('#lib-preview-frame') && !!document.querySelector('#sheet-body a.lib-download-link')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-preview-close').click()`);
  await chrome.ev(`document.querySelector('button[aria-label="Actions for notes.txt"]').click()`);
  ck('file action sheet has Preview/Rename/Move/Delete', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'notes.txt' && !!document.querySelector('#lib-act-rename') && !!document.querySelector('#lib-act-move') && !!document.querySelector('#lib-act-delete')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-act-rename').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Rename' && !!document.querySelector('#lib-rename-input')`, 2000);
  await chrome.ev(`document.querySelector('#lib-rename-input').value = 'notes2.txt'; document.querySelector('#lib-rename-save').click()`);
  const rnOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#lib-panel-files').innerText.includes('notes2.txt')`, 5000);
  ck('rename posts library.rename and updates the list', rnOk && dev.libraryRenamePosts === 1 && dev.libIndex.entries.some((e) => e.p === 'Files/notes2.txt'), JSON.stringify({ rn: dev.libraryRenamePosts }));
  await chrome.ev(`document.querySelector('button[aria-label="Actions for notes2.txt"]').click()`);
  await chrome.waitFor(`!!document.querySelector('#lib-act-move')`, 2000);
  await chrome.ev(`document.querySelector('#lib-act-move').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent.includes('Move notes2.txt') && !!document.querySelector('#lib-move-dest')`, 2000);
  await chrome.ev(`document.querySelector('#lib-move-dest').value = 'Backups'; document.querySelector('#lib-move-save').click()`);
  const mvOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 4000);
  ck('move posts library.move to the chosen folder', mvOk && dev.libraryMovePosts === 1 && dev.libIndex.entries.some((e) => e.p === 'Backups/notes2.txt'), JSON.stringify({ mv: dev.libraryMovePosts }));
  await chrome.ev(`document.querySelector('button[aria-label="Actions for report.pdf"]').click()`);
  await chrome.waitFor(`!!document.querySelector('#lib-act-delete')`, 2000);
  await chrome.ev(`document.querySelector('#lib-act-delete').click()`);
  ck('delete confirm warns it is permanent (no trash)', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Delete permanently?' && document.querySelector('#sheet-body').innerText.includes('Deletion') === false && document.querySelector('#sheet-body').innerText.toLowerCase().includes('permanent') && document.querySelector('#sheet-body').innerText.includes('no trash') && !!document.querySelector('#lib-delete-confirm')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-delete-confirm').click()`);
  const delOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 4000);
  ck('delete posts library.delete and removes the entry', delOk && dev.libraryDeletePosts === 1 && !dev.libIndex.entries.some((e) => e.p === 'Files/report.pdf'), JSON.stringify({ del: dev.libraryDeletePosts }));

  await chrome.goto('/travelcat/#library/shared');
  ck('shared upload landing (#library/shared) opens QR + upload sheet', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Send files to Travel Cat' && !!document.querySelector('#library-shared-sheet-qr') && document.querySelector('#library-shared-sheet-qr').getAttribute('src') === 'icons/qr-shared.svg' && !!document.querySelector('#library-shared-sheet-upload')`, 3000), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  await chrome.ev(`document.querySelector('#library-shared-close').click()`);

  await chrome.ev(`document.querySelector('#library-settings-btn').click()`);
  ck('Library settings: DLNA toggle, password, connect help, non-destructive stop', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Library settings' && !!document.querySelector('#lib-dlna-toggle') && document.querySelector('#lib-dlna-toggle').getAttribute('aria-checked') === 'true' && !!document.querySelector('#lib-password-row') && !!document.querySelector('#lib-connect-row') && !!document.querySelector('#lib-stop-btn')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('library settings');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await chrome.ev(`document.querySelector('#lib-dlna-toggle').click()`);
  const dlnaOff = await chrome.waitFor(`!!document.querySelector('#lib-dlna-toggle') && document.querySelector('#lib-dlna-toggle').getAttribute('aria-checked') === 'false'`, 4000);
  ck('DLNA toggle posts library.dlna and flips the switch', dlnaOff && dev.libraryDlnaPosts === 1 && dev.state.storage.library.dlna === false, JSON.stringify({ dlna: dev.libraryDlnaPosts, on: dev.state.storage.library.dlna }));
  await chrome.ev(`document.querySelector('#lib-dlna-toggle').click()`);
  await chrome.waitFor(`document.querySelector('#lib-dlna-toggle').getAttribute('aria-checked') === 'true'`, 4000);
  ck('DLNA toggle back on', dev.libraryDlnaPosts === 2 && dev.state.storage.library.dlna === true, JSON.stringify({ dlna: dev.libraryDlnaPosts }));
  await chrome.ev(`document.querySelector('#lib-password-row').click()`);
  ck('password sheet: 6–63 hint, show/hide, validation before posting', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Change family password' && !!document.querySelector('#lib-pw-input') && document.querySelector('#lib-pw-hint').textContent.includes('6–63') && !!document.querySelector('#lib-pw-show')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-pw-input').value = 'abc'; document.querySelector('#lib-pw-submit').click()`);
  ck('short family password rejected before posting', await chrome.waitFor(`!document.querySelector('#lib-pw-error').hidden && document.querySelector('#lib-pw-error').textContent.includes('6–63')`, 1500) && dev.libraryPasswordPosts === 0, `posts=${dev.libraryPasswordPosts}`);
  await chrome.ev(`document.querySelector('#lib-pw-show').click(); document.querySelector('#lib-pw-input').type`);
  ck('Show toggles the family password field to text', await chrome.ev(`document.querySelector('#lib-pw-input').type`) === 'text');
  await chrome.ev(`document.querySelector('#lib-pw-input').value = 'NewPass-2026'; document.querySelector('#lib-pw-submit').click()`);
  const pwOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 4000);
  ck('password change posts library.password with auth and updates stored token', pwOk && dev.libraryPasswordPosts === 1 && dev.libNewPassword === 'NewPass-2026', JSON.stringify({ posts: dev.libraryPasswordPosts, pw: dev.libNewPassword }));
  await chrome.ev(`document.querySelector('#library-settings-btn').click()`);
  await chrome.waitFor(`!!document.querySelector('#lib-connect-row')`, 2000);
  await chrome.ev(`document.querySelector('#lib-connect-row').click()`);
  ck('Connect help sheet: SMB share, WebDAV, DLNA name, honest Time Machine, no IPs', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Connect another app or TV' && document.querySelector('#sheet-body').innerText.includes('smb://travel.cat') && document.querySelector('#sheet-body').innerText.includes('TravelCat') && document.querySelector('#sheet-body').innerText.includes('http://travel.cat:8081/dav') && document.querySelector('#sheet-body').innerText.includes('Travel Cat Library') && document.querySelector('#sheet-body').innerText.includes('Time Machine is not supported') && document.querySelector('#sheet-body').innerText.includes('Backups') && !/192\\.168\\./.test(document.querySelector('#sheet-body').innerText)`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sheetFit('library connect help');
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await shot('library-connect.png');
  await chrome.ev(`document.querySelector('#library-connect-close').click()`);

  await chrome.ev(`document.querySelector('#library-settings-btn').click()`);
  await chrome.waitFor(`!!document.querySelector('#lib-stop-btn')`, 2000);
  await chrome.ev(`document.querySelector('#lib-stop-btn').click()`);
  ck('stop-library confirm says nothing is erased', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Stop using this stick?' && document.querySelector('#sheet-body').innerText.includes('Nothing on the stick is erased') && !!document.querySelector('#lib-stop-confirm')`, 2000), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#lib-stop-confirm').click()`);
  const stopOk = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden`, 4000);
  ck('stop posts library.disable non-destructively', stopOk && dev.libraryDisablePosts === 1 && dev.state.storage.library.mode === 'paused', JSON.stringify({ posts: dev.libraryDisablePosts }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: libActiveStorage({ mode: 'missing', mounted: false, services: { smb: false, dlna: false, webdav: false } }) });
  await chrome.goto('/travelcat/#home');
  ck('missing stick: Home banner says Library paused', await chrome.waitFor(`!document.querySelector('#library-banner').hidden && document.querySelector('#library-banner-title').textContent === 'Library paused — USB stick was removed' && document.querySelector('#library-banner-sub').textContent.includes('Plug it back in')`, 3000), await chrome.ev(`document.querySelector('#library-banner').innerText`));
  await chrome.ev(`document.querySelector('#library-banner').click()`);
  ck('missing stick: Library screen shows missing note and card', await chrome.waitFor(`location.hash === '#library' && !document.querySelector('#library-missing-note').hidden && document.querySelector('#library-missing-note').textContent.includes('USB stick was removed') && document.querySelector('#library-card-free').textContent === 'USB stick missing'`, 3000), await chrome.ev(`document.querySelector('#library-missing-note').textContent`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: libActiveStorage({}, { extras: { tailscale: { installed: true, connected: true, enabled: true, state: 'connected', auth_url: null, error: null } } }) });
  dev.libIndex = structuredClone(libIndexFixture);
  await chrome.goto('/travelcat/#library');
  ck('Tailscale + Library shows RAM warning chip (no mutual exclusion)', await chrome.waitFor(`!document.querySelector('#library-ram-warn').hidden && document.querySelector('#library-ram-warn').textContent.includes('Tailscale and Library both use memory')`, 3000), await chrome.ev(`document.querySelector('#library-ram-warn').textContent`));

  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: libActiveStorage({ mode: 'error', mounted: false, error: 'That stick could not be formatted — try another USB stick.' }) });
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!document.querySelector('#library-banner').hidden`, 3000);
  await chrome.ev(`document.querySelector('#library-banner').click()`);
  await chrome.ev(`document.querySelector('#row-library').click()`);
  ck('Library error sheet shows plain alert and retry', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Library needs attention' && document.querySelector('#library-error-text').textContent === 'That stick could not be formatted — try another USB stick.' && !!document.querySelector('#library-retry-enable')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#library-close').click()`);

  /* Library screen a11y + 320px */
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: libActiveStorage() });
  dev.libIndex = structuredClone(libIndexFixture);
  await chrome.goto('/travelcat/#library');
  await chrome.waitFor(`document.querySelectorAll('#lib-panel-photos .photo-cell').length === 5`, 3000);
  for (const tab of ['photos', 'music', 'videos', 'files']) {
    await chrome.ev(`document.querySelector('#lib-tab-${tab}').click()`);
    await sleep(250);
    const m = JSON.parse(await chrome.ev(`JSON.stringify({
      sw: document.documentElement.scrollWidth, iw: window.innerWidth,
      overflow: [...document.querySelectorAll('#screen-library *')].filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && (r.right > window.innerWidth + 1 || r.left < -1); }).map((e) => e.tagName + '.' + e.className).slice(0, 4),
      h1: document.querySelectorAll('#screen-library h1').length,
      nested: document.querySelectorAll('button button, button a, a button, button label').length,
      unnamed: [...document.querySelectorAll('#screen-library button')].filter((b) => b.offsetParent !== null && !(b.getAttribute('aria-label') || b.textContent.trim())).length,
      unlabeled: [...document.querySelectorAll('#screen-library input:not([type=radio]):not([type=checkbox]), #screen-library select, #screen-library textarea')].filter((i) => i.offsetParent !== null && !i.labels?.length && !i.getAttribute('aria-label')).length,
      small: [...document.querySelectorAll('#screen-library button, #screen-library a[href], #screen-library .back')].filter((e) => e.offsetParent !== null).map((e) => { const r = e.getBoundingClientRect(); return [e.id || String(e.className).split(' ')[0], Math.round(r.width), Math.round(r.height)]; }).filter((x) => x[2] < 44),
      dup: (() => { const ids = [...document.querySelectorAll('[id]')].map((e) => e.id); return ids.length - new Set(ids).size; })(),
    })`));
    ck(`library/${tab}: no horizontal overflow at 390px`, m.sw <= m.iw + 1 && m.overflow.length === 0, JSON.stringify(m.overflow));
    ck(`library/${tab}: a11y structure (one h1, no nested/unnamed buttons, labeled fields, unique ids)`, m.h1 === 1 && m.nested === 0 && m.unnamed === 0 && m.unlabeled === 0 && m.dup === 0, JSON.stringify(m));
    ck(`library/${tab}: visible interactive targets at least 44px tall`, m.small.length === 0, JSON.stringify(m.small.slice(0, 4)));
  }
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await chrome.ev(`document.querySelector('#lib-tab-files').click()`);
  await sleep(250);
  const lib320 = JSON.parse(await chrome.ev(`JSON.stringify({ sw: document.documentElement.scrollWidth, iw: window.innerWidth, missing: [...document.querySelectorAll('#screen-library *')].filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && (r.right > window.innerWidth + 1 || r.left < -1); }).length })`));
  ck('library screen fits 320px width with no overflow', lib320.sw <= lib320.iw + 1 && lib320.missing === 0, JSON.stringify(lib320));
  await chrome.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });

  // …and the same for the Library's format.
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet',
    storage: storageState({ present: true, device: 'sda', model: 'PNY USB 3.0 FD', size: 64000000000, library: { mode: 'offer' } }) });
  dev.engineDrops = true;
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`document.querySelector('#library-row-value').textContent === 'Set up'`, 3000);
  await chrome.ev(`document.querySelector('#row-library').click()`);
  await chrome.waitFor(`!!document.querySelector('#library-erase-confirm')`, 2000);
  dev.adminGranted = true;
  await chrome.ev(`document.querySelector('#library-erase-confirm').click()`);
  ck('Library: a setup the engine never takes holds “Setting up your Library…” while the engine has its time', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Setting up your Library' && !!document.querySelector('#library-busy')`, 4000, 100) && dev.libraryEnablePosts === 1, JSON.stringify({ posts: dev.libraryEnablePosts }));
  ck('Library: …then says Travel Cat didn’t start, with Erase & set up there to try again', await chrome.waitFor(`!document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('Travel Cat didn’t start') && !!document.querySelector('#library-erase-confirm') && document.querySelector('#sheet-title').textContent === 'Set up Travel Cat Library'`, 17000, 200) && dev.libraryEnablePosts === 1, JSON.stringify({ posts: dev.libraryEnablePosts, error: await chrome.ev(`document.querySelector('#sheet-error').textContent`) }));

  /* ===== Owner phone regression: stale-cache bust, home cards, saved trust controls, LED switch ===== */
  resetDev({
    walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', tier: 'basic', led_night: false,
    saved_networks: [
      { ssid: 'HomeNet', trusted: true, current: true },
      { ssid: 'Hilton Honors', trusted: false, current: false },
    ],
    networks: [
      { ssid: 'HomeNet', bars: 4, locked: true, current: true, saved: true, trusted: true },
      { ssid: 'Hilton Honors', bars: 3, locked: true, current: false, saved: true, trusted: false },
    ],
    uplink_trusted: true, protection: 'lenient', blocklist: { active: false, source: 'off', entries: 0 },
  });
  await chrome.goto('/travelcat/');
  await chrome.waitFor(`document.querySelector('#walkthrough').hidden && !document.querySelector('#screen-home').hidden`, 4000);
  ck('shell CSS/JS URLs are build-stamped to defeat stale browser caches', await chrome.ev(`document.querySelector('link[rel="stylesheet"]').getAttribute('href').includes('app.css?v=') && document.querySelector('script[src*="js/app.js"]').getAttribute('src').includes('app.js?v=')`), await chrome.ev(`document.querySelector('link[rel="stylesheet"]').getAttribute('href') + ' / ' + document.querySelector('script[src*="js/app.js"]').getAttribute('src')`));
  await chrome.tap('#row-protection');
  ck('real tap on Protection opens the Protection screen', await chrome.waitFor(`location.hash === '#protection' && !document.querySelector('#screen-protection').hidden && document.querySelector('#screen-home').hidden`, 2500), await chrome.ev(`location.hash`));
  await chrome.goto('/travelcat/');
  await chrome.waitFor(`!document.querySelector('#screen-home').hidden`, 2500);
  await chrome.tap('#row-vpn');
  ck('real tap on VPN opens the VPN screen', await chrome.waitFor(`location.hash === '#vpn' && !document.querySelector('#screen-vpn').hidden && document.querySelector('#screen-home').hidden`, 2500), await chrome.ev(`location.hash`));
  await chrome.goto('/travelcat/');
  await chrome.waitFor(`!document.querySelector('#screen-home').hidden`, 2500);
  await chrome.tap('#row-library');
  ck('real tap on Library with no stick opens the calm empty-state offer', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Library' && document.querySelector('#library-sheet-body').innerText.includes('USB stick plugged into Travel Cat') && document.querySelector('#library-sheet-body').innerText.includes('only USB port') && document.querySelector('#library-sheet-body').innerText.includes('never formats') && ![...document.querySelectorAll('#sheet-actions button')].some((b) => b.textContent.includes('Erase')) && !!document.querySelector('#library-close')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  await chrome.ev(`document.querySelector('#library-close').click()`);
  await chrome.goto('/travelcat/#networks');
  await chrome.waitFor(`document.querySelectorAll('#saved-list .saved-row').length === 2`, 2500);
  ck('saved networks show a Home/Strict trust control per entry', await chrome.ev(`[...document.querySelectorAll('#saved-list .saved-item')].map((i) => i.querySelector('.trust-chip') && i.querySelector('.trust-chip').textContent).join('/') === 'Home/Strict'`), await chrome.ev(`document.querySelector('#saved-list').innerText`));
  await chrome.tap('#saved-list .saved-item:nth-of-type(2) .trust-chip');
  ck('tapping a saved network trust control opens its Home/Public sheet', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Protection for this network' && document.querySelector('#sheet-body').innerText.includes('Hilton Honors')`, 2000), await chrome.ev(`document.querySelector('#sheet-title').textContent`));
  await chrome.ev(`document.querySelector('#sheet-actions .btn-ghost').click()`);
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!document.querySelector('#screen-settings').hidden && !!document.querySelector('#row-led')`, 2500);
  const ledStateExpr = `(() => { const row = document.querySelector('#row-led'), sw = row.querySelector('.switch'), knob = sw.querySelector('span'); const a = sw.getBoundingClientRect(), b = knob.getBoundingClientRect(); return JSON.stringify({ on: row.classList.contains('on'), aria: row.getAttribute('aria-checked'), val: document.querySelector('#led-state').textContent, offset: Math.round(b.left - a.left) }); })()`;
  await chrome.ev(`document.querySelector('#row-led').scrollIntoView({ block: 'center' })`); await sleep(120);
  const led0 = JSON.parse(await chrome.ev(ledStateExpr));
  ck('LED switch starts On at the right/on position (iOS convention)', led0.on && led0.aria === 'true' && led0.val === 'On' && led0.offset > 10, JSON.stringify(led0));
  dev.ledDelayMs = 2400;
  await chrome.tap('#row-led');
  await sleep(260); // let the 0.2 s knob transition finish; state class/aria update on the tap itself
  const led1 = JSON.parse(await chrome.ev(ledStateExpr));
  ck('single tap turns the LED off immediately: left/off + Night (off), one POST', !led1.on && led1.aria === 'false' && led1.val === 'Night (off)' && led1.offset < 10 && dev.ledPosts === 1, JSON.stringify({ led: led1, posts: dev.ledPosts }));
  await sleep(1700);
  const ledStale = JSON.parse(await chrome.ev(ledStateExpr));
  ck('a stale state poll before the engine applies does not snap the switch back', !ledStale.on && ledStale.aria === 'false' && ledStale.val === 'Night (off)' && dev.state.led_night === false, JSON.stringify({ ui: ledStale, server: dev.state.led_night }));
  for (let i = 0; i < 30 && dev.state.led_night !== true; i++) await sleep(100);
  await sleep(1800); // let the confirming poll clear the pending flag
  dev.ledDelayMs = 0;
  await chrome.tap('#row-led');
  await sleep(260);
  const led2 = JSON.parse(await chrome.ev(ledStateExpr));
  ck('after confirmation one tap turns the LED back On at the right/on position', led2.on && led2.aria === 'true' && led2.val === 'On' && led2.offset > 10 && dev.ledPosts === 2, JSON.stringify({ led: led2, posts: dev.ledPosts, server: dev.state.led_night }));

  /* ===== Q. The extras hooks: an installed extra brings its own page script, and nothing about it is in the app.
   * The hook once lived only on a private branch, so the public app silently had no way to draw an extra. ===== */
  const qxAsked = (name) => dev.extraHits.filter((h) => h.startsWith('extras/' + name + '/extra.js')).length;
  resetDev({ walkthrough_done: true, state: 'ONLINE' });
  dev.extraHits = [];
  await chrome.goto('/travelcat/#qxextra/guide/a');
  ck('extras hook: nothing installed — no extra’s script is asked for, and an extra’s address opens Home',
    await chrome.waitFor(`!document.querySelector('#screen-home').hidden`, 3000) && await chrome.ev(`!document.querySelector('#row-qxextra') && !document.querySelector('#screen-qxextra')`)
    && dev.extraHits.length === 0, JSON.stringify(dev.extraHits));

  resetDev({ walkthrough_done: true, state: 'ONLINE', extras_channel: { installed: [{ name: 'qxextra', version: '1.0.0' }] } });
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!!document.querySelector('#row-qxextra')`, 4000);
  await chrome.waitFor(`window.__qxRenders && window.__qxRenders() >= 3`, 9000);
  const qxRenders = await chrome.ev(`window.__qxRenders()`);
  ck('extras hook: an installed extra’s script is fetched from its own bundle path exactly once (named with its version), and the extra is offered the state on every render',
    JSON.stringify(dev.extraHits) === JSON.stringify(['extras/qxextra/extra.js?v=1.0.0']) && qxRenders >= 3, JSON.stringify({ hits: dev.extraHits, renders: qxRenders }));
  await chrome.tap('#row-qxextra');
  ck('extras hook: the row is the extra’s own, and it opens the screen the extra registered', await chrome.waitFor(`location.hash === '#qxextra/guide/a' && !document.querySelector('#screen-qxextra').hidden && document.querySelector('#screen-home').hidden`, 3000));
  ck('extras hook: extrasRoute hands that screen the whole of its path, slashes and all', await chrome.ev(`document.querySelector('#qx-path').textContent`) === 'guide/a');
  await chrome.goto('/travelcat/#qxextra/source/p7');
  ck('extras hook: …and the same for every page under that screen', await chrome.waitFor(`location.hash === '#qxextra/source/p7' && document.querySelector('#qx-path').textContent === 'source/p7' && !document.querySelector('#screen-qxextra').hidden`, 3000));
  await chrome.ev(`window.__staleDoc = true`);
  await chrome.send('Page.reload');
  ck('extras hook: opened straight onto an extra’s page — the app routes before that script is there — the page is shown once the extra is',
    await chrome.waitFor(`!window.__staleDoc && document.querySelector('#screen-home').hidden && !document.querySelector('#screen-qxextra').hidden && document.querySelector('#qx-path').textContent === 'source/p7'`, 8000));

  const qxLoads = qxAsked('qxextra');
  dev.state.extras_channel.installed[0].missing = true;
  ck('extras hook: an extra the cat reports as missing is not drawn — its row goes, and the app is back on Home', await chrome.waitFor(`!document.querySelector('#row-qxextra') && location.hash === '#home' && !document.querySelector('#screen-home').hidden`, 6000));
  dev.state.extras_channel.installed[0].missing = false;
  ck('extras hook: …and once its files are back it is drawn again, from the script the page already has', await chrome.waitFor(`!!document.querySelector('#row-qxextra')`, 6000) && qxAsked('qxextra') === qxLoads);
  // a firmware update removes an installed extra's files until the channel client restores them: the page must keep trying
  dev.state.extras_channel.installed.push({ name: 'nope', version: '0.0.1' }, { name: '../etc', version: '1' }, { name: 'Bad Name', version: '1' });
  for (let i = 0; i < 100 && qxAsked('nope') < 2; i++) await sleep(100);
  ck('extras hook: a script that fails to load is asked for again with the next state, and a name that is not a name is never asked for',
    qxAsked('nope') >= 2 && dev.extraHits.every((h) => /^extras\/(qxextra|nope)\//.test(h)), JSON.stringify(dev.extraHits));

  /* ===== R. An extra the channel offers but the cat has not got yet. The unit listed it (extras_channel.available)
   * and installed it on one ungated call, but the app only ever looked at what was already installed, so nobody
   * could ever add one from the page. ===== */
  const tvOffer = (over = {}) => ({ walkthrough_done: true, state: 'ONLINE', ...over,
    extras_channel: { installed: [], available: [{ name: 'tv', version: '0.1.1', size: 175877, installed: false, update: false, missing: false }] } });
  resetDev(tvOffer());
  dev.channelExtra = 'tv';
  await chrome.goto('/travelcat/#home');
  ck('extras offer: an available, not-installed extra is offered on Home — name, version and size — with an Install button, and nothing of it is loaded yet',
    await chrome.waitFor(`!document.querySelector('#extras-offers').hidden && !!document.querySelector('#offer-tv')`, 4000)
    && await chrome.ev(`(() => { const b = document.querySelector('#offer-tv .btn'); const r = b.getBoundingClientRect();
      return JSON.stringify({ label: document.querySelector('#offer-tv .row-label').textContent, meta: document.querySelector('#offer-tv .offer-meta').textContent,
        btn: b.textContent, disabled: b.disabled, h: Math.round(r.height), loaded: !!document.querySelector('#row-qxextra') }); })()`)
      .then((j) => { const v = JSON.parse(j); return v.label === 'Tv' && v.meta === 'New extra · version 0.1.1 · 176 KB' && v.btn === 'Install' && !v.disabled && v.h >= 44 && !v.loaded; }),
    await chrome.ev(`document.querySelector('#extras-offers').innerText`));
  const adminBefore = dev.adminRequests;
  await chrome.ev(`document.querySelector('#offer-tv .btn').click()`);
  // the row turns busy on the tap; the POST lands a moment later (the fetch is still in flight when the row is drawn)
  for (let i = 0; i < 50 && dev.extrasInstallPosts < 1; i++) await sleep(100);
  ck('extras offer: Install sends one extras.install with just the extra’s name and the confirm flag — no admin token asked or sent — and the row shows it installing',
    await chrome.waitFor(`document.querySelector('#offer-tv .btn').textContent === 'Installing…' && document.querySelector('#offer-tv .btn').disabled && document.querySelector('#offer-tv .offer-meta').textContent === 'Downloading — takes a moment'`, 2500)
    && dev.extrasInstallPosts === 1 && JSON.stringify(dev.lastExtrasInstall) === JSON.stringify({ name: 'tv', confirm: true }) && dev.adminRequests === adminBefore,
    JSON.stringify({ body: dev.lastExtrasInstall, admin: [adminBefore, dev.adminRequests] }));
  const installedShown = await chrome.waitFor(`!document.querySelector('#offer-tv') && !!document.querySelector('#row-tv')`, 8000);
  ck('extras offer: once the cat reports it installed the offer goes, the extra’s own page script is fetched from its bundle, and its own row appears',
    installedShown && await hitArrives(dev.extraHits, 'extras/tv/extra.js?v=0.1.1'), JSON.stringify(dev.extraHits));

  resetDev(tvOffer({ state: 'OFFLINE' }));
  await chrome.goto('/travelcat/#home');
  ck('extras offer: with no internet the Install button is there but disabled, and the row says to connect first',
    await chrome.waitFor(`!!document.querySelector('#offer-tv') && document.querySelector('#offer-tv .btn').disabled && document.querySelector('#offer-tv .offer-warn').textContent === 'Connect Travel Cat to the internet first.'`, 4000)
    && dev.extrasInstallPosts === 0, await chrome.ev(`document.querySelector('#extras-offers').innerText`));

  resetDev(tvOffer());
  dev.channelError = 'Not enough room on Travel Cat for this extra.';
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!!document.querySelector('#offer-tv') && !document.querySelector('#offer-tv .btn').disabled`, 4000);
  await chrome.ev(`document.querySelector('#offer-tv .btn').click()`);
  ck('extras offer: a refused install says why in plain words from the cat, and the button is back for another try',
    await chrome.waitFor(`document.querySelector('#offer-tv .offer-warn').textContent === 'Not enough room on Travel Cat for this extra — try again.' && document.querySelector('#offer-tv .btn').textContent === 'Install' && !document.querySelector('#offer-tv .btn').disabled && !!document.querySelector('#offer-tv')`, 3000)
    && dev.extrasInstallPosts === 1, await chrome.ev(`document.querySelector('#extras-offers').innerText`));

  resetDev({ walkthrough_done: true, state: 'ONLINE',
    extras_channel: { installed: [{ name: 'tv', version: '0.1.1' }], available: [{ name: 'tv', version: '0.2.0', size: 180000, installed: true, update: true, missing: false }] } });
  dev.channelExtra = 'tv';
  dev.extraHits = [];
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!!document.querySelector('#row-tv') && !!document.querySelector('#offer-tv')`, 4000);
  const updShown = await chrome.ev(`document.querySelector('#offer-tv .btn').textContent + ' | ' + document.querySelector('#offer-tv .offer-meta').textContent + ' | ' + document.querySelector('#extras-offers-title').textContent`);
  await chrome.ev(`document.querySelector('#offer-tv .btn').click()`);
  // the page is reloaded onto the new version, so it is the fresh document that is read afterwards
  await chrome.waitFor(`!document.querySelector('#offer-tv') && !!document.querySelector('#row-tv')`, 12000);
  ck('extras offer: an installed extra with a newer version in the channel is offered as Update (version and size), and Update is the same call',
    updShown === 'Update | Version 0.2.0 · 180 KB | An extra is ready to update' && dev.extrasInstallPosts === 1
    && JSON.stringify(dev.lastExtrasInstall) === JSON.stringify({ name: 'tv', confirm: true }), JSON.stringify({ shown: updShown, body: dev.lastExtrasInstall }));
  const updAfter = JSON.parse(await chrome.ev(`JSON.stringify({ row: !!document.querySelector('#row-tv'), offerHidden: document.querySelector('#extras-offers').hidden, offer: !!document.querySelector('#offer-tv') })`));
  ck('extras offer: …after the reload the extra is back, no offer left, and its script is asked for at the new version (never the cached old one)',
    updAfter.row && updAfter.offerHidden && !updAfter.offer && dev.state.extras_channel.installed[0].version === '0.2.0'
    && await hitArrives(dev.extraHits, 'extras/tv/extra.js?v=0.2.0') && dev.extraHits.includes('extras/tv/extra.js?v=0.1.1'),
    JSON.stringify({ page: updAfter, installed: dev.state.extras_channel.installed, hits: dev.extraHits }));

  /* ===== S. The Library's files, per origin (DESIGN §install). The app asks for them on another port of its own
   * host — :8081 over http, :8082 over TLS — and the page's CSP lets exactly those origins through. Both of the
   * app's real addresses are opened in a browser here: http://travel.cat, and its trusted https address. The LAN
   * address is a live cat on this network, so it is never opened: what the app would ask for there is checked as a
   * function. Media requests are answered in flight (launchChrome), so a photo counts as loaded only if the CSP
   * let it through and Chrome decoded the bytes. ===== */
  const SCAN_COPY = 'Looking for networks — your phone may reconnect briefly.';
  const derive = JSON.parse(await chrome.ev(`JSON.stringify({
    cat: mediaBaseFor('http:', 'travel.cat'), lan: mediaBaseFor('http:', '192.168.77.1'),
    tls: mediaBaseFor('https:', '${TLS_HOST}'), secureTravelCat: mediaBaseFor('https:', 'travel.cat'),
    file: mediaBaseFor('file:', 'x'), noHost: mediaBaseFor('http:', '') })`));
  ck('where the Library asks for its files: the page\'s own host on port 8081 over http — travel.cat and the LAN address alike (the app installed from neither 404s)',
    derive.cat === MEDIA_HTTP[0] && derive.lan === MEDIA_HTTP[1], JSON.stringify(derive));
  ck('…and over https always a TLS origin on port 8082: a secure page never loads plain-http media',
    derive.tls === MEDIA_TLS && derive.secureTravelCat === 'https://travel.cat:8082', JSON.stringify(derive));
  ck('…and nothing for a page that is not http(s)', derive.file === '' && derive.noHost === '', JSON.stringify(derive));
  const cspOf = async (c) => {
    const text = await c.ev(`(document.querySelector('meta[http-equiv="Content-Security-Policy"]') || {}).content || ''`);
    return Object.fromEntries(text.split(';').map((d) => d.trim().split(/\s+/)).filter((p) => p[0]).map((p) => [p[0], p.slice(1)]));
  };
  const cspNow = await cspOf(chrome);
  const mediaSources = (dir) => (cspNow[dir] || []).filter((s) => /:(8081|8082)$/.test(s)).sort().join(' ');
  const wantMedia = [...MEDIA_HTTP, MEDIA_TLS].sort().join(' ');
  ck('the CSP widens img, media, frame and connect sources by exactly the three media origins — listed one by one: no wildcard, no bare scheme',
    ['img-src', 'media-src', 'frame-src', 'connect-src'].every((d) => mediaSources(d) === wantMedia)
    && ['img-src', 'media-src', 'frame-src', 'connect-src'].every((d) => !(cspNow[d] || []).some((s) => /\*/.test(s) || /^https?:$/.test(s))),
    JSON.stringify({ img: cspNow['img-src'], frame: cspNow['frame-src'] }));
  const mediaOpen = async (c) => {   // the Library on a fresh phone: its photos listed, sunset.png among them
    resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', storage: libActiveStorage() });
    dev.libIndex = structuredClone(libIndexFixture);
    dev.libIndex.entries.push({ p: 'Photos/Trip/sunset.png', size: 70, mtime: 1765990000, kind: 'image' });
    dev.mediaHits = [];
    await c.goto('/travelcat/#library/photos');
    await c.ev(`localStorage.clear(); sessionStorage.clear()`);
    await c.goto('/travelcat/#library/photos');
    return c.waitFor(`[...document.querySelectorAll('#lib-panel-photos img')].some((i) => i.src.includes('sunset.png'))`, 6000);
  };
  const photos = async (c) => JSON.parse(await c.ev(`(() => {
    const im = [...document.querySelectorAll('#lib-panel-photos img')]; const png = im.find((i) => i.src.includes('sunset.png'));
    return JSON.stringify({ base: MEDIA_BASE, origins: [...new Set(im.map((i) => new URL(i.src).origin))], count: im.length,
      loaded: !!png && png.complete && png.naturalWidth === 2, plain: im.filter((i) => i.src.startsWith('http:')).length });
  })()`));
  const quietErrors = (c) => c.errors.filter((e) => !/Failed to load resource|ERR_EMPTY_RESPONSE|ERR_CONNECTION/.test(e));
  const cat = await launchChrome(`http://travel.cat:${port}`, ['--host-resolver-rules=MAP travel.cat 127.0.0.1'], { noServiceWorker: true });
  try {
    ck('http://travel.cat: the Library opens with its photos', await mediaOpen(cat));
    const onCat = await photos(cat);
    ck('…and asks for every one of them on travel.cat itself, port 8081 — never on the page\'s own origin', onCat.base === MEDIA_HTTP[0] && onCat.count >= 6 && onCat.origins.length === 1 && onCat.origins[0] === MEDIA_HTTP[0], JSON.stringify(onCat));
    ck('…a photo really loads there: the CSP lets the origin through and Chrome decodes the bytes', onCat.loaded && dev.mediaHits.includes(`${MEDIA_HTTP[0]}/Photos/Trip/sunset.png`), JSON.stringify({ png: onCat.loaded, hits: dev.mediaHits.slice(0, 2) }));
    await cat.ev(`document.querySelector('#lib-tab-music').click()`); await sleep(250);
    await cat.ev(`[...document.querySelectorAll('#lib-panel-music .track-main:not(.playlist-play)')].find((x) => x.innerText.includes('01 First')).click()`);
    ck('…a track is asked for there too', await cat.waitFor(`!document.querySelector('#mini-player').hidden && (document.querySelector('#lib-audio').getAttribute('src') || '').startsWith('${MEDIA_HTTP[0]}/Music/')`, 3500), await cat.ev(`(document.querySelector('#lib-audio') || {}).src`));
    await cat.ev(`document.querySelector('#lib-tab-videos').click()`); await sleep(250);
    await cat.ev(`[...document.querySelectorAll('#lib-panel-videos .video-card')].find((b) => b.innerText.includes('clip.mp4')).click()`);
    ck('…a video', await cat.waitFor(`!!document.querySelector('#lib-video-player') && (document.querySelector('#lib-video-player').getAttribute('src') || '').startsWith('${MEDIA_HTTP[0]}/Videos/')`, 2500), await cat.ev(`(document.querySelector('#lib-video-player') || {}).src`));
    await cat.ev(`document.querySelector('#lib-video-close').click()`);
    await cat.ev(`document.querySelector('#lib-tab-files').click()`);
    await cat.waitFor(`!!document.querySelector('#lib-panel-files button[aria-label="Open folder Files"]')`, 2500);
    await cat.ev(`document.querySelector('#lib-panel-files button[aria-label="Open folder Files"]').click()`);
    await cat.waitFor(`document.querySelector('#lib-panel-files').innerText.includes('notes.txt')`, 2500);
    await cat.ev(`[...document.querySelectorAll('#lib-panel-files .file-main')].find((b) => b.innerText.includes('notes.txt')).click()`);
    // The frame's address is on the page at once; its REQUEST reaches the media server a moment after (hitArrives).
    const notesFramed = await cat.waitFor(`!!document.querySelector('#lib-preview-frame') && (document.querySelector('#lib-preview-frame').getAttribute('src') || '').startsWith('${MEDIA_HTTP[0]}/Files/notes.txt')`, 2500);
    const notesHit = notesFramed && await hitArrives(dev.mediaHits, `${MEDIA_HTTP[0]}/Files/notes.txt`);
    ck('…and the frame that previews a text file — which no CSP ever allowed on this origin before', notesHit, JSON.stringify({ hits: dev.mediaHits.filter((h) => /notes|sunset/.test(h)),
      frame: await cat.ev(`(document.querySelector('#lib-preview-frame') || {}).src || null`), sheet: await cat.ev(`!!document.querySelector('#lib-preview-close')`),
      errors: quietErrors(cat).slice(-3).map((e) => e.slice(0, 200)) }));
    await cat.ev(`document.querySelector('#lib-preview-close').click()`);
    ck('http://travel.cat: every Library request went to the media port, and nothing tripped the CSP', dev.mediaHits.length >= 4 && dev.mediaHits.every((h) => h.startsWith(`${MEDIA_HTTP[0]}/`)) && quietErrors(cat).length === 0, JSON.stringify({ hits: dev.mediaHits, errors: quietErrors(cat).slice(0, 2) }));
  } finally { await cat.close(); }
  if (!secureBase) ck('the app\'s https address as a test origin (openssl makes a throwaway certificate for its name)', false, `secureBase='${secureBase}'`);
  const sec = await launchChrome(secureBase, [`--host-resolver-rules=MAP ${TLS_HOST} 127.0.0.1`, '--ignore-certificate-errors'], { noServiceWorker: true });
  try {
    if (secureBase) {
      ck('https: the Library opens on the trusted address', await mediaOpen(sec));
      const onTls = await photos(sec);
      ck('…a secure page asks for every photo over TLS on its own host, port 8082 — never plain http (mixed content)', onTls.base === MEDIA_TLS && onTls.count >= 6 && onTls.origins.length === 1 && onTls.origins[0] === MEDIA_TLS && onTls.plain === 0, JSON.stringify(onTls));
      ck('…and a photo really loads there', onTls.loaded && dev.mediaHits.includes(`${MEDIA_TLS}/Photos/Trip/sunset.png`), JSON.stringify({ png: onTls.loaded, hits: dev.mediaHits.slice(0, 2) }));
      ck('…with not one Library file asked for over plain http, and no CSP complaint', dev.mediaHits.length >= 6 && dev.mediaHits.every((h) => h.startsWith(`${MEDIA_TLS}/`)) && quietErrors(sec).length === 0, JSON.stringify({ hits: dev.mediaHits, errors: quietErrors(sec).slice(0, 2) }));
      ck('…on a page that is a secure context at that address', await sec.ev(`window.isSecureContext && location.protocol === 'https:' && location.hostname === '${TLS_HOST}'`));
    }
  } finally { await sec.close(); }

  /* ===== T. The first network list. A picker that opens empty looks for networks by itself, and says that the
   * phone may be knocked off the Wi-Fi — it will be: to look, the radio leaves the channel. The app must hold
   * across that knock: no error, no second scan, and the list when the phone is back. ===== */
  const openPicker = async (c) => {   // from Home's card, the way a recipient reaches it
    await c.goto('/travelcat/#home');
    await c.waitFor(`document.querySelector('#status-title').textContent === 'Not connected'`, 3500);
    await c.tap('#status-action');
  };
  const waitScans = async (n) => { for (let i = 0; i < 60 && dev.scanPosts < n; i++) await sleep(50); return dev.scanPosts; };
  resetDev({ walkthrough_done: true, state: 'OFFLINE', networks: [] });
  await chrome.goto('/travelcat/#home'); await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await openPicker(chrome);
  ck('an empty picker looks for networks by itself: one network.scan, nobody asked', await waitScans(1) === 1 && await chrome.ev(`location.hash === '#networks'`), `scanPosts=${dev.scanPosts}`);
  ck('…it says what is about to happen, and the button waits', await chrome.ev(`!document.querySelector('#net-empty').hidden && document.querySelector('#net-empty-text').textContent === ${JSON.stringify(SCAN_COPY)} && document.querySelector('#btn-rescan').textContent === 'Looking…' && document.querySelector('#btn-rescan').disabled`), await chrome.ev(`document.querySelector('#net-empty-text').textContent + ' | ' + document.querySelector('#btn-rescan').textContent`));
  await shot('networks-looking.png');
  dev.stateFailures = 3;   // the knock: the radio scans, and for a few seconds the phone is off the cat's Wi-Fi
  ck('the knock: the link drops, and the app blames the scan — not the cat, not the phone', await chrome.waitFor(`!document.querySelector('#conn-banner').hidden && document.querySelector('#conn-banner').textContent === ${JSON.stringify(SCAN_COPY)}`, 7000), await chrome.ev(`(document.querySelector('#conn-banner').hidden ? '(hidden) ' : '') + document.querySelector('#conn-banner').textContent`));
  ck('…and raises no error while it lasts', await chrome.ev(`document.querySelector('#toast').hidden && !/went quiet/.test(document.querySelector('#conn-banner').textContent)`), await chrome.ev(`(document.querySelector('#toast').hidden ? '' : document.querySelector('#toast').textContent) + ' ' + document.querySelector('#conn-banner').textContent`));
  dev.state.networks = [{ ssid: 'Lobby_WiFi', bars: 3, locked: true }, { ssid: 'Cafe Free', bars: 2, locked: false }];   // the scan's answer
  ck('the phone is back: the list is there and the banner gone', await chrome.waitFor(`document.querySelectorAll('#net-list button').length === 2 && document.querySelector('#net-empty').hidden && document.querySelector('#conn-banner').hidden`, 10000), await chrome.ev(`document.querySelectorAll('#net-list button').length + ' rows; ' + document.querySelector('#conn-banner').textContent`));
  ck('…with one scan in all: the knock did not make the app ask again', dev.scanPosts === 1, `scanPosts=${dev.scanPosts}`);
  ck('…and the button reads "Look again", ready', await chrome.ev(`document.querySelector('#btn-rescan').textContent === 'Look again' && !document.querySelector('#btn-rescan').disabled`));
  ck('…the moment is remembered on this phone, so two visits close together ask once', await chrome.ev(`Date.now() - Number(localStorage.getItem('tc-net-scan-at')) < 60000`));
  await chrome.ev(`document.querySelector('#screen-networks [data-go="#home"]').click()`); dev.state.networks = [];
  await openPicker(chrome); await sleep(700);
  ck('reopened a moment later, still empty: no second knock — it says so and leaves "Look again" to the person', dev.scanPosts === 1 && await chrome.ev(`document.querySelector('#net-empty-text').textContent === 'No networks found yet. Tap Look again in a moment.' && document.querySelector('#btn-rescan').textContent === 'Look again'`), `scanPosts=${dev.scanPosts}`);
  await chrome.ev(`document.querySelector('#btn-rescan').click()`);
  ck('"Look again" is how a person asks on purpose', await waitScans(2) === 2, `scanPosts=${dev.scanPosts}`);
  // the first five minutes: the walkthrough's own way in
  resetDev({ walkthrough_done: false, state: 'OFFLINE', networks: [] });
  await chrome.goto('/travelcat/#home'); await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!document.querySelector('#walkthrough').hidden`, 4000);
  for (const sel of ['#wt-begin', '#wt-name-next', '#wt-dns-next']) { await chrome.ev(`document.querySelector('${sel}').click()`); await sleep(140); }
  await chrome.ev(`document.querySelector('#wt-net-now').click()`);
  ck('the walkthrough\'s "Pick a network now" lands on a picker that is already looking — once', await waitScans(1) === 1 && await chrome.ev(`location.hash === '#networks' && document.querySelector('#walkthrough').hidden && document.querySelector('#net-empty-text').textContent === ${JSON.stringify(SCAN_COPY)}`), `scanPosts=${dev.scanPosts}`);
  await chrome.goto('/travelcat/#home');

  // …and the other way the walkthrough meets the picker: a reload on #networks before it is done. The walkthrough
  // lies over the page — a scan started back there would knock the phone with its warning out of sight
  resetDev({ walkthrough_done: false, state: 'OFFLINE', networks: [] });
  await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#networks');
  await chrome.waitFor(`!document.querySelector('#walkthrough').hidden`, 4000);
  await sleep(900);
  ck('a reload on the picker under the walkthrough: nothing scans behind it — its warning would be hidden there', dev.scanPosts === 0 && await chrome.ev(`location.hash === '#networks'`), `scanPosts=${dev.scanPosts} hash=${await chrome.ev('location.hash')}`);
  await chrome.goto('/travelcat/#home');

  /* ===== U. States a recipient lands in, and their next step (DESIGN §2.3). The waits are the page's own clock:
   * the test moves it forward and lets a poll render. ===== */
  const clockScript = await chrome.send('Page.addScriptToEvaluateOnNewDocument', { source: `(() => {
    const real = Date.now; let off = 0; Date.now = () => real() + off; window.__advance = (ms) => { off += ms; return Date.now(); }; })()` });
  try {
    const cardIs = (title, sub) => chrome.waitFor(`document.querySelector('#status-title').textContent === ${JSON.stringify(title)} && document.querySelector('#status-sub').textContent === ${JSON.stringify(sub)}`, 6000);
    const subText = () => chrome.ev(`document.querySelector('#status-title').textContent + ' | ' + document.querySelector('#status-sub').textContent`);
    resetDev({ walkthrough_done: true, state: 'OFFLINE', networks: [{ ssid: 'Lobby_WiFi', bars: 3, locked: true }] });
    await chrome.goto('/travelcat/#home'); await chrome.ev(`localStorage.clear(); sessionStorage.clear()`); await chrome.goto('/travelcat/#home');
    await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Not connected'`, 3500);
    dev.stateFailures = 1e9;   // the phone has left the cat's Wi-Fi (a far room, or it preferred the home Wi-Fi)
    ck('out of range: the card says it cannot reach the cat and keeps checking — calmly, and nothing else at first', await cardIs("Can't reach Travel Cat", 'Checking again automatically — hang tight.'), await subText());
    await chrome.ev(`window.__advance(10500)`);
    ck('…after about ten seconds it says which Wi-Fi the phone should be on', await cardIs("Can't reach Travel Cat", 'Checking again automatically — hang tight. Make sure your phone is connected to Unit A’s Wi-Fi.'), await subText());
    await shot('home-cant-reach.png');
    dev.stateFailures = 0;
    ck('…and back in range the card is itself again, hint gone', await cardIs('Not connected', 'Pick a network to get Travel Cat online.'), await subText());
    resetDev({ walkthrough_done: true, state: 'ASSOCIATED', uplink_ssid: 'HomeNet', networks: [{ ssid: 'HomeNet', bars: 3, locked: true, current: true }] });
    await chrome.goto('/travelcat/#home');
    ck('connected, but quiet: nothing to tap at first — the join may still be coming up', await cardIs('Connected, but quiet', 'Joined “HomeNet” — waiting for the internet.') && await chrome.ev(`document.querySelector('#status-action').hidden`), await subText());
    await chrome.ev(`window.__advance(21000)`);
    ck('…after about twenty seconds the card offers its way out', await chrome.waitFor(`!document.querySelector('#status-action').hidden && document.querySelector('#status-action').textContent === 'Pick a network'`, 4000), await subText());
    await chrome.tap('#status-action');
    ck('…and it is the picker — a list that is not empty does not scan by itself', await chrome.waitFor(`location.hash === '#networks' && !document.querySelector('#screen-networks').hidden`, 2500) && dev.scanPosts === 0, `scanPosts=${dev.scanPosts}`);
    resetDev({ walkthrough_done: true, state: 'ASSOCIATED', uplink_ssid: null, networks: [{ ssid: 'Lobby_WiFi', bars: 3, locked: true }] });
    await chrome.goto('/travelcat/#home');
    ck('the hotel\'s network cable: "connected, no internet" is said of the cable, not of a network nobody joined', await cardIs('Connected, but quiet', 'Connected by cable — waiting for the internet.'), await subText());
    dev.state.state = 'ONLINE';
    ck('…and online by cable reads Online, with no Wi-Fi network named', await cardIs('Online', 'Sharing the internet from the network cable.') && await chrome.ev(`document.querySelector('#row-net-value').textContent === 'None'`), await subText());
  } finally {
    await chrome.send('Page.removeScriptToEvaluateOnNewDocument', { identifier: clockScript.identifier });
    dev.stateFailures = 0;
    await chrome.goto('/travelcat/#home');   // a fresh document, on the real clock
  }

  /* ===== V. Who to ask, and the open Wi-Fi said out loud (DESIGN §5, §1). ===== */
  const about = () => chrome.ev(`JSON.stringify({
    title: document.querySelector('#about-heading').textContent,
    last: [...document.querySelectorAll('#screen-settings .group-title')].pop().textContent,
    afterReplay: !!(document.querySelector('#btn-replay').compareDocumentPosition(document.querySelector('#about-heading')) & Node.DOCUMENT_POSITION_FOLLOWING),
    givenHidden: document.querySelector('#about-given').hidden, given: document.querySelector('#about-giver').textContent,
    version: document.querySelector('#about-version').textContent, ask: document.querySelector('#about-ask').textContent,
    sw: document.documentElement.scrollWidth, iw: window.innerWidth })`);
  const ABOUT_DEFAULT = 'Ask the person who gave you Travel Cat', CONTACT = 'Aunt Robin (call or text 555-0100)';
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', support: null });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#about-version').textContent.startsWith('Travel Cat 1.0.0')`, 3000);
  const a0 = JSON.parse(await about());
  ck('Settings ends with "About this Travel Cat": the version by name, and who to ask — the person who gave the cat when nobody is named',
    a0.title === 'About this Travel Cat' && a0.last === 'About this Travel Cat' && a0.afterReplay && a0.givenHidden && a0.version.startsWith('Travel Cat 1.0.0 · ') && a0.ask === ABOUT_DEFAULT, JSON.stringify(a0));
  ck('…and fits a phone width', a0.sw <= a0.iw + 1, JSON.stringify(a0));
  resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', support: CONTACT });
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`!document.querySelector('#about-given').hidden`, 3000);
  const a1 = JSON.parse(await about());
  ck('…with a support contact in the identity: who gave it is shown, and who to ask names that person and the way to reach them',
    !a1.givenHidden && a1.given === CONTACT && a1.ask === `Ask ${CONTACT}`, JSON.stringify(a1));
  await chrome.ev(`document.querySelector('#about-heading').scrollIntoView({ block: 'center' })`); await sleep(200);
  await shot('settings-about.png');
  const appSource = fs.readFileSync(path.join(WEB, 'js/app.js'), 'utf8');
  ck('nothing the app says ends in "an admin" or "by cable": every dead end names a person', !/(\ban admin\b|by cable\b)[\s.,!?…—–-]*['"`]/i.test(appSource),   // a sentence may mention the cable; none may end by sending the person to one
     (appSource.match(/.*(\ban admin\b|by cable\b)[\s.,!?…—–-]*['"`].*/i) || [''])[0].trim().slice(0, 160));
  const WT_NOTE = 'Travel Cat’s Wi-Fi has no password, so anyone nearby can use it. To add one later: Settings → Wi-Fi password.';
  resetDev({ walkthrough_done: false, wifi_password_set: false });
  await chrome.goto('/travelcat/#home'); await chrome.ev(`localStorage.clear(); sessionStorage.clear()`);
  await chrome.goto('/travelcat/#home');
  await chrome.waitFor(`!document.querySelector('#walkthrough').hidden`, 4000);
  for (const sel of ['#wt-begin', '#wt-name-next', '#wt-dns-next', '#wt-net-later']) { await chrome.ev(`document.querySelector('${sel}').click()`); await sleep(140); }
  const note0 = await chrome.ev(`JSON.stringify({ shown: !document.querySelector('#wt-wifi-note').hidden, text: document.querySelector('#wt-wifi-note').textContent, bottom: Math.round(document.querySelector('#wt-done').getBoundingClientRect().bottom), vh: window.innerHeight })`);
  const note = JSON.parse(note0);
  ck('the walkthrough\'s last step says the Wi-Fi has no password, what that means, and where to add one', note.shown && note.text === WT_NOTE, note0);
  await shot('walkthrough-open-wifi.png');
  dev.state.wifi_password_set = true;
  ck('…and stops saying it once a password is on', await chrome.waitFor(`document.querySelector('#wt-wifi-note').hidden`, 4000), await chrome.ev(`document.querySelector('#wt-wifi-note').hidden`));
  await chrome.ev(`document.querySelector('#wt-done').click()`);
  await chrome.waitFor(`document.querySelector('#walkthrough').hidden`, 3000);

  /* ===== P. Install as app — manifest, service worker, install prompt, in real Chrome on the
   * secure loopback origin (what TLS would give a phone) AND on a plain-http non-localhost
   * origin (what the router gives a phone today). The second origin exists only inside the test
   * Chrome via a host-resolver rule; nothing is exposed on the LAN. ===== */
  const LAN_HOST = 'tc-lan.test';
  const lanBase = `http://${LAN_HOST}:${port}`;
  const lan = await launchChrome(lanBase, [`--host-resolver-rules=MAP ${LAN_HOST} 127.0.0.1`]);
  const DESKTOP_UA = await chrome.ev('navigator.userAgent');
  const ANDROID_UA = 'Mozilla/5.0 (Linux; Android 16; Pixel 11 Pro XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36';
  const IOS_UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Mobile/15E148 Safari/604.1';
  const setUA = (c, ua) => c.send('Emulation.setUserAgentOverride', {
    userAgent: ua, platform: ua === ANDROID_UA ? 'Linux armv81' : ua === IOS_UA ? 'iPhone' : 'Linux x86_64' });
  const homeReady = async (c, path = '/travelcat/#home') => {
    await c.goto(path);
    await c.waitFor(`!!document.querySelector('#screen-home') && !document.querySelector('#screen-home').hidden`, 6000);
  };
  const fresh = async (c, over = {}) => {
    resetDev({ walkthrough_done: true, state: 'ONLINE', uplink_ssid: 'HomeNet', ...over });
    await c.goto('/travelcat/#home');
    await c.ev(`localStorage.clear(); sessionStorage.clear()`);
    await homeReady(c);
  };
  const installRow = async (c) => JSON.parse(await c.ev(`JSON.stringify({
    hidden: document.querySelector('#row-install').hidden,
    label: document.querySelector('#install-label').textContent,
    sub: document.querySelector('#install-sub').textContent })`));
  const sheetText = async (c) => {
    await c.tap('#row-install');
    await c.waitFor(`!document.querySelector('#sheet-backdrop').hidden`, 2500);
    return JSON.parse(await c.ev(`JSON.stringify({ title: document.querySelector('#sheet-title').textContent,
      text: document.querySelector('#sheet-body').innerText.replace(/\\s+/g, ' ') })`));
  };
  const closeSheet = (c) => c.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  const BIP_RECORDER = `window.__bip = 0; addEventListener('beforeinstallprompt', () => { window.__bip++; });`;
  // Chrome's install offer as a test double: real event type, recorded prompt(), scripted choice.
  const fireBip = (c, outcome) => c.ev(`(() => {
    const e = new Event('beforeinstallprompt', { cancelable: true });
    window.__promptCalls = 0;
    e.prompt = () => { window.__promptCalls++; };
    Object.defineProperty(e, 'userChoice', { value: Promise.resolve({ outcome: ${JSON.stringify(outcome)}, platform: 'web' }) });
    return !window.dispatchEvent(e);   // false => the page called preventDefault()
  })()`);

  /* P1. What Chrome itself says about the page on each origin */
  await chrome.send('Page.addScriptToEvaluateOnNewDocument', { source: BIP_RECORDER });
  await lan.send('Page.addScriptToEvaluateOnNewDocument', { source: BIP_RECORDER });
  await fresh(chrome);
  await fresh(lan);
  await sleep(1500);   // Chrome runs its install check right after load; same window for both origins
  const lanCtx = JSON.parse(await lan.ev(`JSON.stringify({ secure: window.isSecureContext, sw: typeof navigator.serviceWorker, bip: window.__bip })`));
  ck('plain http (non-localhost): not a secure context, so the page has no service worker API at all', lanCtx.secure === false && lanCtx.sw === 'undefined', JSON.stringify(lanCtx));
  const lanBlockers = (await lan.send('Page.getInstallabilityErrors')).installabilityErrors.map((e) => e.errorId);
  ck('plain http (non-localhost): exactly one thing blocks install — not-from-secure-origin (not the manifest, not a service worker)', JSON.stringify(lanBlockers) === JSON.stringify(['not-from-secure-origin']), JSON.stringify(lanBlockers));
  ck('plain http (non-localhost): beforeinstallprompt never fires', lanCtx.bip === 0, `bip=${lanCtx.bip}`);
  // Page.getAppManifest reports the browser-parsed manifest as a JSON string, not an object
  const manOf = (res) => ({ url: res.url, errors: res.errors, data: JSON.parse(res.data) });
  const lanMan = manOf(await lan.send('Page.getAppManifest'));
  const chromeMan = manOf(await chrome.send('Page.getAppManifest'));
  for (const [label, am] of [['plain http (non-localhost)', lanMan], ['secure origin', chromeMan]]) {
    ck(`${label}: Chrome fetches and parses the manifest with zero errors (name, id /travelcat/, display standalone)`,
      am.url.endsWith('/travelcat/manifest.webmanifest') && am.errors.length === 0 && am.data.name === 'Travel Cat' && am.data.id === '/travelcat/' && am.data.display === 'standalone',
      JSON.stringify(am.errors));
  }
  const blockers = (await chrome.send('Page.getInstallabilityErrors')).installabilityErrors.map((e) => e.errorId);
  ck('secure origin: Chrome reports zero installability errors — these same files are install-ready the moment the origin is trusted', blockers.length === 0, JSON.stringify(blockers));

  /* P2. The served install surface, fetched and decoded as a phone would */
  const surface = JSON.parse(await lan.ev(`(async () => {
    const link = document.querySelector('link[rel="manifest"]');
    const meta = (n) => (document.querySelector('meta[name="' + n + '"]') || {}).content || '';
    const probe = async (url) => {
      const res = await fetch(url);
      const blob = await res.blob();
      let w = 0, h = 0;
      try { const b = await createImageBitmap(blob); w = b.width; h = b.height; b.close(); } catch (err) {}
      return { url, status: res.status, type: (res.headers.get('content-type') || '').split(';')[0], w, h };
    };
    const man = await (await fetch(link.href)).json();
    const icons = [];
    for (const ic of man.icons) {
      const p = await probe(new URL(ic.src, link.href).href);
      icons.push({ ...p, sizes: ic.sizes, purpose: ic.purpose && ic.purpose.length ? ic.purpose : ['any'], declared: ic.type });
    }
    const apple = document.querySelector('link[rel="apple-touch-icon"]');
    return JSON.stringify({
      man, icons, apple: apple ? await probe(apple.href) : null,
      meta: { capable: meta('apple-mobile-web-app-capable'), title: meta('apple-mobile-web-app-title'), mobile: meta('mobile-web-app-capable'),
        themes: [...document.querySelectorAll('meta[name="theme-color"]')].map((m) => m.content) },
      cspText: (document.querySelector('meta[http-equiv="Content-Security-Policy"]') || {}).content || '',
    });
  })()`));
  const m = surface.man;
  ck('manifest: name + short_name, id/start_url/scope pinned to the served path /travelcat/, display standalone', [m.name, m.short_name].every((s) => typeof s === 'string' && s.trim()) && m.id === '/travelcat/' && m.start_url === '/travelcat/' && m.scope === '/travelcat/' && m.display === 'standalone' && ['standalone', 'fullscreen', 'minimal-ui'].includes((m.display_override || [])[0]), JSON.stringify({ id: m.id, start_url: m.start_url, scope: m.scope, display: m.display, display_override: m.display_override }));
  ck('manifest: theme_color and background_color are solid colors and the theme matches the page toolbar', /^#[0-9a-f]{6}$/i.test(m.theme_color) && /^#[0-9a-f]{6}$/i.test(m.background_color) && surface.meta.themes.some((t) => t.toLowerCase() === m.theme_color.toLowerCase()), JSON.stringify({ theme: m.theme_color, bg: m.background_color, page: surface.meta.themes }));
  const iconOk = (i) => i.status === 200 && i.type === i.declared && (i.declared !== 'image/png' || (i.w > 0 && (i.sizes === 'any' || i.sizes === `${i.w}x${i.h}`)));
  const badIcon = surface.icons.find((i) => !iconOk(i));
  ck('manifest: every icon downloads and is exactly the size and type it declares (PNGs decoded)', surface.icons.length > 0 && !badIcon, JSON.stringify(badIcon || surface.icons.map((i) => `${i.url.split('/').pop()}:${i.w}x${i.h}/${i.sizes}`)));
  const hasIcon = (purpose, size) => surface.icons.some((i) => i.purpose.includes(purpose) && i.sizes === size && i.declared === 'image/png');
  ck('manifest: regular and maskable icons at both 192 and 512', ['any', 'maskable'].every((p) => ['192x192', '512x512'].every((s) => hasIcon(p, s))), JSON.stringify(surface.icons.map((i) => `${i.purpose}/${i.sizes}`)));
  ck('iOS home-screen surface: 180×180 apple-touch-icon decodes, capable + title meta, theme-color', !!surface.apple && surface.apple.status === 200 && surface.apple.w === 180 && surface.apple.h === 180 && surface.meta.capable.toLowerCase() === 'yes' && surface.meta.mobile.toLowerCase() === 'yes' && surface.meta.title === m.short_name && surface.meta.themes.length > 0, JSON.stringify({ apple: surface.apple, meta: surface.meta }));
  const csp = Object.fromEntries(surface.cspText.split(';').map((d) => d.trim().split(/\s+/)).filter((p) => p[0]).map((p) => [p[0], p.slice(1)]));
  const selfAllows = (...dirs) => (csp[dirs.find((d) => csp[d])] || []).includes("'self'");
  ck('page CSP lets the browser fetch the manifest and register the service worker', selfAllows('manifest-src', 'default-src') && selfAllows('worker-src', 'child-src', 'script-src', 'default-src'), JSON.stringify({ manifest: csp['manifest-src'], worker: csp['worker-src'] }));

  /* P3. Service worker (only a secure origin can have one) */
  const sw = JSON.parse(await chrome.ev(`(async () => {
    const reg = await navigator.serviceWorker.getRegistration();
    if (!reg) return JSON.stringify({ registered: false });
    const end = Date.now() + 6000;
    while ((!reg.active || !navigator.serviceWorker.controller) && Date.now() < end) {
      await new Promise((r) => setTimeout(r, 100));
    }
    return JSON.stringify({ registered: true, scope: reg.scope, state: reg.active && reg.active.state,
      controller: navigator.serviceWorker.controller && navigator.serviceWorker.controller.scriptURL });
  })()`));
  ck('secure origin: service worker registers on first visit, activates and takes the page at scope /travelcat/', sw.registered && sw.scope === `${base}/travelcat/` && sw.state === 'activated' && sw.controller === `${base}/travelcat/sw.js`, JSON.stringify(sw));
  await chrome.ev(`window.__staleDoc = true`);
  serverDown = true;
  let shellOffline = false;
  let offlineDoc = '';
  try {
    await chrome.send('Page.reload');
    shellOffline = await chrome.waitFor(`!window.__staleDoc && document.title === 'Travel Cat' && !!document.querySelector('#screen-home') && !!document.querySelector('#row-install')`, 8000);
    offlineDoc = await chrome.ev(`document.title + ' | ' + (document.body ? document.body.innerText.replace(/\\s+/g, ' ').slice(0, 90) : '')`);
  } finally { serverDown = false; }
  ck('secure origin: the service worker answers navigations from its fetch handler — with the web server down, a reload still opens the app shell', shellOffline, offlineDoc);

  /* P4. beforeinstallprompt wiring on the secure origin */
  await fresh(chrome);
  const bip = await chrome.ev('window.__bip');
  ck('secure origin: Chrome really fires beforeinstallprompt and the page has caught it (listener in place before load)', bip >= 1 && await chrome.waitFor(`document.querySelector('#install-sub').textContent === 'One tap — right here'`, 3000), `bip=${bip} ${JSON.stringify(await installRow(chrome))}`);
  const preventedDismiss = await fireBip(chrome, 'dismissed');
  await chrome.tap('#row-install');
  const dismissed = JSON.parse(await chrome.ev(`JSON.stringify({ calls: window.__promptCalls,
    toast: document.querySelector('#toast').hidden ? '' : document.querySelector('#toast').textContent,
    row: !document.querySelector('#row-install').hidden, sub: document.querySelector('#install-sub').textContent,
    sheetOpen: !document.querySelector('#sheet-backdrop').hidden })`));
  ck('install row: one tap calls prompt() exactly once; a dismissed prompt keeps the row for later and never opens the help sheet', preventedDismiss && dismissed.calls === 1 && dismissed.row && !dismissed.sheetOpen && dismissed.sub === 'Install from your browser' && /No problem/.test(dismissed.toast), JSON.stringify(dismissed));
  const preventedAccept = await fireBip(chrome, 'accepted');
  await chrome.tap('#row-install');
  const accepted = JSON.parse(await chrome.ev(`JSON.stringify({ calls: window.__promptCalls, rowHidden: document.querySelector('#row-install').hidden,
    toast: document.querySelector('#toast').hidden ? '' : document.querySelector('#toast').textContent })`));
  ck('install row: an accepted prompt hides the row and confirms', preventedAccept && accepted.calls === 1 && accepted.rowHidden && /Installing/.test(accepted.toast), JSON.stringify(accepted));
  await chrome.ev(`window.dispatchEvent(new Event('appinstalled'))`);
  ck('appinstalled (an install finished from the browser menu) confirms with a toast and keeps the row hidden', await chrome.ev(`document.querySelector('#row-install').hidden && !document.querySelector('#toast').hidden && document.querySelector('#toast').textContent === 'Travel Cat is on your home screen.'`));

  /* P5. Launched from the home screen. Headless Chrome cannot fake display-mode, so matchMedia is
   * doubled for that one query, the way iOS and Android report a home-screen launch. */
  await chrome.send('Page.addScriptToEvaluateOnNewDocument', { source: `(() => {
    const real = window.matchMedia.bind(window);
    const listeners = [];
    window.matchMedia = (q) => {
      const m = real(q);
      if (/display-mode:\\s*standalone/.test(q)) {
        Object.defineProperty(m, 'matches', { get: () => window.__standalone === true });
        m.addEventListener = (type, fn) => { listeners.push(fn); };
      }
      return m;
    };
    window.__setStandalone = (on) => { window.__standalone = on; listeners.forEach((fn) => fn({ matches: on })); };
  })()` });
  await fresh(chrome);
  await chrome.ev(`window.__setStandalone(true)`);
  ck('opened from the home screen (display-mode: standalone) the install row hides itself', await chrome.waitFor(`document.querySelector('#row-install').hidden`, 3000));
  await chrome.ev(`window.__setStandalone(false)`);
  ck('back in a browser tab the install row returns', await chrome.waitFor(`!document.querySelector('#row-install').hidden`, 3000));

  /* P6. What each platform is told, per origin (iPhone on plain http — the owner's case) */
  await setUA(lan, IOS_UA);
  await fresh(lan);
  const iosRow = await installRow(lan);
  ck('iPhone on plain http: the row promises what iOS delivers — an app that opens full screen', !iosRow.hidden && iosRow.label === 'Install app' && iosRow.sub === 'Opens full screen, like an app', JSON.stringify(iosRow));
  const iosSheet = await sheetText(lan);
  ck('iPhone on plain http: coach sheet gives Share → Add to Home Screen and the iOS 26 Open as Web App switch, with no https caveat', iosSheet.title === 'Add Travel Cat to your home screen' && /Share/.test(iosSheet.text) && /Add to Home Screen/.test(iosSheet.text) && /Open as Web App/.test(iosSheet.text) && !/https/.test(iosSheet.text), iosSheet.text.slice(0, 220));
  await lan.send('Emulation.setDeviceMetricsOverride', { width: 320, height: 300, deviceScaleFactor: 2, mobile: true });
  await sleep(300);
  const iosFit = JSON.parse(await lan.ev(`(() => { const s = document.querySelector('#sheet'); s.scrollTop = s.scrollHeight;
    const act = document.querySelector('#sheet-actions .btn-primary').getBoundingClientRect(); const sr = s.getBoundingClientRect();
    return JSON.stringify({ sw: document.documentElement.scrollWidth, iw: window.innerWidth, ssw: s.scrollWidth, scw: s.clientWidth,
      actBottom: Math.round(act.bottom), sheetBottom: Math.round(sr.bottom), vh: window.innerHeight }); })()`));
  ck('iPhone on plain http: install sheet fits 320x300 (no horizontal overflow, Got it reachable)', iosFit.sw <= iosFit.iw + 1 && iosFit.ssw <= iosFit.scw + 1 && iosFit.actBottom <= iosFit.sheetBottom + 1 && iosFit.sheetBottom <= iosFit.vh + 1, JSON.stringify(iosFit));
  await lan.send('Emulation.setDeviceMetricsOverride', { width: 390, height: 664, deviceScaleFactor: 2, mobile: true });
  await closeSheet(lan);

  await setUA(chrome, ANDROID_UA);
  await fresh(chrome);
  const andRow = await installRow(chrome);
  ck('Android on a secure origin: Chrome offers the install and the row flips to one-tap', andRow.label === 'Install app' && andRow.sub === 'One tap — right here', JSON.stringify(andRow));
  await fireBip(chrome, 'dismissed');
  await chrome.tap('#row-install');      // spends the captured offer on the test double
  await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#install-sub').textContent === 'Install from your browser'`, 2500);
  const andSheet = await sheetText(chrome);
  ck('Android on a secure origin: coach sheet gives the Install app path to a full-screen app', andSheet.title === 'Install Travel Cat' && /Install app/.test(andSheet.text) && /full screen/.test(andSheet.text) && !/opens Travel Cat in Chrome/.test(andSheet.text), andSheet.text.slice(0, 220));
  await closeSheet(chrome);

  await setUA(lan, ANDROID_UA);
  await fresh(lan);
  const lanRow = await installRow(lan);
  ck('Android on plain http: the row offers a home-screen shortcut and says it opens in Chrome — never a one-tap install', !lanRow.hidden && lanRow.label === 'Add to Home screen' && lanRow.sub === 'Shortcut — opens in Chrome', JSON.stringify(lanRow));
  const lanSheet = await sheetText(lan);
  ck('Android on plain http: coach sheet gives the current Chrome shortcut path and points at the trusted address', lanSheet.title === 'Add a Travel Cat shortcut' && /Install and create shortcut/.test(lanSheet.text) && /Create shortcut/.test(lanSheet.text) && /opens Travel Cat in Chrome/.test(lanSheet.text) && /travelcat\.tyler-browning\.com\/travelcat\//.test(lanSheet.text) && !/One tap — right here/.test(lanSheet.text), lanSheet.text.slice(0, 260));
  const hintLink = await lan.ev(`(() => { const a = document.querySelector('#sheet-body a[href="https://travelcat.tyler-browning.com/travelcat/"]'); return a ? a.textContent : ''; })()`);
  ck('Android on plain http: the coach sheet names the trusted https address as the best experience — a real link to the router\'s cert-backed origin', /Best experience: open travelcat\.tyler-browning\.com\/travelcat\//.test(lanSheet.text) && hintLink === 'travelcat.tyler-browning.com/travelcat/', JSON.stringify({ link: hintLink, text: lanSheet.text.slice(0, 220) }));
  await closeSheet(lan);
  await fresh(lan, { walkthrough_done: false });
  await lan.waitFor(`!document.querySelector('#walkthrough').hidden`, 4000);
  for (const sel of ['#wt-begin', '#wt-name-next', '#wt-dns-next', '#wt-net-later']) { await lan.ev(`document.querySelector('${sel}').click()`); await sleep(140); }
  const wt = JSON.parse(await lan.ev(`JSON.stringify({ copy: document.querySelector('#wt-done-copy').textContent,
    how: document.querySelector('#wt-install-how').innerText.replace(/\\s+/g, ' '), installBtn: !document.querySelector('#wt-install').hidden })`));
  ck('Android on plain http: walkthrough finish asks for a one-tap home-screen shortcut and shows no install button', /one tap away/.test(wt.copy) && !/opens like an app/.test(wt.copy) && /Create shortcut/.test(wt.how) && wt.installBtn === false, JSON.stringify(wt));
  ck('Android on plain http: the walkthrough finish also points at the trusted https address', /Best experience/.test(wt.how) && /travelcat\.tyler-browning\.com\/travelcat\//.test(wt.how), wt.how);

  await setUA(lan, DESKTOP_UA);
  await fresh(lan);
  const deskSheet = await sheetText(lan);
  const deskHint = await lan.ev(`(() => { const a = document.querySelector('#sheet-body a[href="https://travelcat.tyler-browning.com/travelcat/"]'); return a ? a.textContent : ''; })()`);
  ck('desktop on plain http: shortcut path stays honest and the trusted https address is offered as the best experience', deskSheet.title === 'Add a Travel Cat shortcut' && /Create shortcut/.test(deskSheet.text) && /Best experience: open travelcat\.tyler-browning\.com\/travelcat\//.test(deskSheet.text) && deskHint === 'travelcat.tyler-browning.com/travelcat/', JSON.stringify({ title: deskSheet.title, link: deskHint, text: deskSheet.text.slice(0, 220) }));
  await closeSheet(lan);

  await setUA(chrome, DESKTOP_UA);
  const lanErrs = lan.errors.filter((e) => !/Failed to load resource|ERR_EMPTY_RESPONSE|ERR_CONNECTION/.test(e));
  ck('plain http (non-localhost) origin: no JS exceptions / CSP errors', lanErrs.length === 0, lanErrs.join(' || '));
  await lan.close();
} finally {
  const errs = chrome.errors.filter((e) => !/Failed to load resource|ERR_EMPTY_RESPONSE|ERR_CONNECTION/.test(e));
  ck('no JS exceptions / CSP errors', errs.length === 0, errs.join(' || '));
  await chrome.close();
  server.close();
  if (secureServer) secureServer.close();
}
const bad = results.filter((r) => !r.ok);
console.log(JSON.stringify({ total: results.length, failed: bad.length }));
process.exit(bad.length ? 1 : 0);
