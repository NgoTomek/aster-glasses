// Mock lens/phone controls (development only).
const out = document.getElementById('out');
const lens = document.getElementById('lens');
const stateEl = document.getElementById('state');

async function post(path) {
  const res = await fetch(`/__mock/${path}`, { method: 'POST' });
  return res.json();
}

document.addEventListener('click', async (e) => {
  const b = e.target.closest('[data-do]');
  if (!b) return;
  const r = await post(b.dataset.do);
  if (b.dataset.do === 'start') lens.textContent = `${r.code.slice(0, 3)} ${r.code.slice(3)}`;
  out.textContent = JSON.stringify(r);
  refresh();
});

async function refresh() {
  const s = await (await fetch('/__mock/state')).json();
  stateEl.textContent = JSON.stringify(s, null, 2);
}
setInterval(refresh, 1000);
refresh();
