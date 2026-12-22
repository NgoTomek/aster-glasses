// Every user-facing sentence lives here, so copy gates and banned words can be
// checked in one place (tests/copy.test.mjs). Spec: UI_SPEC.md §4, §5.

import { CONFIG } from './config.js';

export function approveStep(config = CONFIG) {
  return config.approveOnGlasses
    ? { html: 'Pinch <strong>Approve</strong> on your glasses.', text: 'Pinch Approve on your glasses.' }
    : { html: 'Approve on your iPhone.', text: 'Approve on your iPhone.' };
}

export function codeAcceptedLine(config = CONFIG) {
  return config.approveOnGlasses ? 'Now pinch Approve on your glasses.' : 'Now approve on your iPhone.';
}

export const COPY = Object.freeze({
  unlock: {
    title: 'Unlock your workspace',
    label: 'Access code',
    button: 'Unlock',
    busy: 'Unlocking…',
    neverSaved: 'Your code is never saved. This workspace lives in this browser, so another browser starts empty.',
    noCode: 'Don’t have a code? Ask the person who set up Aster.',
    empty: 'Type your access code.',
    expired7: 'Locked after 7 days. Unlock to continue.',
    expiredEarly: 'Locked. Unlock to continue.',
    noStorage: 'This browser can’t keep a workspace. Open Aster in a regular window, not a private one.',
  },
  pair: {
    title: 'Pair your glasses',
    titleMore: 'Pair more glasses',
    step1: 'Put on your glasses. A 6-digit code is on the lens.',
    step2: 'Type it here.',
    label: 'Code on your lens',
    help: 'Six digits. Spaces and dashes are fine.',
    connect: 'Connect',
    connecting: 'Connecting…',
    checking: 'Checking the code…',
    accepted: 'Code accepted.',
    changesIn: 'Code changes in',
    cancel: 'Cancel',
    cancelled: 'Stopped watching here. The code still works until it changes, so approving it now still pairs your glasses.',
    notApproved: 'Not approved in time. Show a new code on your glasses, then type it here.',
    tryAgain: 'Try again',
    paired: 'Glasses paired.',
    noCodeHint: 'No code on the lens? Start setup in the Aster app on your phone. It asks your glasses to show one.',
    offlineReason: 'Connect is unavailable: you’re offline.',
    cooldownReason: 'Connect is unavailable for a minute after too many tries.',
    close: 'Close',
  },
  paired: {
    chip: 'Paired',
    one: 'Glasses connected.',
    many: (n) => `${n} glasses connected.`,
    talk: 'Talk to Aster on your glasses.',
    lastSeenExplain: '“Last seen” is when your glasses last reached your workspace.',
    cantTell: 'This page can’t tell if they’re on right now.',
    yourGlasses: 'Your glasses',
    pairMore: 'Pair more glasses',
    disconnectAll: 'Disconnect all glasses',
    disconnectOne: 'Disconnect',
    disconnected: 'Glasses disconnected.',
    // Persistent pairing (backend big round): no fixed end date; 30 days without use ends it.
    lifetime: 'They stay paired until you disconnect them, or after 30 days unused.',
    offlineDisconnect: 'Disconnect is unavailable while you’re offline.',
  },
  rows: {
    notes: 'Saved notes',
    notesLives: 'On Aster’s server',
    conversations: 'Conversations',
    conversationsLives: 'On your iPhone only',
    archive: 'Older notes and recordings',
    archiveLives: 'In this browser only',
    privacy: 'Privacy',
    privacyLives: 'What leaves your devices',
    // Memory v2 (CONFIG.ownerMemory, MEMORY_SPEC §7.5).
    memory: 'Memory',
    memoryLives: 'On your iPhone, encrypted',
    answers: 'Saved answers',
    answersLives: 'On Aster’s server',
  },
  dialogs: {
    disconnect: {
      title: 'Disconnect all glasses?',
      body: 'They stop reaching your workspace until you pair again. Your saved notes stay.',
      ok: 'Disconnect all',
    },
    disconnectOne: {
      title: (name) => `Disconnect ${name}?`,
      body: 'They stop reaching your workspace until you pair again. Your other glasses and your saved notes stay.',
      ok: 'Disconnect',
    },
    wipe: {
      title: 'Delete everything in this browser?',
      body: 'Older notes and recordings are removed from this browser. They aren’t backed up anywhere, so this can’t be undone.',
      ok: 'Delete everything',
    },
    memoryWipe: {
      title: 'Forget everything?',
      body: 'Aster erases the encrypted backup on its server. Your iPhone erases its own copy the next time it connects. This can’t be undone.',
      ok: 'Forget everything',
    },
    deleteAnswer: {
      title: (name) => `Delete “${name}”?`,
      body: 'It’s deleted from Aster’s server. This can’t be undone.',
      ok: 'Delete',
    },
    deleteOne: {
      title: (name) => `Delete “${name}”?`,
      body: 'It’s removed from this browser. It isn’t backed up anywhere, so this can’t be undone.',
      // Notes copied from this row that are listed under another row go too.
      also: (n) => `This also removes ${n} note${n === 1 ? '' : 's'} made from it that ${n === 1 ? 'is' : 'are'} listed elsewhere. Download includes ${n === 1 ? 'it' : 'them'}.`,
      ok: 'Delete',
    },
    cancel: 'Cancel',
  },
  notes: {
    title: 'Saved notes',
    back: 'Back',
    count: (n, limit) => `${n} of ${limit} · on Aster’s server · saved from your glasses`,
    full: (limit) => `${limit} of ${limit} · delete one to save another`,
    howTo: 'To save something, ask Aster on your glasses to remember it. When you have 5, delete one to save another.',
    emptyTitle: 'No saved notes.',
    emptyBody: 'Ask Aster on your glasses to remember something and it shows here.',
    unavailable: 'This page can’t show your saved notes yet. Open Saved notes in the Aster app on your iPhone.',
    deleted: 'Note deleted.',
    undo: 'Undo',
    restored: 'Note restored.',
    undoGone: 'This note can’t be brought back now.',
    undoFull: 'You have 5 notes again, so this one can’t come back. Delete one first.',
    offlineReason: 'You’re offline. Delete is unavailable.',
    delete: 'Delete',
  },
  memory: {
    title: 'Memory',
    intro: 'Your memory lives on your iPhone, encrypted. Aster’s server can’t read it, so this page shows only what the backup holds.',
    loading: 'Checking your memory…',
    unavailable: 'This page can’t show your memory yet. Open Memory in the Aster app on your iPhone.',
    notMoved: 'Your saved notes are still on Aster’s server. They move to your iPhone when you switch over in the Aster app there.',
    noBackup: 'There’s no backup on Aster’s server, so there’s nothing to erase here. To forget everything, open Memory in the Aster app on your iPhone.',
    forget: 'Forget everything',
    forgetting: 'Erasing…',
    // Exact copy (MEMORY_SPEC §7.5).
    wiped: 'Backup erased. Your phone still has an encrypted copy until it next connects; it will be erased then. Notes already used in conversations may be kept by OpenAI under its own retention.',
    offlineReason: 'You’re offline. Forget everything is unavailable.',
  },
  answers: {
    title: 'Saved answers',
    intro: 'AI answers you saved from your glasses. Unlike your memory, they’re kept on Aster’s server, which can read them.',
    count: (n, limit) => `${n} of ${limit} · on Aster’s server`,
    emptyTitle: 'No saved answers.',
    emptyBody: 'Use Save answer on your glasses and it shows here.',
    howTo: 'Aster never uses saved answers in conversations unless you ask for them.',
    unavailable: 'This page can’t show your saved answers yet.',
    deleted: 'Saved answer deleted.',
    delete: 'Delete',
    offlineReason: 'You’re offline. Delete is unavailable.',
  },
  archive: {
    title: 'Older notes and recordings',
    intro: 'From the earlier version of Aster. Kept only in this browser and not backed up.',
    download: 'Download',
    delete: 'Delete',
    downloadAll: 'Download everything (.zip)',
    preparing: 'Preparing your file…',
    deleteAll: 'Delete everything in this browser',
    ready: 'Download started.',
    retryLink: 'Save the file again',
    deleted: 'Deleted from this browser.',
    allDeleted: 'Older notes and recordings were deleted from this browser.',
    blocked: 'Close other Aster tabs, then try again.',
    wipeBlocked: 'Close other Aster tabs to finish deleting…',
    residual: 'Some saved settings from the earlier version are still in this browser.',
    failed: 'Couldn’t read this browser’s storage. Try again.',
    tooLarge: 'This is too large for one file. Download each item instead.',
    empty: 'Nothing is left from the earlier version in this browser.',
    looseNotes: 'Older notes',
  },
  privacy: {
    title: 'Privacy',
    intro: 'What leaves your devices, and where things live.',
  },
  global: {
    opening: 'Opening your workspace…',
    lock: 'Lock',
    offline: 'You’re offline. What you see is from the last check. Changes wait until you’re back.',
    lastChecked: (t) => `Last checked ${t}.`,
    tryAgain: 'Try again',
    unreachable: 'Couldn’t reach Aster. Try again.',
    workspaceUnknown: 'Your workspace',
    couldNotCheck: 'Couldn’t check your glasses.',
    offlineCheck: 'Checking is unavailable: you’re offline.',
  },
});

// Spec §4.4. Web shows all six; the iPhone shows the first four.
export const PRIVACY_FACTS = Object.freeze([
  'What you say on your glasses goes to OpenAI so Aster can answer you.',
  'Saved notes are kept on Aster’s server, up to 5, until you delete them.',
  'Conversations stay on your iPhone for the days you choose. They aren’t uploaded.',
  'The camera is used only when you ask Aster to look.',
  'Your access code is never saved.',
  'This workspace lives in this browser. Another browser, or clearing site data, starts empty.',
]);

/**
 * "Memory: on your phone · 143 encrypted items · last change 29 Sep · backup on" (MEMORY_SPEC §7.5).
 * Counts and dates only: the server cannot read memory and keeps no type counts.
 * @param {{backup:boolean, items:number|null, lastChange:number|null}} s
 * @param {(ms:number) => string} day formats a ms timestamp as "29 Sep"
 */
export function memorySummaryLine(s, day) {
  const parts = ['Memory: on your phone'];
  if (s?.backup && Number.isInteger(s.items)) parts.push(`${s.items} encrypted item${s.items === 1 ? '' : 's'}`);
  if (s?.backup && Number.isFinite(s.lastChange)) parts.push(`last change ${day(s.lastChange)}`);
  parts.push(s?.backup ? 'backup on' : 'backup off');
  return parts.join(' · ');
}

/** Spec §4.4 facts for the live state: after the memory move, notes live on the iPhone. */
export function privacyFacts({ memoryMoved = false } = {}) {
  if (!memoryMoved) return PRIVACY_FACTS;
  const facts = [...PRIVACY_FACTS];
  facts[1] = 'Your memory is kept on your iPhone, encrypted. Aster’s server keeps only an encrypted backup it can’t read, if you turn it on.';
  facts.splice(2, 0, 'Saved answers are kept on Aster’s server, up to 50, until you delete them.');
  return Object.freeze(facts);
}

// Spec §4.1. Checked against every string above by the copy test.
export const BANNED_WORDS = Object.freeze([
  'account', 'sign up', 'log in', 'companion', 'claimed', 'assistant access', 'always listening',
  'wake word', 'phone’s mic', "phone's mic", 'DAT', 'HFP', 'token', 'Realtime', 'declined', 'meta.ai', 'Meta AI',
]);
