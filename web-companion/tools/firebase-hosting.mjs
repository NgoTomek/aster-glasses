// A small, local reading of a Firebase Hosting config (hosting/firebase.json): which headers,
// redirect or rewrite apply to a request path. Used by tools/dev-server.mjs --hosting (so the
// browser walk-through runs under the exact production headers) and by tests/hosting.test.mjs.
//
// Glob rules as Firebase documents them for `source`: `**` matches across `/`, `*` within one
// segment, `?` one character, `@(a|b)` / `{a,b}` alternatives. Every matching headers block
// applies, later blocks overriding earlier ones for the same key. Development only.

export function globToRegExp(glob) {
  let re = '';
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === '*' && glob[i + 1] === '*') {
      i++;
      if (glob[i + 1] === '/') { i++; re += '(?:.*/)?'; } else re += '.*';
    } else if (c === '*') re += '[^/]*';
    else if (c === '?') re += '[^/]';
    else if (c === '@' && glob[i + 1] === '(') {
      const end = glob.indexOf(')', i);
      re += `(?:${glob.slice(i + 2, end).split('|').map(escape).join('|')})`;
      i = end;
    } else if (c === '{') {
      const end = glob.indexOf('}', i);
      re += `(?:${glob.slice(i + 1, end).split(',').map(escape).join('|')})`;
      i = end;
    } else re += escape(c);
  }
  return new RegExp(`^${re}$`);
}
const escape = (s) => s.replace(/[.+^${}()|[\]\\/]/g, '\\$&');

const matches = (source, p) => globToRegExp(source).test(p) || (source.startsWith('**') && globToRegExp(source).test(p.slice(1)));

/** Headers Firebase would add for this request path. */
export function headersFor(hosting, p) {
  const out = {};
  for (const block of hosting.headers || []) {
    if (!matches(block.source, p)) continue;
    for (const { key, value } of block.headers) out[key] = value;
  }
  return out;
}

export function redirectFor(hosting, p) {
  return (hosting.redirects || []).find((r) => matches(r.source, p)) || null;
}

export function rewriteFor(hosting, p) {
  return (hosting.rewrites || []).find((r) => matches(r.source, p)) || null;
}
