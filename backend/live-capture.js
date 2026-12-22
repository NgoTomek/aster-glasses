const MIME_TYPES = ['audio/webm;codecs=opus', 'audio/webm', 'audio/mp4'];
const defaultNow = () => globalThis.performance?.now() ?? Date.now();
const errorOf = (error, fallback = 'Live listening was interrupted.') => {
  const result = new Error(String(error?.message || fallback).slice(0, 240));
  result.name = error?.name || 'Error';
  return result;
};

/** Independently finalized audio segments; no provider, storage, or credentials. */
export class LiveCapture {
  constructor({
    transcribe, onTranscript = () => {}, onSegment = () => {},
    onState = () => {}, onBacklog = () => {}, onError = () => {}, onLevel = () => {},
    mediaDevices = globalThis.navigator?.mediaDevices,
    MediaRecorderClass = globalThis.MediaRecorder,
    AudioContextClass = globalThis.AudioContext || globalThis.webkitAudioContext,
    now = defaultNow, wallNow = () => Date.now(),
    idFactory = () => globalThis.crypto.randomUUID(),
    setTimeoutFn = globalThis.setTimeout, clearTimeoutFn = globalThis.clearTimeout,
    setIntervalFn = globalThis.setInterval, clearIntervalFn = globalThis.clearInterval,
    segmentMs = 12000, maxPending = 3, maxSessionMs = 30 * 60 * 1000,
    maxSegmentBytes = 2 * 1024 * 1024, stopTimeoutMs = 2500, requestTimeoutMs = 120000,
  } = {}) {
    if (typeof transcribe !== 'function') throw new TypeError('Provide a transcribe function.');
    Object.assign(this, { transcribe, onTranscript, onSegment, onState, onBacklog, onError, onLevel,
      mediaDevices, MediaRecorderClass, AudioContextClass, now, wallNow, idFactory,
      setTimeoutFn, clearTimeoutFn, setIntervalFn, clearIntervalFn,
      segmentMs, maxPending, maxSessionMs, maxSegmentBytes, stopTimeoutMs, requestTimeoutMs });
    for (const name of ['segmentMs', 'maxPending', 'maxSessionMs', 'maxSegmentBytes', 'stopTimeoutMs', 'requestTimeoutMs']) {
      if (!Number.isFinite(this[name]) || this[name] <= 0) throw new TypeError(`${name} must be positive.`);
    }
    this.maxPending = Math.max(1, Math.min(3, Math.floor(maxPending)));
    this.maxSessionMs = Math.min(maxSessionMs, 30 * 60 * 1000);
    this.maxSegmentBytes = Math.min(maxSegmentBytes, 2 * 1024 * 1024);
    this.state = 'idle';
    this._run = null;
    this._captureGeneration = 0;
    this._disposed = false;
  }

  snapshot() {
    const run = this._run;
    const failed = run?.entries.find(entry => entry.state === 'failed');
    return { state: this.state, runId: run?.id || null, pending: run?.entries.length || 0,
      error: run?.error || '', elapsedMs: this.elapsedMs(), listening: Boolean(run?.stream),
      canRetry: Boolean(failed && !failed.captureError && !run.pumping),
      failedSegment: failed ? this._metadata(failed) : null };
  }

  elapsedMs() {
    const run = this._run;
    return run ? Math.max(0, run.elapsed + (run.activeSince === null ? 0 : this.now() - run.activeSince)) : 0;
  }

  async start() {
    if (this._disposed) throw new Error('This live capture has been disposed.');
    if (this.state !== 'idle' || this._run?.entries.length) throw new Error('Finish or cancel the current live capture first.');
    this._run = { id: this.idFactory(), entries: [], sequence: 0, elapsed: 0, activeSince: null,
      stream: null, active: null, listeners: [], desired: 'paused', error: '', pumping: false, waiters: [], flushWaiters: [] };
    return this._acquire(this._run);
  }

  async resume() {
    if (this._disposed) throw new Error('This live capture has been disposed.');
    const run = this._run;
    if (this.state !== 'paused' || !run || run.entries.length || run.pumping) {
      throw new Error('Wait for pending audio to finish, or retry it, before resuming.');
    }
    if (run.elapsed >= this.maxSessionMs) throw new Error('The listening time limit was reached. Finish this capture, then start a new one.');
    run.error = '';
    return this._acquire(run);
  }

  async _acquire(run) {
    if (!this.mediaDevices?.getUserMedia || !this.MediaRecorderClass) {
      const error = new Error('Live microphone recording is not supported here. Use a supported browser on HTTPS or localhost.');
      this._notifyError(run, error);
      throw error;
    }
    const generation = ++this._captureGeneration;
    this._setState('requesting');
    let stream;
    try {
      stream = await this.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true }, video: false });
      if (this._run !== run || generation !== this._captureGeneration || this._disposed) {
        this._stopTracks(stream);
        return false;
      }
      if (!stream.getAudioTracks().some(track => track.readyState !== 'ended')) throw new Error('No active microphone was available.');
      run.stream = stream;
      run.activeSince = this.now();
      run.desired = 'paused';
      for (const track of stream.getAudioTracks()) {
        const ended = () => {
          if (this._run === run && run.stream === stream && this.state === 'listening') {
            this._halt(run, 'paused');
            this._notifyError(run, new Error('The microphone disconnected. Captured segments are being kept.'));
          }
        };
        track.addEventListener?.('ended', ended);
        run.listeners.push([track, ended]);
      }
      this._setState('listening');
      if (this._run !== run || generation !== this._captureGeneration || !run.stream) return false;
      if (!this._beginSegment(run)) return false;
      if (this._run !== run || generation !== this._captureGeneration || !run.stream) return false;
      this._startMeter(run);
      run.sessionTimer = this.setTimeoutFn(() => {
        if (this._run !== run || !run.stream) return;
        this._halt(run, 'paused');
        this._notifyError(run, new Error('The live listening time limit was reached. Finish this capture before starting another.'));
      }, Math.max(1, this.maxSessionMs - this.elapsedMs()));
      return true;
    } catch (cause) {
      if (this._run !== run || generation !== this._captureGeneration || this._disposed) {
        this._stopTracks(stream);
        return false;
      }
      const ownedStream = run.stream;
      this._releaseMic(run);
      if (stream && ownedStream !== stream) this._stopTracks(stream);
      this._setState(run.entries.length || run.sequence || run.elapsed ? 'paused' : 'idle');
      const error = ['NotAllowedError', 'PermissionDeniedError', 'SecurityError'].includes(cause?.name)
        ? new Error('Microphone access was denied. Allow it in your browser, then try again.') : errorOf(cause);
      this._notifyError(run, error);
      throw error;
    }
  }

  pause() { return this._drain('paused'); }
  stop() { return this._drain('idle'); }
  finish() { return this.stop(); }

  /** Finalize speech captured so far; keep listening while its commits finish.
   * Aborting the optional signal cancels only this barrier, not live capture.
   */
  async flush({ signal } = {}) {
    if (signal?.aborted) throw Object.assign(new Error('Waiting for recent speech was cancelled.'), { name: 'AbortError' });
    if (this._disposed) throw new Error('This live capture has been disposed.');
    const run = this._run, entry = run?.active;
    if (this.state !== 'listening' || !run?.stream || !entry || entry.stopping || entry.finalized) {
      throw new Error('Start listening before including the latest speech.');
    }
    if (run.entries.length >= this.maxPending) {
      throw new Error('Too much audio is pending to include the latest speech yet. Wait for transcription to catch up.');
    }
    const pending = new Promise((resolve, reject) => {
      const waiter = { entry, resolve, reject, signal };
      waiter.cancel = () => this._finishFlush(run, waiter,
        Object.assign(new Error('Waiting for recent speech was cancelled.'), { name: 'AbortError' }));
      run.flushWaiters.push(waiter);
      signal?.addEventListener('abort', waiter.cancel, { once: true });
      // A manual boundary replaces the old timer, just like a normal rotation.
      this.clearTimeoutFn(run.rotationTimer);
      this._rotate(run, entry);
      if (this._run === run && !entry.stopping && !entry.finalized) {
        this._finishFlush(run, waiter, new Error('The latest speech could not be finalized. Try again when listening is ready.'));
      }
      this._settleFlushes(run);
    });
    return pending;
  }

  _drain(desired) {
    const run = this._run;
    if (!run) return Promise.resolve(this.snapshot());
    ++this._captureGeneration;
    this._halt(run, desired);
    return this._wait(run);
  }

  async retryPending() {
    const run = this._run;
    const failed = run?.entries.find(entry => entry.state === 'failed');
    if (!failed || run.pumping || run.stream) throw new Error('There is no failed segment ready to retry.');
    if (failed.captureError) throw new Error('This audio segment could not be finalized. Keep any recoverable audio, then cancel this capture.');
    run.error = '';
    run.desired = 'paused';
    failed.state = 'queued';
    this._setState('draining');
    this._pump(run);
    return this._wait(run);
  }

  cancel() {
    const run = this._run;
    ++this._captureGeneration;
    this._run = null;
    if (run) {
      this._rejectFlushes(run, Object.assign(new Error('Live listening was cancelled.'), { name: 'AbortError' }));
      for (const entry of run.entries) {
        entry.controller?.abort();
        this.clearTimeoutFn(entry.stopTimer);
        this._detach(entry);
        try { if (entry.recorder.state !== 'inactive') entry.recorder.stop(); } catch {}
      }
      this._releaseMic(run);
    }
    this._setState('idle');
    const snapshot = this.snapshot();
    for (const resolve of run?.waiters || []) resolve(snapshot);
    this._emitBacklog();
    return snapshot;
  }

  dispose() { this._disposed = true; return this.cancel(); }

  _beginSegment(run) {
    if (this._run !== run || !run.stream || run.entries.length >= this.maxPending) return false;
    const options = { audioBitsPerSecond: 64000 };
    if (typeof this.MediaRecorderClass.isTypeSupported === 'function') {
      const mimeType = MIME_TYPES.find(type => this.MediaRecorderClass.isTypeSupported(type));
      if (mimeType) options.mimeType = mimeType;
    }
    const recorder = new this.MediaRecorderClass(run.stream, options);
    const stamp = new Date(this.wallNow()).toISOString();
    const entry = { recorder, state: 'capturing', chunks: [], bytes: 0, finalized: false, stopping: false,
      announced: false, transcribed: false, captureError: null,
      segment: { id: this.idFactory(), runId: run.id, sequence: ++run.sequence,
        startMs: Math.round(this.elapsedMs()), endMs: null, durationMs: null,
        createdAt: stamp, startedAt: stamp, endedAt: null, mimeType: recorder.mimeType || options.mimeType || '' } };
    recorder.ondataavailable = event => {
      if (this._run !== run || entry.finalized || entry.captureError || !event.data?.size) return;
      if (entry.bytes + event.data.size > this.maxSegmentBytes) {
        entry.captureError = new Error('A delayed audio segment exceeded the size limit. Available audio is retained; live listening has paused.');
        this._halt(run, 'paused');
        this._notifyError(run, entry.captureError, entry);
        return;
      }
      entry.chunks.push(event.data);
      entry.bytes += event.data.size;
      if (entry.bytes >= this.maxSegmentBytes * 0.95 && run.stream) {
        this._halt(run, 'paused');
        this._notifyError(run, new Error('The audio segment is near its size limit. Live listening paused to finish it safely.'), entry);
      }
    };
    recorder.onstop = () => {
      if (this._run !== run || entry.finalized) return;
      if (!entry.stopping) {
        this._halt(run, 'paused');
        this._notifyError(run, new Error('The browser ended audio capture. Captured segments are being kept.'), entry);
      }
      this._finalize(run, entry);
    };
    recorder.onerror = event => {
      if (this._run !== run || entry.finalized) return;
      entry.captureError = errorOf(event.error, 'The browser could not encode this audio segment.');
      this._halt(run, 'paused');
      this._notifyError(run, entry.captureError, entry);
    };
    run.entries.push(entry);
    run.active = entry;
    try {
      // Timeslices only bound retained bytes. Only the complete stopped recording is uploaded.
      recorder.start(1000);
    } catch (error) {
      run.entries = run.entries.filter(candidate => candidate !== entry);
      run.active = null;
      this._detach(entry);
      throw error;
    }
    this._emitBacklog();
    if (this._run !== run || !run.stream || entry.finalized) return false;
    run.rotationTimer = this.setTimeoutFn(() => this._rotate(run, entry), this.segmentMs);
    return true;
  }

  _rotate(run, entry) {
    if (this._run !== run || this.state !== 'listening' || run.active !== entry) return;
    if (this.elapsedMs() >= this.maxSessionMs) {
      this._halt(run, 'paused');
      this._notifyError(run, new Error('The live listening time limit was reached. Finish this capture before starting another.'));
      return;
    }
    if (run.entries.length >= this.maxPending) {
      this._halt(run, 'paused');
      this._notifyError(run, new Error('Transcription is catching up. Listening paused without discarding captured audio. Resume after pending segments finish.'));
      return;
    }
    try {
      // Brief overlap reduces boundary gaps; this is not sample-continuous recording.
      if (!this._beginSegment(run)) return;
      this._stopEntry(run, entry);
    } catch (error) {
      run.active = entry;
      this._halt(run, 'paused');
      this._notifyError(run, errorOf(error));
    }
  }

  _stopEntry(run, entry) {
    if (!entry || entry.stopping || entry.finalized) return;
    entry.stopping = true;
    entry.state = 'finalizing';
    entry.segment.endMs = Math.round(this.elapsedMs());
    entry.segment.durationMs = Math.max(0, entry.segment.endMs - entry.segment.startMs);
    entry.segment.endedAt = new Date(this.wallNow()).toISOString();
    entry.stopTimer = this.setTimeoutFn(() => {
      if (this._run !== run || entry.finalized) return;
      entry.captureError = new Error('The browser did not finalize an audio segment. Available audio is retained for recovery.');
      this._halt(run, 'paused');
      this._notifyError(run, entry.captureError, entry);
      this._finalize(run, entry);
    }, this.stopTimeoutMs);
    try { if (entry.recorder.state !== 'inactive') entry.recorder.stop(); }
    catch (error) {
      entry.captureError = errorOf(error);
      this._notifyError(run, entry.captureError, entry);
      this._finalize(run, entry);
    }
  }

  _finalize(run, entry) {
    if (this._run !== run || entry.finalized) return;
    entry.finalized = true;
    this.clearTimeoutFn(entry.stopTimer);
    this._detach(entry);
    entry.segment.blob = new Blob(entry.chunks, { type: entry.segment.mimeType });
    entry.chunks = [];
    entry.state = entry.captureError ? 'failed' : 'queued';
    if (run.active === entry) run.active = null;
    if (!entry.segment.blob.size && !entry.captureError) run.entries = run.entries.filter(candidate => candidate !== entry);
    if (entry.captureError) this._notifyError(run, entry.captureError, entry);
    this._settleFlushes(run);
    this._emitBacklog();
    this._pump(run);
    this._settle(run);
  }

  _halt(run, desired) {
    if (this._run !== run) return;
    run.desired = desired;
    this._setState('draining');
    this.clearTimeoutFn(run.rotationTimer);
    this.clearTimeoutFn(run.sessionTimer);
    this._stopEntry(run, run.active);
    // This runs synchronously, before waiting for encoder events or uploads.
    this._releaseMic(run);
    this._pump(run);
    this._settle(run);
  }

  async _pump(run) {
    if (this._run !== run || run.pumping) return;
    run.pumping = true;
    try {
      while (this._run === run) {
        const entry = run.entries[0];
        if (!entry || entry.state !== 'queued') break;
        try {
          entry.state = 'uploading';
          if (!entry.controller || entry.controller.signal.aborted) entry.controller = new AbortController();
          this._emitBacklog();
          if (!entry.announced) {
            await this.onSegment(this._metadata(entry), entry.controller.signal);
            if (this._run !== run) return;
            entry.announced = true;
          }
          if (!entry.transcribed) {
            const response = await this._transcribe(entry);
            if (this._run !== run) return;
            const text = typeof response === 'string' ? response : response?.text;
            if (typeof text !== 'string') throw new Error('The transcription service returned no transcript. Retry this segment.');
            if (text.length > 40000) throw new Error('The transcription was too large. The audio segment has been kept.');
            entry.text = text.trim();
            entry.transcribed = true;
          }
          entry.state = 'committing';
          // Empty provider text is silence, not a fabricated utterance.
          if (entry.text) await this.onTranscript(entry.text, this._metadata(entry), entry.controller.signal);
          if (this._run !== run) return;
          entry.controller = null;
          run.entries.shift();
          this._settleFlushes(run);
          this._emitBacklog();
        } catch (cause) {
          if (this._run !== run) return;
          entry.state = 'failed';
          this._halt(run, 'paused');
          this._notifyError(run, errorOf(cause, 'Transcription failed. The audio segment is retained for retry.'), entry);
          break;
        }
      }
    } finally {
      run.pumping = false;
      if (this._run === run) { this._emitBacklog(); this._settle(run); }
    }
  }

  async _transcribe(entry) {
    const controller = entry.controller;
    let timeout, abortListener;
    const interrupted = new Promise((_, reject) => {
      abortListener = () => reject(Object.assign(new Error('Transcription was cancelled.'), { name: 'AbortError' }));
      controller.signal.addEventListener('abort', abortListener, { once: true });
      timeout = this.setTimeoutFn(() => {
        reject(new Error('Transcription timed out. The audio segment is retained for retry.'));
        controller.abort();
      }, this.requestTimeoutMs);
    });
    try {
      return await Promise.race([Promise.resolve().then(() => {
        if (controller.signal.aborted) throw Object.assign(new Error('Transcription was cancelled.'), { name: 'AbortError' });
        return this.transcribe(entry.segment.blob, controller.signal, this._metadata(entry));
      }), interrupted]);
    } finally {
      this.clearTimeoutFn(timeout);
      controller.signal.removeEventListener('abort', abortListener);
    }
  }

  _wait(run) {
    return new Promise(resolve => { run.waiters.push(resolve); this._settle(run); });
  }

  _finishFlush(run, waiter, error) {
    const index = run.flushWaiters.indexOf(waiter);
    if (index < 0) return;
    run.flushWaiters.splice(index, 1);
    waiter.signal?.removeEventListener('abort', waiter.cancel);
    if (error) waiter.reject(error);
    else {
      const segment = waiter.entry.segment;
      waiter.resolve({ runId: run.id, sequence: segment.sequence, segmentId: segment.id,
        endMs: segment.endMs, endedAt: segment.endedAt });
    }
  }

  _settleFlushes(run) {
    if (this._run !== run) return;
    for (const waiter of [...run.flushWaiters]) {
      if (!run.entries.some(entry => entry.segment.sequence <= waiter.entry.segment.sequence)) this._finishFlush(run, waiter);
    }
  }

  _rejectFlushes(run, error) {
    for (const waiter of [...run.flushWaiters]) this._finishFlush(run, waiter, error);
  }

  _settle(run) {
    if (this._run !== run || run.stream || this.state === 'requesting' || run.pumping) return;
    if (run.entries.some(entry => ['capturing', 'finalizing'].includes(entry.state))) return;
    const failed = run.entries.some(entry => entry.state === 'failed');
    if (run.entries.length && !failed) return;
    this._setState(failed ? 'paused' : run.desired);
    const snapshot = this.snapshot();
    for (const resolve of run.waiters.splice(0)) resolve(snapshot);
  }

  _releaseMic(run) {
    this.clearTimeoutFn(run.rotationTimer);
    this.clearTimeoutFn(run.sessionTimer);
    if (run.activeSince !== null) {
      run.elapsed += Math.max(0, this.now() - run.activeSince);
      run.activeSince = null;
    }
    for (const [track, listener] of run.listeners) track.removeEventListener?.('ended', listener);
    run.listeners = [];
    const stream = run.stream;
    run.stream = null;
    this._stopTracks(stream);
    this._stopMeter(run);
  }

  _startMeter(run) {
    if (!this.AudioContextClass || !run.stream) return;
    try {
      run.audioContext = new this.AudioContextClass();
      const analyser = run.audioContext.createAnalyser();
      analyser.fftSize = 256;
      run.audioSource = run.audioContext.createMediaStreamSource(run.stream);
      run.audioSource.connect(analyser);
      Promise.resolve(run.audioContext.resume?.()).catch(() => {});
      const samples = new Uint8Array(analyser.fftSize);
      run.meterTimer = this.setIntervalFn(() => {
        if (this._run !== run || !run.stream) return;
        analyser.getByteTimeDomainData(samples);
        const power = samples.reduce((sum, sample) => sum + ((sample - 128) / 128) ** 2, 0) / samples.length;
        this._call('onLevel', Math.min(1, Math.sqrt(power) * 3));
      }, 80);
      run.meterTimer?.unref?.();
    } catch { this._stopMeter(run); }
  }

  _stopMeter(run) {
    this.clearIntervalFn(run.meterTimer);
    try { run.audioSource?.disconnect(); } catch {}
    try { Promise.resolve(run.audioContext?.close()).catch(() => {}); } catch {}
    run.audioContext = null;
    run.audioSource = null;
    this._call('onLevel', 0);
  }

  _metadata(entry) { return { ...entry.segment }; }
  _detach(entry) { entry.recorder.ondataavailable = entry.recorder.onstop = entry.recorder.onerror = null; }
  _stopTracks(stream) { for (const track of stream?.getTracks() || []) { try { track.stop(); } catch {} } }
  _notifyError(run, error, entry) {
    if (this._run !== run) return;
    run.error = error.message.slice(0, 240);
    this._rejectFlushes(run, errorOf(error));
    try { this.onError(error, entry ? this._metadata(entry) : undefined); } catch {}
    this._emitBacklog();
  }
  _setState(state) {
    const changed = this.state !== state;
    this.state = state;
    if (changed) this._call('onState', state, this.snapshot());
  }
  _emitBacklog() { this._call('onBacklog', this.snapshot()); }
  _call(name, ...args) {
    try { Promise.resolve(this[name](...args)).catch(() => {}); } catch {}
  }
}
