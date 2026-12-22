import test from 'node:test';
import assert from 'node:assert/strict';
import { Recorder } from '../recorder.js';

class FakeTrack extends EventTarget {
  readyState = 'live';
  stops = 0;
  stop() { this.readyState = 'ended'; this.stops++; }
  disconnect() { this.readyState = 'ended'; this.dispatchEvent(new Event('ended')); }
}

class FakeMediaRecorder {
  static instances = [];
  static isTypeSupported(type) { return type === 'audio/webm;codecs=opus'; }
  state = 'inactive';
  finalChunk = 'tail';
  constructor(stream, options) {
    this.stream = stream;
    this.mimeType = options.mimeType;
    FakeMediaRecorder.instances.push(this);
  }
  start(timeslice) { this.timeslice = timeslice; this.state = 'recording'; }
  pause() { this.state = 'paused'; }
  resume() { this.state = 'recording'; }
  chunk(text) { this.ondataavailable?.({ data: new Blob([text], { type: this.mimeType }) }); }
  stop() {
    this.state = 'inactive';
    queueMicrotask(() => {
      this.chunk(this.finalChunk);
      this.onstop?.();
    });
  }
}

function setup(overrides = {}) {
  const track = new FakeTrack();
  const stream = { getTracks: () => [track], getAudioTracks: () => [track] };
  const states = [], errors = [], results = [], chunks = [];
  let time = 0;
  const recorder = new Recorder({
    mediaDevices: { getUserMedia: async () => stream },
    MediaRecorderClass: FakeMediaRecorder, AudioContextClass: null,
    now: () => time,
    onState: state => states.push(state), onError: error => errors.push(error),
    onComplete: result => results.push(result), onChunk: chunk => chunks.push(chunk),
    ...overrides,
  });
  return { recorder, track, stream, states, errors, results, chunks,
    setTime: value => { time = value; },
    native: () => FakeMediaRecorder.instances.at(-1),
  };
}

test('records actual chunks, includes final data, releases microphone and completes once', async () => {
  const env = setup();
  assert.equal(await env.recorder.start(), true);
  assert.equal(env.native().timeslice, 1000);
  env.native().chunk('hello');
  env.setTime(1500);
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), 'hellotail');
  assert.equal(result.mimeType, 'audio/webm;codecs=opus');
  assert.equal(result.durationMs, 1500);
  assert.equal(env.track.stops, 1);
  assert.equal(env.chunks.length, 2);
  assert.deepEqual(env.states, ['requesting', 'recording', 'stopping', 'idle']);
  assert.deepEqual(env.errors, []);
  assert.equal(await env.recorder.stop(), result);
  assert.equal(env.results.length, 1);
});

test('elapsed time excludes a pause and remains stable after stopping', async () => {
  const env = setup();
  await env.recorder.start();
  env.setTime(1200);
  assert.equal(env.recorder.pause(), true);
  env.setTime(7000);
  assert.equal(env.recorder.elapsedMs(), 1200);
  assert.equal(env.recorder.resume(), true);
  env.setTime(8000);
  assert.equal(env.recorder.elapsedMs(), 2200);
  const result = await env.recorder.stop();
  env.setTime(20000);
  assert.equal(result.durationMs, 2200);
  assert.equal(env.recorder.elapsedMs(), 2200);
});

test('permission denial reports an actionable error and returns to idle', async () => {
  const denied = new Error('permission denied');
  denied.name = 'NotAllowedError';
  const env = setup({ mediaDevices: { getUserMedia: async () => { throw denied; } } });
  await assert.rejects(env.recorder.start(), /Microphone access was denied/);
  assert.equal(env.recorder.state, 'idle');
  assert.equal(env.errors.length, 1);
  assert.equal(env.results.length, 0);
});

test('unsupported browsers report an error without requesting a microphone', async () => {
  const env = setup({ MediaRecorderClass: null });
  await assert.rejects(env.recorder.start(), /not supported/);
  assert.equal(env.errors.length, 1);
  assert.equal(env.recorder.state, 'idle');
});

test('an input disconnect preserves partial recording and notifies the caller', async () => {
  const env = setup();
  await env.recorder.start();
  env.native().chunk('partial');
  env.setTime(300);
  env.track.disconnect();
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), 'partialtail');
  assert.equal(result.durationMs, 300);
  assert.match(env.errors[0].message, /microphone disconnected/);
  assert.equal(env.errors.length, 1);
  assert.equal(env.results.length, 1);
  assert.equal(env.track.stops, 1);
});

test('automatic size stop retains whole chunks within the cap and completes once', async () => {
  const env = setup({ maxBytes: 10 });
  await env.recorder.start();
  env.native().finalChunk = '';
  env.native().chunk('123456');
  env.native().chunk('7890');
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), '1234567890');
  assert.equal(result.blob.size, 10);
  assert.match(env.errors[0].message, /size limit/);
  assert.equal(env.errors.length, 1);
  assert.equal(env.results.length, 1);
});

test('a delayed oversized browser chunk cannot push retained audio over the cap', async () => {
  const env = setup({ maxBytes: 10 });
  await env.recorder.start();
  env.native().finalChunk = '';
  env.native().chunk('kept');
  env.native().chunk('this chunk is too large');
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), 'kept');
  assert.equal(env.errors.length, 1);
  assert.equal(env.chunks.length, 1);
});

test('disposing during permission acquisition stops late-arriving microphone tracks', async () => {
  let provideStream;
  const env = setup({ mediaDevices: { getUserMedia: () => new Promise(resolve => { provideStream = resolve; }) } });
  const start = env.recorder.start();
  assert.equal(env.recorder.state, 'requesting');
  await env.recorder.dispose();
  provideStream(env.stream);
  assert.equal(await start, false);
  assert.equal(env.track.stops, 1);
  assert.equal(env.recorder.state, 'idle');
  assert.equal(env.results.length, 0);
  assert.equal(env.errors.length, 0);
  await assert.rejects(env.recorder.start(), /disposed/);
});

test('disposing an active recording finalizes its available audio', async () => {
  const env = setup();
  await env.recorder.start();
  env.native().chunk('save');
  const result = await env.recorder.dispose();
  assert.equal(await result.blob.text(), 'savetail');
  assert.equal(env.results.length, 1);
  assert.equal(env.track.stops, 1);
});

test('chunk persistence rejection reports an error without blocking audio capture', async () => {
  const env = setup({ onChunk: async () => { throw new Error('Local storage is full.'); } });
  await env.recorder.start();
  env.native().chunk('audio');
  await Promise.resolve();
  assert.equal(env.recorder.state, 'recording');
  assert.match(env.errors[0].message, /storage is full/);
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), 'audiotail');
});

test('native spontaneous stop reports an interruption and retains audio', async () => {
  const env = setup();
  await env.recorder.start();
  env.native().chunk('saved');
  env.native().state = 'inactive';
  env.native().onstop();
  assert.equal(env.recorder.state, 'idle');
  assert.match(env.errors[0].message, /ended unexpectedly/);
  assert.equal(await env.results[0].blob.text(), 'saved');
  assert.equal(env.track.stops, 1);
});

test('a missing native stop event recovers existing chunks after a bounded wait', async () => {
  let timeout;
  const env = setup({ setTimeoutFn: callback => { timeout = callback; return 1; }, clearTimeoutFn: () => {} });
  await env.recorder.start();
  env.native().chunk('recovered');
  env.native().stop = function () { this.state = 'inactive'; };
  const stopping = env.recorder.stop();
  timeout();
  const result = await stopping;
  assert.equal(await result.blob.text(), 'recovered');
  assert.match(env.errors[0].message, /did not finish recording normally/);
  assert.equal(env.track.stops, 1);
  assert.equal(env.results.length, 1);
});

test('concurrent stops share completion and release the microphone only once', async () => {
  const env = setup();
  await env.recorder.start();
  const first = env.recorder.stop();
  const second = env.recorder.stop();
  assert.equal(first, second);
  await first;
  assert.equal(env.results.length, 1);
  assert.equal(env.track.stops, 1);
});

test('a native recording error preserves final browser data and reports the error', async () => {
  const env = setup();
  await env.recorder.start();
  env.native().chunk('before');
  env.native().onerror({ error: new Error('The audio encoder failed.') });
  const result = await env.recorder.stop();
  assert.equal(await result.blob.text(), 'beforetail');
  assert.match(env.errors[0].message, /encoder failed/);
  assert.equal(env.results.length, 1);
});

test('a recorder startup failure releases an already-acquired microphone', async () => {
  class BrokenRecorder extends FakeMediaRecorder {
    start() { throw new Error('Encoder unavailable'); }
  }
  const env = setup({ MediaRecorderClass: BrokenRecorder });
  await assert.rejects(env.recorder.start(), /Encoder unavailable/);
  assert.equal(env.track.stops, 1);
  assert.equal(env.recorder.state, 'idle');
  assert.equal(env.errors.length, 1);
  assert.equal(env.results.length, 0);
});
