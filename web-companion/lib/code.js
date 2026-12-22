// Pairing-code helpers. Pure: no DOM, no network.

export const CODE_LENGTH = 6;

/**
 * Keep only the digits of whatever was typed or pasted ("481 207", "481-207",
 * "481.207", "Code: 481207") and cap at six. The server accepts exactly
 * ^[0-9]{6}$, so nothing else is ever sent.
 */
export function normaliseCode(value) {
  if (typeof value !== 'string') return '';
  // Fold full-width, Arabic-Indic, Eastern Arabic and Devanagari digits to ASCII.
  const folded = value.normalize('NFKC').replace(/[\u0660-\u0669\u06F0-\u06F9\u0966-\u096F]/g, (ch) => {
    const cp = ch.codePointAt(0);
    const zero = cp >= 0x0966 ? 0x0966 : cp >= 0x06f0 ? 0x06f0 : 0x0660;
    return String(cp - zero);
  });
  return folded.replace(/[^0-9]/g, '').slice(0, CODE_LENGTH);
}

export function isCompleteCode(value) {
  return typeof value === 'string' && /^[0-9]{6}$/.test(value);
}

/** Last four characters of a device id, for "Glasses …a41f". */
export function shortDeviceId(id) {
  if (typeof id !== 'string' || !id) return '—';
  return id.slice(-4);
}
