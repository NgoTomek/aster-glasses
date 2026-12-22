import test from 'node:test';
import assert from 'node:assert/strict';
import { LiveCapture } from '../live-capture.js';

const deferred = () => { let resolve, reject; const promise = new Promise((yes, no) => { resolve = yes; reject = no; }); return { promise, resolve, reject }; };
const flush = async () => { for (let i = 0; i < 24; i++) await Promise.resolve(); };

class Clock {
  time = 0;
  next = 0;
  tasks = new Map();
  set = (fn, ms) => { const id = ++this.next; this.tasks.set(id, { fn, at: this.time + ms }); return id; };
  clear = id => this.tasks.delete(id);
  async advance(ms) {
    const end = this.time + ms;
    while (true) {
      const next = [...this.tasks].filter(([, task]) => task.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
      if (!next) break;
      this.time = next[1].at;
      this.tasks.delete(next[0]);
      next[1].fn();
      await flush();
    }
    this.time = end;
    await flush();
  }
}

class Track extends EventTarget {
  readyState = 'live';
  stops = 0;
  stop() { this.readyState = 'ended'; this.stops++; }
  disconnect() { this.readyState = 'ended'; this.dispatchEvent(new Event('ended')); }
}

const makeStream = () => {
  const track = new Track();
  return { track, getTracks: () => [track], getAudioTracks: () => [track] };
};

function environment(options = {}) {
  const clock = new Clock(), streams = [], natives = [], transcripts = [], uploads = [], errors = [], backlogs = [], states = [], segments = [];
  let nextId = 0;
  class NativeRecorder {
    static isTypeSupported(type) { return type === 'audio/webm;codecs=opus'; }
    state = 'inactive';
    constructor(stream, config) { this.stream = stream; this.mimeType = config.mimeType; this.number = natives.length + 1; natives.push(this); }
    start() { this.state = 'recording'; }
    data(text) { this.ondataavailable?.({ data: new Blob([text], { type: this.mimeType }) }); }
    stop() { this.state = 'inactive'; queueMicrotask(() => { this.data(`file-${this.number}`); this.onstop?.(); }); }
  }
  const live = new LiveCapture({
    mediaDevices: { getUserMedia: async () => { const stream = makeStream(); streams.push(stream); return stream; } },
    MediaRecorderClass: NativeRecorder, AudioContextClass: null,
    now: () => clock.time, wallNow: () => Date.UTC(2026, 8, 29) + clock.time,
    idFactory: () => `id-${++nextId}`,
    setTimeoutFn: clock.set, clearTimeoutFn: clock.clear,
    onTranscript: async (text, segment, signal) => transcripts.push({ text, segment, signal }),
    onSegment: segment => segments.push(segment),
    onError: (error, segment) => errors.push({ error, segment }),
    onBacklog: snapshot => backlogs.push(snapshot), onState: state => states.push(state),
    transcribe: async (blob, signal, segment) => { uploads.push({ blob, signal, segment }); return { text: `Transcript ${segment.sequence}` }; },
    ...options,
  });
  return { live, clock, streams, natives, transcripts, uploads, errors, backlogs, states, segments };
}

test('uploads independent finalized recordings in order while sharing one acquired stream', async () => {
  const env = environment();
  await env.live.start();
  await env.clock.advance(24000);
  assert.equal(env.streams.length, 1);
  assert.equal(env.natives.length, 3);
  assert.deepEqual(env.transcripts.map(item => item.text), ['Transcript 1', 'Transcript 2']);
  assert.deepEqual(await Promise.all(env.uploads.map(item => item.blob.text())), ['file-1', 'file-2']);
  const stopping = env.live.stop();
  assert.equal(env.streams[0].track.readyState, 'ended');
  await stopping;
  assert.equal(env.live.state, 'idle');
  assert.equal(env.transcripts.length, 3);
  assert.ok(env.backlogs.every(snapshot => snapshot.pending <= 3));
  assert.equal(env.transcripts[0].segment.startMs, 0);
  assert.equal(env.transcripts[0].segment.endMs, 12000);
  assert.equal(env.transcripts[1].segment.startMs, 12000);
  assert.equal(env.transcripts[0].segment.startedAt, '2026-09-29T00:00:00.000Z');
  assert.equal(env.transcripts[0].segment.endedAt, '2026-09-29T00:00:12.000Z');
  assert.equal(env.transcripts[0].segment.runId, env.transcripts[2].segment.runId);
});

test('pause releases microphone synchronously, drains, and resume explicitly acquires a new stream', async () => {
  const env = environment();
  await env.live.start();
  await env.clock.advance(5000);
  const paused = env.live.pause();
  assert.equal(env.streams[0].track.stops, 1);
  await paused;
  assert.equal(env.live.state, 'paused');
  assert.equal(env.live.elapsedMs(), 5000);
  await env.clock.advance(60000);
  assert.equal(env.streams.length, 1);
  await env.live.resume();
  assert.equal(env.streams.length, 2);
  await env.clock.advance(2000);
  await env.live.stop();
  assert.equal(env.live.elapsedMs(), 7000);
  assert.equal(env.transcripts[1].segment.startMs, 5000);
  assert.equal(env.transcripts[1].segment.endMs, 7000);
  assert.equal(env.transcripts[1].segment.durationMs, 2000);
  assert.equal(env.transcripts[1].segment.endedAt, '2026-09-29T00:01:07.000Z');
});

test('slow transport caps active plus pending segments at three and pauses without dropping audio', async () => {
  const requests = [];
  const env = environment({ transcribe: (blob, signal, segment) => { const request = deferred(); requests.push({ ...request, blob, signal, segment }); return request.promise; } });
  await env.live.start();
  await env.clock.advance(36000);
  assert.equal(requests.length, 1);
  assert.equal(env.live.snapshot().pending, 3);
  assert.equal(env.live.snapshot().listening, false);
  assert.equal(env.streams[0].track.stops, 1);
  assert.match(env.live.snapshot().error, /catching up/);
  await assert.rejects(env.live.resume(), /pending audio/);
  for (let i = 0; i < 3; i++) { requests[i].resolve({ text: `T${i + 1}` }); await flush(); }
  assert.deepEqual(env.transcripts.map(item => item.text), ['T1', 'T2', 'T3']);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.live.snapshot().pending, 0);
  assert.ok(env.backlogs.every(snapshot => snapshot.pending <= 3));
  assert.equal(env.streams.length, 1);
  await env.live.stop();
});

test('failed upload pauses and retains all audio until an explicit ordered retry', async () => {
  let attempts = 0;
  const env = environment({ transcribe: async (blob, signal, segment) => {
    if (++attempts === 1) throw new Error('Connection lost.');
    return { text: `T${segment.sequence}` };
  } });
  await env.live.start();
  await env.clock.advance(12000);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.live.snapshot().pending, 2);
  assert.equal(env.live.snapshot().canRetry, true);
  assert.equal(env.streams[0].track.stops, 1);
  assert.equal(attempts, 1);
  await env.clock.advance(1000);
  assert.equal(attempts, 1);
  await env.live.retryPending();
  assert.equal(attempts, 3);
  assert.deepEqual(env.transcripts.map(item => item.text), ['T1', 'T2']);
  assert.equal(env.live.snapshot().pending, 0);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.streams.length, 1);
});

test('async storage failure retries its cached transcript without another paid upload', async () => {
  let commits = 0;
  const env = environment({ onTranscript: async () => { if (++commits === 1) throw new Error('Storage is full.'); } });
  await env.live.start();
  const first = await env.live.pause();
  assert.equal(first.canRetry, true);
  assert.equal(env.uploads.length, 1);
  await env.live.retryPending();
  assert.equal(env.uploads.length, 1);
  assert.equal(commits, 2);
  assert.equal(env.live.snapshot().pending, 0);
});

test('the next upload waits for async transcript storage to commit', async () => {
  const commit = deferred();
  const env = environment({ onTranscript: async (text, segment) => { if (segment.sequence === 1) await commit.promise; } });
  await env.live.start();
  await env.clock.advance(24000);
  assert.equal(env.uploads.length, 1);
  commit.resolve();
  await flush();
  assert.equal(env.uploads.length, 2);
  await env.live.stop();
});

test('flush rolls a complete recording on the same microphone and replaces its rotation timer', async () => {
  const env = environment();
  await env.live.start();
  await env.clock.advance(5000);
  const boundary = await env.live.flush();
  assert.deepEqual(boundary, { runId: 'id-1', sequence: 1, segmentId: 'id-2',
    endMs: 5000, endedAt: '2026-09-29T00:00:05.000Z' });
  assert.equal(env.streams.length, 1);
  assert.equal(env.streams[0].track.stops, 0);
  assert.equal(env.natives.length, 2);
  assert.equal(env.natives[0].state, 'inactive');
  assert.equal(env.natives[1].state, 'recording');
  assert.equal(await env.uploads[0].blob.text(), 'file-1');
  assert.equal(env.transcripts.length, 1);
  assert.equal(env.live.state, 'listening');
  await env.clock.advance(7000);
  assert.equal(env.natives.length, 2, 'the replaced 12-second timer cannot rotate the new recording');
  await env.clock.advance(5000);
  assert.equal(env.natives.length, 3);
  assert.equal(env.transcripts[1].segment.startMs, 5000);
  assert.equal(env.transcripts[1].segment.endMs, 17000);
  await env.live.stop();
});

test('flush waits for serial persistence through its boundary without waiting for later speech', async () => {
  const commits = [deferred(), deferred(), deferred()];
  const committing = [];
  const env = environment({ onTranscript: async (text, segment) => {
    committing.push(segment.sequence);
    if (commits[segment.sequence - 1]) await commits[segment.sequence - 1].promise;
  } });
  await env.live.start();
  await env.clock.advance(12000);
  assert.deepEqual(committing, [1]);
  let settled = false;
  const barrier = env.live.flush().then(result => { settled = true; return result; });
  await flush();
  assert.equal(env.natives.length, 3);
  assert.equal(env.uploads.length, 1);
  assert.equal(settled, false);
  commits[0].resolve();
  await flush();
  assert.deepEqual(committing, [1, 2]);
  assert.equal(settled, false, 'provider success alone is not a confirmed transcript');
  await env.clock.advance(12000);
  assert.equal(env.natives.length, 4);
  assert.equal(env.live.state, 'listening');
  commits[1].resolve();
  const boundary = await barrier;
  await flush();
  assert.equal(boundary.sequence, 2);
  assert.deepEqual(committing, [1, 2, 3]);
  assert.equal(env.live.snapshot().pending, 2, 'later committing and capturing segments stay independent');
  assert.equal(env.streams[0].track.stops, 0);
  commits[2].resolve();
  await env.live.stop();
});

test('flush rejects failed transport, retains its segment, and does not resume listening', async () => {
  const env = environment({ transcribe: async () => { throw new Error('Offline.'); } });
  await env.live.start();
  await assert.rejects(env.live.flush(), /Offline/);
  await flush();
  assert.equal(env.live.state, 'paused');
  assert.equal(env.live.snapshot().canRetry, true);
  assert.equal(env.live.snapshot().pending, 2);
  assert.equal(env.streams[0].track.stops, 1);
  await env.clock.advance(20000);
  assert.equal(env.streams.length, 1);
  env.live.cancel();
});

test('flush rejects a failed transcript commit and can still retry without another transcription', async () => {
  let attempts = 0;
  const env = environment({ onTranscript: async () => {
    if (++attempts === 1) throw new Error('Could not save transcript.');
  } });
  await env.live.start();
  await assert.rejects(env.live.flush(), /Could not save transcript/);
  await flush();
  assert.equal(env.uploads.length, 1);
  await env.live.retryPending();
  assert.equal(env.uploads.length, 2, 'only the later rolled segment needs a second upload');
  assert.equal(attempts, 3);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.streams.length, 1);
});

test('cancel and dispose reject pending flush barriers and abort their uploads', async () => {
  for (const action of ['cancel', 'dispose']) {
    const request = deferred();
    let uploadSignal;
    const env = environment({ transcribe: (blob, signal) => { uploadSignal = signal; return request.promise; } });
    await env.live.start();
    const rejected = assert.rejects(env.live.flush(), { name: 'AbortError' });
    await flush();
    env.live[action]();
    await rejected;
    assert.equal(uploadSignal.aborted, true);
    assert.equal(env.streams[0].track.stops, 1);
    request.resolve({ text: 'Late text' });
    await flush();
    assert.equal(env.transcripts.length, 0);
    assert.equal(env.live.snapshot().pending, 0);
  }
});

test('aborting only the flush wait preserves ongoing capture and transcript commits', async () => {
  const commit = deferred(), controller = new AbortController();
  let commitSignal;
  const env = environment({ onTranscript: async (text, segment, signal) => {
    commitSignal = signal;
    await commit.promise;
  } });
  await env.live.start();
  const rejected = assert.rejects(env.live.flush({ signal: controller.signal }), { name: 'AbortError' });
  await flush();
  controller.abort();
  await rejected;
  assert.equal(commitSignal.aborted, false);
  assert.equal(env.streams[0].track.stops, 0);
  assert.equal(env.live.state, 'listening');
  commit.resolve();
  await flush();
  assert.equal(env.live.snapshot().pending, 1);
  await env.live.stop();
});

test('flush rejects an already aborted signal, invalid states, and overflow without changing capture', async () => {
  const request = deferred();
  const env = environment({ transcribe: () => request.promise });
  await assert.rejects(env.live.flush(), /Start listening/);
  await env.live.start();
  const controller = new AbortController();
  controller.abort();
  await assert.rejects(env.live.flush({ signal: controller.signal }), { name: 'AbortError' });
  assert.equal(env.natives.length, 1);
  await env.clock.advance(24000);
  assert.equal(env.live.snapshot().pending, 3);
  await assert.rejects(env.live.flush(), /Too much audio is pending/);
  assert.equal(env.natives.length, 3);
  assert.equal(env.streams[0].track.stops, 0);
  assert.equal(env.live.state, 'listening');
  env.live.cancel();
  request.resolve({ text: 'Late text' });
  await flush();
  await env.live.start();
  await env.live.pause();
  await assert.rejects(env.live.flush(), /Start listening/);
  env.live.dispose();
  await assert.rejects(env.live.flush(), /disposed/);
});

test('pause during a pending flush releases the microphone and does not change its speech boundary', async () => {
  const commit = deferred();
  const env = environment({ onTranscript: async () => { await commit.promise; } });
  await env.live.start();
  const barrier = env.live.flush();
  await flush();
  const paused = env.live.pause();
  assert.equal(env.streams[0].track.stops, 1);
  commit.resolve();
  assert.equal((await barrier).sequence, 1);
  await paused;
  assert.equal(env.live.state, 'paused');
  assert.equal(env.streams.length, 1);
  assert.equal(env.uploads.length, 2);
});

test('cancel aborts transport and rejects late transcript callbacks after a new run starts', async () => {
  const first = deferred(), calls = [];
  const env = environment({ transcribe: (blob, signal, segment) => {
    calls.push({ signal, segment });
    return calls.length === 1 ? first.promise : Promise.resolve({ text: 'New run only' });
  } });
  await env.live.start();
  const paused = env.live.pause();
  await flush();
  env.live.cancel();
  assert.equal(calls[0].signal.aborted, true);
  assert.equal((await paused).state, 'idle');
  await env.live.start();
  first.resolve({ text: 'Old run must not appear' });
  await flush();
  await env.live.stop();
  assert.deepEqual(env.transcripts.map(item => item.text), ['New run only']);
  assert.notEqual(calls[0].segment.runId, calls[1].segment.runId);
});

test('cancel also aborts the signal passed to an in-progress transcript commit', async () => {
  const commit = deferred();
  let signal;
  const env = environment({ onTranscript: async (text, segment, incomingSignal) => { signal = incomingSignal; await commit.promise; } });
  await env.live.start();
  const stopped = env.live.stop();
  await flush();
  assert.equal(signal.aborted, false);
  env.live.cancel();
  assert.equal(signal.aborted, true);
  assert.equal((await stopped).state, 'idle');
  commit.resolve();
  await flush();
  assert.equal(env.live.snapshot().pending, 0);
});

test('late permission resolution is stopped and cannot overwrite a restarted capture', async () => {
  const permissions = [];
  const env = environment({ mediaDevices: { getUserMedia: () => { const permission = deferred(); permissions.push(permission); return permission.promise; } } });
  const firstStart = env.live.start();
  env.live.cancel();
  const secondStart = env.live.start();
  const oldStream = makeStream(), newStream = makeStream();
  permissions[0].resolve(oldStream);
  assert.equal(await firstStart, false);
  assert.equal(oldStream.track.stops, 1);
  permissions[1].resolve(newStream);
  assert.equal(await secondStart, true);
  assert.equal(env.live.state, 'listening');
  assert.equal(newStream.track.stops, 0);
  await env.live.stop();
  assert.equal(newStream.track.stops, 1);
});

test('permission errors are visible and do not leave a phantom active session', async () => {
  const env = environment({ mediaDevices: { getUserMedia: async () => { throw Object.assign(new Error('Denied'), { name: 'NotAllowedError' }); } } });
  await assert.rejects(env.live.start(), /Microphone access was denied/);
  assert.equal(env.live.state, 'idle');
  assert.equal(env.live.snapshot().pending, 0);
  assert.equal(env.errors.length, 1);
});

test('session listening limit stops microphone and requires a new run', async () => {
  const env = environment({ maxSessionMs: 20000 });
  await env.live.start();
  await env.clock.advance(20000);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.streams[0].track.stops, 1);
  assert.equal(env.live.elapsedMs(), 20000);
  assert.match(env.live.snapshot().error, /time limit/);
  await assert.rejects(env.live.resume(), /time limit/);
  await env.live.stop();
  await env.live.start();
  assert.equal(env.live.elapsedMs(), 0);
  env.live.cancel();
});

test('delayed oversized chunks are bounded, retained for recovery and never uploaded as complete audio', async () => {
  const env = environment({ maxSegmentBytes: 10 });
  await env.live.start();
  env.natives[0].data('123456');
  env.natives[0].data('789012');
  await flush();
  const snapshot = env.live.snapshot();
  assert.equal(snapshot.state, 'paused');
  assert.equal(snapshot.failedSegment.blob.size, 6);
  assert.equal(snapshot.canRetry, false);
  assert.equal(env.uploads.length, 0);
  assert.equal(env.streams[0].track.stops, 1);
  assert.match(snapshot.error, /size limit/);
  await assert.rejects(env.live.retryPending(), /could not be finalized/);
  env.live.cancel();
});

test('stop event timeout retains available bytes and releases the microphone immediately', async () => {
  const env = environment();
  await env.live.start();
  env.natives[0].data('partial');
  env.natives[0].stop = function () { this.state = 'inactive'; };
  const stopping = env.live.stop();
  assert.equal(env.streams[0].track.stops, 1);
  await env.clock.advance(2500);
  const result = await stopping;
  assert.equal(result.state, 'paused');
  assert.equal(await result.failedSegment.blob.text(), 'partial');
  assert.equal(env.uploads.length, 0);
  env.live.cancel();
});

test('transport timeout aborts the request and leaves an explicitly retryable segment', async () => {
  let signal;
  const env = environment({ requestTimeoutMs: 1000, transcribe: (blob, incomingSignal) => { signal = incomingSignal; return new Promise(() => {}); } });
  await env.live.start();
  const stopping = env.live.stop();
  await flush();
  await env.clock.advance(1000);
  const result = await stopping;
  assert.equal(signal.aborted, true);
  assert.equal(result.canRetry, true);
  assert.match(result.error, /timed out/);
  env.live.cancel();
});

test('an empty provider transcript is not invented speech and still drains successfully', async () => {
  const env = environment({ transcribe: async () => ({ text: '  ' }) });
  await env.live.start();
  await env.live.stop();
  assert.equal(env.transcripts.length, 0);
  assert.equal(env.live.state, 'idle');
  assert.equal(env.live.snapshot().pending, 0);
});

test('an ended microphone pauses visibly and drains its finalized segment', async () => {
  const env = environment();
  await env.live.start();
  env.streams[0].track.disconnect();
  await flush();
  assert.equal(env.live.state, 'paused');
  assert.equal(env.transcripts.length, 1);
  assert.match(env.live.snapshot().error, /microphone disconnected/);
});

test('a rejected resume preserves the paused run for an explicit permission retry', async () => {
  const env = environment();
  await env.live.start();
  await env.clock.advance(1000);
  await env.live.pause();
  const runId = env.live.snapshot().runId;
  env.live.mediaDevices = { getUserMedia: async () => { throw Object.assign(new Error('Denied'), { name: 'NotAllowedError' }); } };
  await assert.rejects(env.live.resume(), /access was denied/);
  assert.equal(env.live.state, 'paused');
  assert.equal(env.live.snapshot().runId, runId);
  assert.equal(env.live.elapsedMs(), 1000);
  env.live.cancel();
});

test('cancelling from a state callback cannot start a recorder or leave a timer behind', async () => {
  let live;
  const env = environment({ onState: state => { if (state === 'listening') live.cancel(); } });
  live = env.live;
  assert.equal(await live.start(), false);
  assert.equal(live.state, 'idle');
  assert.equal(env.streams[0].track.stops, 1);
  assert.equal(env.natives.length, 0);
  assert.equal(env.clock.tasks.size, 0);
});
