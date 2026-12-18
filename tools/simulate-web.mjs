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
  dns_profile: 'adguard', dns_degraded: false, uptime: 120, cat: 'Mochi',
  display_name: 'Mochi', hostname: 'mochi', tier: 'simple', led_night: false,
  family_name: null, walkthrough_done: false, networks: [],
  update: { available: false, count: 0, running: false },
};
const dev = {
  state: structuredClone(DEFAULTS),
  doneDelayMs: 0, doneFailures: 0, joinDelayMs: 0, joinFailures: 0, stateFailures: 0,
  donePosts: 0, joinPosts: 0, stateHits: 0,
  timers: [],
};
function resetDev(over = {}) {
  for (const t of dev.timers) clearTimeout(t);
  Object.assign(dev, {
    state: Object.assign(structuredClone(DEFAULTS), over),
    doneDelayMs: 0, doneFailures: 0, joinDelayMs: 0, joinFailures: 0, stateFailures: 0,
    donePosts: 0, joinPosts: 0, stateHits: 0, timers: [],
  });
}
function later(ms, fn) { dev.timers.push(setTimeout(fn, ms)); }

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
      if (op === 'dns.set') {
        if (body.profile) dev.state.dns_profile = body.profile;
      } else if (op === 'rename') {
        dev.state.family_name = body.family_name || null;
      } else if (op === 'tier.set') {
        if (body.tier) dev.state.tier = body.tier;
      } else if (op === 'led.set') {
        dev.state.led_night = !!body.night;
      } else if (op === 'network.forget') {
        dev.state.networks = (dev.state.networks || []).filter((n) => n.ssid !== body.ssid);
        if (dev.state.uplink_ssid === body.ssid) { dev.state.uplink_ssid = null; dev.state.state = 'OFFLINE'; }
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
  dev.doneDelayMs = 2200;    // accepted write lands in state 2.2 s later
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
} finally {
  const errs = chrome.errors.filter((e) => !/Failed to load resource|ERR_EMPTY_RESPONSE|ERR_CONNECTION/.test(e));
  ck('no JS exceptions / CSP errors', errs.length === 0, errs.join(' || '));
  await chrome.close();
  server.close();
}
const bad = results.filter((r) => !r.ok);
console.log(JSON.stringify({ total: results.length, failed: bad.length }));
process.exit(bad.length ? 1 : 0);
