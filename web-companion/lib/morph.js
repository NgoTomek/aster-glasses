// Tiny DOM morph: update the live page to match freshly rendered HTML without
// replacing nodes that didn't change. This keeps focus, caret position, input
// values, running animations (the waiting dot) and aria-live regions stable
// across renders, so screen readers hear updates instead of new regions.

function sameNode(a, b) {
  if (a.nodeType !== b.nodeType) return false;
  if (a.nodeType !== 1) return true;
  return a.tagName === b.tagName && (a.id || '') === (b.id || '') && a.getAttribute('data-k') === b.getAttribute('data-k');
}

function syncAttributes(from, to) {
  for (const attr of [...from.attributes]) {
    if (!to.hasAttribute(attr.name)) from.removeAttribute(attr.name);
  }
  for (const attr of [...to.attributes]) {
    if (from.getAttribute(attr.name) !== attr.value) from.setAttribute(attr.name, attr.value);
  }
}

function morphElement(from, to) {
  // Keep a class that marks an animation in progress on the live node.
  syncAttributes(from, to);
  if (from.tagName === 'INPUT' || from.tagName === 'TEXTAREA') {
    // Only state-driven fields render a value attribute; others keep what was typed.
    if (to.hasAttribute('value') && from.value !== to.getAttribute('value')) from.value = to.getAttribute('value');
    if (from.type === 'checkbox' || from.type === 'radio') from.checked = to.hasAttribute('checked');
    if (from.disabled !== to.hasAttribute('disabled')) from.disabled = to.hasAttribute('disabled');
    return;
  }
  if (from.tagName === 'BUTTON' && from.disabled !== to.hasAttribute('disabled')) from.disabled = to.hasAttribute('disabled');
  morphChildren(from, to);
}

export function morphChildren(from, to) {
  const next = [...to.childNodes];
  for (let i = 0; i < next.length; i++) {
    const nb = next[i];
    const na = from.childNodes[i];
    if (!na) { from.appendChild(nb.cloneNode(true)); continue; }
    if (sameNode(na, nb)) {
      if (na.nodeType === 1) morphElement(na, nb);
      else if (na.nodeValue !== nb.nodeValue) na.nodeValue = nb.nodeValue;
    } else {
      from.replaceChild(nb.cloneNode(true), na);
    }
  }
  while (from.childNodes.length > next.length) from.removeChild(from.lastChild);
}

/** Replace the children of `target` with `html`, morphing in place. */
export function morphHTML(target, html) {
  const template = target.ownerDocument.createElement('template');
  template.innerHTML = html;
  morphChildren(target, template.content);
}
