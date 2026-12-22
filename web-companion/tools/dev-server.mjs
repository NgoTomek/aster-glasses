#!/usr/bin/env node
// Local server for the web page. Serves the page and /api from ONE origin
// (the API rejects cross-site calls), with the same security headers as the
// current Firebase Hosting config, so CSP problems show up locally.
//
//   node tools/dev-server.mjs                       mock API (default), http://127.0.0.1:8790
//   node tools/dev-server.mjs --flags approveOnGlasses
//   node tools/dev-server.mjs --legacy-api          mock the deployed API from before the
//        backend big round (no lastSeen, no owner notes routes, revoke ignores id)
//   node tools/dev-server.mjs --backend http://127.0.0.1:8767
//        proxy /api to a real backend started from a TEMP COPY of aster-ios/backend.
//        For tools/dev_backend.py (hosted mode) add:
//        --backend-host companion.test --backend-origin https://companion.test
//   node tools/dev-server.mjs --hosting hosting
//        serve the ASSEMBLED public dir (node hosting/build.mjs) with the exact headers and
//        redirects of hosting/firebase.json instead of the built-in set (aster.example check).
//
// Development only. Never deploy this file.

import http from 'node:http';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createMockApi } from './mock-api.mjs';
import { headersFor, redirectFor } from './firebase-hosting.mjs';
import fsSync from 'node:fs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
const opt = (name, fallback) => { const i = args.indexOf(`--${name}`); return i >= 0 && args[i + 1] ? args[i + 1] : fallback; };
const PORT = Number(opt('port', '8790'));
const BACKEND = opt('backend', '');
const FLAGS = new Set(opt('flags', '').split(',').map((s) => s.trim()).filter(Boolean));
const ACCESS = process.env.ASTER_DEV_ACCESS_CODE || 'aster-dev-access-code-0000000000000000';
const HOSTING_DIR = opt('hosting', '') ? path.resolve(ROOT, opt('hosting')) : '';
const HOSTING = HOSTING_DIR ? JSON.parse(fsSync.readFileSync(path.join(HOSTING_DIR, 'firebase.json'), 'utf8')).hosting : null;
const STATIC_ROOT = HOSTING ? path.join(HOSTING_DIR, HOSTING.public) : ROOT;
if (HOSTING && !fsSync.existsSync(path.join(STATIC_ROOT, 'index.html'))) throw new Error(`run node hosting/build.mjs first (${STATIC_ROOT})`);

// The headers the backend's own web app is served with (backend/firebase.json).
export const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'X-Frame-Options': 'DENY',
  'Permissions-Policy': 'microphone=(), camera=()',
  'Content-Security-Policy': "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'",
};
const TYPES = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.svg': 'image/svg+xml', '.json': 'application/json' };
// Only the deployable files (plus the mock phone page in mock mode).
const PUBLIC = HOSTING ? /^\/(index\.html|404\.html|app\.css|app\.js|aster-mark\.svg|lib\/[a-z-]+\.js)$/ : /^\/(index\.html|app\.css|app\.js|aster-mark\.svg|lib\/[a-z-]+\.js)$/;
// --hosting: the firebase.json headers for this path; otherwise the built-in set.
const pageHeaders = (p) => (HOSTING ? headersFor(HOSTING, p) : { ...SECURITY_HEADERS, 'Cache-Control': 'no-cache' });
const MOCK_PAGE = /^\/__mock\/(index\.html|mock\.js)?$/;

const LEGACY = args.includes('--legacy-api');
const mock = BACKEND ? null : createMockApi({ accessCode: ACCESS, legacy: LEGACY, log: (m) => console.log(`[mock] ${m}`) });

async function serveFile(res, rel, transform, { root = STATIC_ROOT, reqPath = `/${rel}` } = {}) {
  try {
    let body = await fs.readFile(path.join(root, rel));
    if (transform) body = Buffer.from(transform(body.toString('utf8')));
    res.writeHead(200, { ...pageHeaders(reqPath), 'Content-Type': TYPES[path.extname(rel)] || 'application/octet-stream' });
    res.end(body);
  } catch {
    notFound(res, reqPath);
  }
}

async function notFound(res, reqPath) {
  if (HOSTING) {
    try {
      const body = await fs.readFile(path.join(STATIC_ROOT, '404.html'));
      res.writeHead(404, { ...headersFor(HOSTING, reqPath), 'Content-Type': TYPES['.html'] });
      res.end(body);
      return;
    } catch { /* fall through */ }
  }
  res.writeHead(404, { ...SECURITY_HEADERS, 'Content-Type': 'text/plain' });
  res.end('Not found');
}

function flagConfig(source) {
  let out = source;
  for (const flag of FLAGS) out = out.replace(new RegExp(`(${flag}:\\s*)false`), '$1true');
  return out;
}

function proxy(req, res) {
  const target = new URL(BACKEND);
  const host = opt('backend-host', target.host);
  const origin = opt('backend-origin', `${target.protocol}//${host}`);
  const headers = { ...req.headers, host };
  if (headers.origin) headers.origin = origin; // the browser sent this page's origin; the backend expects its own
  delete headers.referer;
  const upstream = http.request({ hostname: target.hostname, port: target.port, path: req.url, method: req.method, headers }, (up) => {
    res.writeHead(up.statusCode || 502, { ...up.headers, ...(HOSTING ? headersFor(HOSTING, new URL(req.url, 'http://x').pathname) : SECURITY_HEADERS) });
    up.pipe(res);
  });
  upstream.on('error', () => { res.writeHead(502, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ error: { code: 'http_error', message: 'backend unreachable' } })); });
  req.pipe(upstream);
}

async function mockControl(req, res, p) {
  const send = (body) => { res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }); res.end(JSON.stringify(body)); };
  if (req.method === 'GET' && p === '/__mock/state') return send(mock.control.snapshot());
  if (req.method !== 'POST') { res.writeHead(405); res.end(); return; }
  if (p === '/__mock/start') return send(mock.control.startCode(new URL(req.url, 'http://x').searchParams.get('ttl')));
  if (p === '/__mock/approve') return send(mock.control.approve());
  if (p === '/__mock/decline') return send(mock.control.decline());
  if (p === '/__mock/expire-sessions') { mock.control.expireSessions(); return send({ ok: true }); }
  if (p === '/__mock/add-device') { mock.control.addDevice(new URL(req.url, 'http://x').searchParams.get('name')); return send({ ok: true }); }
  if (p === '/__mock/add-note') { mock.control.addNote(`Test note ${new Date().toLocaleTimeString('en-GB')}`); return send({ ok: true }); }
  if (p === '/__mock/fail-next') { mock.control.failNext('connection_unavailable'); return send({ ok: true }); }
  if (p === '/__mock/memory-moved') {
    mock.control.setMemory({ memoryMoved: true, backup: true, items: 143, lastChange: Math.floor(Date.now() / 1000) - 86_400 });
    return send({ ok: true });
  }
  if (p === '/__mock/memory-phone-only') { mock.control.setMemory({ memoryMoved: true, backup: false, items: 0 }); return send({ ok: true }); }
  if (p === '/__mock/add-clip') { mock.control.addClip(`AI answer saved by you. Test answer ${new Date().toLocaleTimeString('en-GB')}`); return send({ ok: true }); }
  res.writeHead(404); res.end();
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const p = decodeURIComponent(url.pathname);
  if (p.startsWith('/api/')) {
    if (BACKEND) return proxy(req, res);
    return mock.handle(req, res, p);
  }
  if (!BACKEND && p.startsWith('/__mock/') && !MOCK_PAGE.test(p)) return mockControl(req, res, p);
  if (!BACKEND && MOCK_PAGE.test(p)) return serveFile(res, path.join('tools/mock', p.endsWith('/') ? 'index.html' : path.basename(p)), null, { root: ROOT, reqPath: p });
  const redirect = HOSTING && redirectFor(HOSTING, p);
  if (redirect) { res.writeHead(redirect.type || 301, { ...headersFor(HOSTING, p), Location: redirect.destination }); res.end(); return; }
  if (p === '/' || p === '/index.html') return serveFile(res, 'index.html', null, { reqPath: p });
  if (p === '/lib/config.js' && FLAGS.size) return serveFile(res, 'lib/config.js', flagConfig);
  if (PUBLIC.test(p)) return serveFile(res, p.slice(1));
  notFound(res, p);
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`Aster web page: http://127.0.0.1:${PORT}/`);
  if (BACKEND) console.log(`Proxying /api to ${BACKEND}`);
  else {
    console.log(`Mock API${LEGACY ? ' (deployed-before-big-round shape)' : ''}. Development access code: ${ACCESS}`);
    console.log(`Mock lens and phone controls: http://127.0.0.1:${PORT}/__mock/`);
  }
  if (FLAGS.size) console.log(`Flags on: ${[...FLAGS].join(', ')}`);
  if (HOSTING) console.log(`Hosting mode: ${STATIC_ROOT} with the headers and redirects of ${path.join(HOSTING_DIR, 'firebase.json')}`);
});
