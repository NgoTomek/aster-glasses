#!/usr/bin/env node
// Assemble the Firebase Hosting public dir for aster.example from the web companion.
//
//   node hosting/build.mjs                 writes hosting/public/ (deleted and rebuilt each time)
//   node hosting/build.mjs --out /tmp/x    writes somewhere else (the tests use this)
//
// Only the page's own files are copied: index.html, app.css, app.js, aster-mark.svg, lib/*.js,
// plus hosting/404.html. Nothing from the old web app (backend/), and never tests/,
// tools/, shots/, README.md, API_CONTRACT.md or package.json. The page calls the API with relative
// /api/... paths, so on aster.example every call stays on the same origin and goes through the
// Hosting rewrite to Cloud Run (no production config file is needed).
//
// Prints one line per file (sha256, bytes, path) and the total. No network, no dependencies.

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const HOSTING = path.dirname(fileURLToPath(import.meta.url));
const SRC = path.resolve(HOSTING, '..');

export const TOP_FILES = Object.freeze(['index.html', 'app.css', 'app.js', 'aster-mark.svg']);
const LIB_NAME = /^[a-z][a-z-]*\.js$/;

/** The deployable files as [publishedPath, sourcePath]. */
export function deployableFiles(src = SRC, hosting = HOSTING) {
  const lib = fs.readdirSync(path.join(src, 'lib')).filter((f) => LIB_NAME.test(f)).sort();
  return [
    ...TOP_FILES.map((f) => [f, path.join(src, f)]),
    ...lib.map((f) => [`lib/${f}`, path.join(src, 'lib', f)]),
    ['404.html', path.join(hosting, '404.html')],
  ];
}

/** Relative module imports and HTML references must resolve inside the published set. */
export function checkReferences(files) {
  const published = new Set(files.map(([p]) => p));
  const problems = [];
  for (const [pub, srcPath] of files) {
    const text = fs.readFileSync(srcPath, 'utf8');
    const refs = [];
    if (pub.endsWith('.js')) {
      for (const m of text.matchAll(/\bfrom\s+['"](\.[^'"]+)['"]|\bimport\s*\(\s*['"](\.[^'"]+)['"]\s*\)|^\s*import\s+['"](\.[^'"]+)['"]/gm)) refs.push(m[1] || m[2] || m[3]);
    } else if (pub.endsWith('.html')) {
      for (const m of text.matchAll(/\b(?:src|href)="([^"#?]+)"/g)) {
        if (m[1] === '/' || m[1].startsWith('#')) continue;
        refs.push(m[1]);
      }
    }
    for (const ref of refs) {
      if (/^[a-z]+:/i.test(ref) || ref.startsWith('//')) { problems.push(`${pub}: external reference ${ref}`); continue; }
      const resolved = ref.startsWith('/') ? ref.slice(1) : path.posix.normalize(path.posix.join(path.posix.dirname(pub), ref));
      if (!published.has(resolved)) problems.push(`${pub}: ${ref} is not published`);
    }
  }
  return problems;
}

export function build(out = path.join(HOSTING, 'public'), { log = console.log } = {}) {
  const files = deployableFiles();
  const problems = checkReferences(files);
  if (problems.length) throw new Error(`hosting build refused:\n  ${problems.join('\n  ')}`);
  fs.rmSync(out, { recursive: true, force: true });
  let total = 0;
  for (const [pub, srcPath] of files) {
    const dest = path.join(out, pub);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    const body = fs.readFileSync(srcPath);
    fs.writeFileSync(dest, body);
    total += body.length;
    log(`${crypto.createHash('sha256').update(body).digest('hex')}  ${String(body.length).padStart(6)}  ${pub}`);
  }
  log(`${files.length} files, ${total} bytes -> ${out}`);
  return files.map(([p]) => p);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const i = process.argv.indexOf('--out');
  build(i > 0 && process.argv[i + 1] ? path.resolve(process.argv[i + 1]) : undefined);
}
