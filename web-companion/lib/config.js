// Build-time switches. Each one stays false until the engineering gap it names
// is closed and verified (UI_SPEC §4.2 copy gates, API_CONTRACT §12 gaps).
// Flip them in this file only; nothing reads them from the URL or storage.

export const CONFIG = Object.freeze({
  // Shown in Privacy (spec §5.8).
  version: '2026.10',

  // G5: approval is a pinch on Approve on the glasses (iPhone app big round,
  // package G: the code shows on the lens, the phone has no Approve button).
  // Publish this page only together with (or after) that iPhone build.
  approveOnGlasses: true,

  // G1: owner-scoped saved-notes routes (GET /api/pair/saved, POST
  // /api/pair/saved/delete|restore), added in the backend big round (2026-10-01).
  // On a server without them (404), the page falls back to "—" and points to the
  // iPhone app, as before. Deploy the backend before this page.
  ownerSavedNotes: true,

  // G6: per-device Disconnect (POST /api/pair/revoke {id}). Shown only when the
  // owner read proves a new server (devices carry lastSeen), because an older
  // server ignores `id` and would disconnect every device.
  perDeviceRevoke: true,

  // G13 (memory v2, docs/memory/MEMORY_SPEC.md §7.5): owner memory summary + Forget everything
  // (GET /api/pair/memory, POST /api/pair/memory/wipe) and the Saved answers shelf
  // (GET /api/pair/clips, POST /api/pair/clips/delete). OFF until the founder has deployed the
  // memory v2 backend (S4b) AND the phone switch-over (S4c) is live. The server cannot read
  // memory: the page shows counts and dates only, never note text or type counts.
  ownerMemory: false,

  // G4: an owner-side claim status would let the page say "declined".
  ownerClaimStatus: false,

  // How often the page re-reads the workspace while a code waits for approval.
  pollMs: 2000,
  // Extra time after the code's own expiry before saying "not approved in time".
  expiryGraceMs: 2000,
  // How long a deleted note can be brought back.
  undoMs: 8000,
});
