#!/usr/bin/env node
/* simulate-web.mjs — PWA onboarding/uplink reliability regression tests (no deps; Node 22+ WebSocket).
 * Serves web/ at /travelcat/ with a controllable mock /cgi-bin/tc-api and drives headless Chrome via CDP.
 * Usage: node tools/simulate-web.mjs   (CHROME overrides google-chrome-stable)
 * Covers: finish-setup save lag/failure must not bounce back to setup (incl. reload), transient join
 * failures keep position + retry, state poll reflects uplink Online within ~2 s, done persists.
 */
import http from 'node:http';
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const WEB = path.join(ROOT, 'web');
const CHROME = process.env.CHROME || 'google-chrome-stable';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => resolve(p)); });
    s.on('error', reject);
  });
}

/* ---------------- mock device + static server ---------------- */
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
  update: { available: false, count: 0, running: false },
};
const dev = {
  state: structuredClone(DEFAULTS),
  doneDelayMs: 0, doneFailures: 0, joinDelayMs: 0, joinFailures: 0, stateFailures: 0,
  donePosts: 0, joinPosts: 0, stateHits: 0,
  trustFailures: 0, trustPosts: 0, blocklistFailures: 0, blocklistPosts: 0,
  mullvadPosts: 0, importPosts: 0, vpnConnectPosts: 0, vpnDisconnectPosts: 0, vpnForgetPosts: 0,
  mullvadError: '', importError: '', blocklistEngineError: '',
  mullvadDelayMs: 650, importDelayMs: 450,
  adminGranted: false, adminRequests: 0, tierAdminError: 0, tierPosts: 0,
  updatePosts: 0, updateInstallError: 0,
  wifiPasswordPosts: 0, wifiClearPosts: 0, wifiFailures: 0, wifiEngineDelayMs: 500,
  lastWifiPassword: '',
  lastVpnSetup: null, lastImport: null, lastImportRid: '', importSeq: 0,
  timers: [],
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
    adminGranted: false, adminRequests: 0, tierAdminError: 0, tierPosts: 0,
    updatePosts: 0, updateInstallError: 0,
    wifiPasswordPosts: 0, wifiClearPosts: 0, wifiFailures: 0, wifiEngineDelayMs: 500,
    lastWifiPassword: '',
    lastVpnSetup: null, lastImport: null, lastImportRid: '', importSeq: 0,
    timers: [],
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

const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css',
  '.json': 'application/json', '.webmanifest': 'application/manifest+json', '.png': 'image/png',
  '.svg': 'image/svg+xml' };

const server = http.createServer((req, res) => {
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
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      let body = {};
      try { body = JSON.parse(Buffer.concat(chunks).toString() || '{}'); } catch {}
      if (op === 'walkthrough.done') {
        dev.donePosts++;
        if (dev.doneFailures > 0) { dev.doneFailures--; req.socket.destroy(); return; }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        later(dev.doneDelayMs, () => { dev.state.walkthrough_done = true; });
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
      if (op === 'network.scan' || op === 'portal.check' || op === 'update.check' || op === 'reboot') {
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
        later(80, () => { if (body.tier) dev.state.tier = body.tier; });
        return;
      }
      if (op === 'update.install') {
        dev.updatePosts++;
        if (!dev.adminGranted || dev.updateInstallError > 0) {
          if (dev.updateInstallError > 0) dev.updateInstallError--;
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end('{"error":"admin","hint":"flip the side switch (60s)"}');
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true,"queued":true}');
        dev.state.update = { ...(dev.state.update || {}), running: true, available: false, count: 0 };
        later(2500, () => { dev.state.update = { ...(dev.state.update || {}), running: false }; });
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
      if (op === 'dns.set') {
        if (body.profile) dev.state.dns_profile = body.profile;
      } else if (op === 'rename') {
        dev.state.family_name = body.family_name || null;
      } else if (op === 'led.set') {
        dev.state.led_night = !!body.night;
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
async function launchChrome(url) {
  const port = await freePort();
  const profile = `/tmp/tc-web-sim-${process.pid}-${port}`;
  const args = ['--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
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
      if (await ev(expr)) return true;
      await sleep(step);
    }
    return false;
  };
  const close = async () => {
    try { ws.close(); } catch {}
    child.kill('SIGKILL');
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch {}
  };
  return { send, ev, goto, waitFor, errors, close };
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
  const failedUi = await chrome.waitFor(`document.querySelector('#status-title').textContent === 'Couldn’t connect yet' && document.querySelector('#status-action').textContent === 'Try again'`, 5000);
  ck('join timeout surfaces retry state (title + Try again)', failedUi, await chrome.ev(`document.querySelector('#status-title').textContent`));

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
  ck('saved networks are listed separately on the picker', await chrome.waitFor(`document.querySelectorAll('#saved-list button').length === 2`, 3000), await chrome.ev(`document.querySelector('#saved-list').innerText`));
  ck('saved list explains strict vs home in plain words', await chrome.ev(`document.querySelector('#saved-list').innerText.includes('strict protection') && document.querySelector('#saved-list').innerText.includes('2 saved') === false`));
  ck('saved scan rows get a trust chip; unsaved rows do not', await chrome.waitFor(`document.querySelectorAll('#net-list .trust-chip').length === 2 && document.querySelector('#net-list .trust-chip').textContent === 'Strict'`, 3000));
  await chrome.ev(`document.querySelector('#net-list .trust-chip').click()`);
  ck('trust chip opens confirmation sheet with home/public explanations', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Protection for this network' && document.querySelector('#sheet-body').innerText.includes('Home network — trusted') && document.querySelector('#sheet-body').innerText.includes('Strict protection') && document.querySelector('#sheet-body').innerText.includes('spyware')`, 2500));
  await chrome.ev(`document.querySelector('#sheet-body input[name="trust-choice"][value="yes"]').click(); document.querySelector('#trust-save').click()`);
  const trustedHome = await chrome.waitFor(`document.querySelector('#sheet-backdrop').hidden && document.querySelector('#row-protection-value').textContent === 'Home · lighter'`, 5000);
  ck('marking a saved network Home applies lenient protection and turns the blocklist off', trustedHome && dev.state.protection === 'lenient' && dev.state.uplink_trusted === true && dev.state.blocklist.active === false && dev.state.blocklist.source === 'off', JSON.stringify({ prot: dev.state.protection, bl: dev.state.blocklist }));
  ck('scan row chip reflects Home after state confirms', await chrome.waitFor(`document.querySelector('#net-list .trust-chip').textContent === 'Home'`, 4000), await chrome.ev(`document.querySelector('#net-list .trust-chip').textContent`));

  await chrome.ev(`document.querySelector('#saved-list button').click()`);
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
  await chrome.waitFor(`document.querySelectorAll('#saved-list button').length === 2`, 2500);
  await chrome.ev(`document.querySelector('#saved-list button').click()`);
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

  /* ===== J: admin slider grant unlocks Advanced and gates the update flow ===== */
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

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', update: { available: true, count: 2, running: false }, admin: { unlocked: false, seconds_left: 0 } });
  dev.adminGranted = false;
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#update-state').textContent === '2 ready'`, 3000);
  await chrome.ev(`document.querySelector('#row-update').click()`);
  await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && document.querySelector('#sheet-title').textContent === 'Update ready'`, 2000);
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  ck('Update now waits for the side switch when no admin grant exists', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'One quick switch' && document.querySelector('#sheet-body').innerText.includes('Flip the switch') && document.querySelector('#sheet-body').innerText.includes('Waiting for the side switch')`, 2500), await chrome.ev(`document.querySelector('#sheet-body').innerText`));
  dev.adminGranted = true;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('update starts after slider grant and shows Updating Travel Cat', await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'Updating Travel Cat…' && document.querySelector('#sheet-body').innerText.includes('Keep Travel Cat plugged in')`, 7000, 100) && dev.updatePosts === 1 && dev.state.update.running === true, JSON.stringify({ posts: dev.updatePosts, running: dev.state.update.running }));

  resetDev({ walkthrough_done: true, state: 'ONLINE', tier: 'basic', update: { available: true, count: 2, running: false }, admin: { unlocked: false, seconds_left: 0 } });
  dev.adminGranted = false;
  await chrome.goto('/travelcat/#settings');
  await chrome.waitFor(`document.querySelector('#update-state').textContent === '2 ready'`, 3000);
  await chrome.ev(`document.querySelector('#row-update').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-actions .btn-primary').textContent === 'Update now'`, 2000);
  await chrome.ev(`document.querySelector('#sheet-actions .btn-primary').click()`);
  await chrome.waitFor(`document.querySelector('#sheet-title').textContent === 'One quick switch'`, 2500);
  dev.adminGranted = true;
  dev.updateInstallError = 1;
  dev.state.admin = { unlocked: true, seconds_left: 60 };
  ck('update.install admin refusal shows a plain unlock-timeout error', await chrome.waitFor(`!document.querySelector('#sheet-backdrop').hidden && !document.querySelector('#sheet-error').hidden && document.querySelector('#sheet-error').textContent.includes('unlock timed out')`, 6000, 100), await chrome.ev(`document.querySelector('#sheet-error').textContent`));
} finally {
  const errs = chrome.errors.filter((e) => !/Failed to load resource|ERR_EMPTY_RESPONSE|ERR_CONNECTION/.test(e));
  ck('no JS exceptions / CSP errors', errs.length === 0, errs.join(' || '));
  await chrome.close();
  server.close();
}
const bad = results.filter((r) => !r.ok);
console.log(JSON.stringify({ total: results.length, failed: bad.length }));
process.exit(bad.length ? 1 : 0);
