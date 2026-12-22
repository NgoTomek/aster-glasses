const DEFAULT_MAX_BYTES = 19 * 1024 * 1024;
const MIME_TYPES = ['audio/webm;codecs=opus', 'audio/webm', 'audio/mp4'];

/** A local microphone recorder. Audio is never sent anywhere by this module. */
export class Recorder {
  constructor({
    onState = () => {}, onLevel = () => {}, onChunk = () => {},
    onError = () => {}, onComplete = () => {},
    mediaDevices = globalThis.navigator?.mediaDevices,
    MediaRecorderClass = globalThis.MediaRecorder,
    AudioContextClass = globalThis.AudioContext || globalThis.webkitAudioContext,
    now = () => globalThis.performance?.now() ?? Date.now(),
    setTimeoutFn = globalThis.setTimeout, clearTimeoutFn = globalThis.clearTimeout,
    setIntervalFn = globalThis.setInterval, clearIntervalFn = globalThis.clearInterval,
    maxBytes = DEFAULT_MAX_BYTES, stopTimeoutMs = 5000,
  } = {}) {
    Object.assign(this, { onState, onLevel, onChunk, onError, onComplete,
      mediaDevices, MediaRecorderClass, AudioContextClass, now,
      setTimeoutFn, clearTimeoutFn, setIntervalFn, clearIntervalFn, stopTimeoutMs });
    this.maxBytes = Number.isFinite(maxBytes) && maxBytes > 0 ? maxBytes : DEFAULT_MAX_BYTES;
    this.state = 'idle';
    this._generation = 0;
    this._disposed = false;
    this._session = null;
    this._lastResult = null;
  }

  async start() {
    if (this._disposed) throw new Error('This recorder has been disposed.');
    if (this.state !== 'idle') throw new Error('A recording is already in progress.');
    if (!this.mediaDevices?.getUserMedia || !this.MediaRecorderClass) {
      const error = new Error('Microphone recording is not supported here. Open this page in a supported browser using HTTPS or localhost.');
      this._report(error);
      throw error;
    }
    const generation = ++this._generation;
    this._lastResult = null;
    this._setState('requesting');
    let stream;
    try {
      stream = await this.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true }, video: false,
      });
      if (generation !== this._generation || this._disposed) {
        this._stopTracks(stream);
        return false;
      }
      const options = { audioBitsPerSecond: 64000 };
      if (typeof this.MediaRecorderClass.isTypeSupported === 'function') {
        const mimeType = MIME_TYPES.find(type => this.MediaRecorderClass.isTypeSupported(type));
        if (mimeType) options.mimeType = mimeType;
      }
      const recorder = new this.MediaRecorderClass(stream, options);
      const session = {
        stream, recorder, chunks: [], bytes: 0, elapsed: 0, activeSince: null,
        mimeType: recorder.mimeType || options.mimeType || '',
        finished: false, limitReported: false, trackListeners: [], stopPromise: null,
      };
      this._session = session;
      recorder.ondataavailable = event => this._receiveChunk(session, event.data);
      recorder.onstop = () => {
        if (!session.stopPromise && !session.finished) {
          this._report(new Error('Audio recording ended unexpectedly. Your captured audio has been kept.'));
        }
        this._finish(session);
      };
      recorder.onerror = event => {
        if (session.finished) return;
        this._report(event.error || new Error('Audio recording was interrupted. Your captured audio is being kept.'));
        void this.stop();
      };
      for (const track of stream.getAudioTracks()) {
        const ended = () => {
          if (this._session !== session || !['recording', 'paused'].includes(this.state)) return;
          this._report(new Error('The microphone disconnected. Your captured audio has been kept.'));
          void this.stop();
        };
        track.addEventListener?.('ended', ended);
        session.trackListeners.push([track, ended]);
      }
      if (!stream.getAudioTracks().some(track => track.readyState !== 'ended')) {
        throw new Error('No active microphone was available. Please reconnect it and try again.');
      }
      recorder.start(1000);
      session.activeSince = this.now();
      this._setState('recording');
      if (this.state === 'recording') this._startMeter(session);
      return true;
    } catch (cause) {
      if (generation !== this._generation || this._disposed) {
        this._stopTracks(stream);
        return false;
      }
      if (this._session) this._release(this._session);
      else this._stopTracks(stream);
      this._session = null;
      this._setState('idle');
      const denied = ['NotAllowedError', 'PermissionDeniedError', 'SecurityError'].includes(cause?.name);
      const error = denied
        ? new Error('Microphone access was denied. Allow microphone access in your browser, then try again.', { cause })
        : cause instanceof Error ? cause : new Error('Could not start the microphone.');
      this._report(error);
      throw error;
    }
  }

  pause() {
    if (this.state !== 'recording') return false;
    try {
      this._session.recorder.pause();
      this._freezeElapsed(this._session);
      this._setState('paused');
      this._call('onLevel', 0);
      return true;
    } catch (error) { this._report(error); return false; }
  }

  resume() {
    if (this.state !== 'paused') return false;
    try {
      this._session.recorder.resume();
      this._session.activeSince = this.now();
      this._setState('recording');
      return true;
    } catch (error) { this._report(error); return false; }
  }

  elapsedMs() {
    const session = this._session;
    if (!session) return this._lastResult?.durationMs || 0;
    return Math.max(0, session.elapsed + (session.activeSince === null ? 0 : this.now() - session.activeSince));
  }

  stop() {
    if (this.state === 'requesting') {
      ++this._generation;
      this._setState('idle');
      return Promise.resolve(this._emptyResult());
    }
    const session = this._session;
    if (!session) return Promise.resolve(this._lastResult || this._emptyResult());
    if (session.stopPromise) return session.stopPromise;
    session.stopPromise = new Promise(resolve => { session.resolveStop = resolve; });
    this._freezeElapsed(session);
    this._setState('stopping');
    this._stopMeter(session);
    session.stopTimer = this.setTimeoutFn(() => {
      this._report(new Error('The browser did not finish recording normally. Available audio has been kept.'));
      this._finish(session);
    }, this.stopTimeoutMs);
    try {
      // An interrupted recorder can already be inactive with final data/stop events queued.
      if (session.recorder.state !== 'inactive') session.recorder.stop();
    } catch (error) {
      this._report(error);
      this._finish(session);
    }
    return session.stopPromise;
  }

  dispose() {
    this._disposed = true;
    return this.stop();
  }

  _receiveChunk(session, blob) {
    if (session.finished || session.limitDiscarding || !blob?.size) return;
    // Keep whole chunks: truncating an encoded chunk can make retained audio unplayable.
    // Stop below the hard cap to leave room for the recorder's final metadata/chunk.
    const exceedsLimit = session.bytes + blob.size > this.maxBytes;
    if (exceedsLimit) session.limitDiscarding = true;
    if (!exceedsLimit) {
      session.chunks.push(blob);
      session.bytes += blob.size;
      if (!session.mimeType && blob.type) session.mimeType = blob.type;
      this._call('onChunk', blob);
    }
    if (exceedsLimit || session.bytes >= this.maxBytes * 0.95) {
      if (!session.limitReported) {
        session.limitReported = true;
        this._report(new Error('This recording reached the local audio size limit. The audio captured within the limit has been kept; start a new recording to continue.'));
      }
      if (this._session === session && ['recording', 'paused'].includes(this.state)) void this.stop();
    }
  }

  _finish(session) {
    if (session.finished) return;
    session.finished = true;
    this._freezeElapsed(session);
    const result = {
      blob: new Blob(session.chunks, { type: session.mimeType }),
      mimeType: session.mimeType,
      durationMs: Math.round(Math.max(0, session.elapsed)),
    };
    this._release(session);
    if (this._session === session) {
      this._session = null;
      this._lastResult = result;
      this._setState('idle');
    }
    this._call('onComplete', result);
    session.resolveStop?.(result);
  }

  _freezeElapsed(session) {
    if (session.activeSince !== null) {
      session.elapsed += Math.max(0, this.now() - session.activeSince);
      session.activeSince = null;
    }
  }

  _release(session) {
    if (session.stopTimer !== undefined) this.clearTimeoutFn(session.stopTimer);
    this._stopMeter(session);
    for (const [track, listener] of session.trackListeners) track.removeEventListener?.('ended', listener);
    session.recorder.ondataavailable = null;
    session.recorder.onstop = null;
    session.recorder.onerror = null;
    this._stopTracks(session.stream);
  }

  _stopTracks(stream) { for (const track of stream?.getTracks() || []) { try { track.stop(); } catch {} } }

  _startMeter(session) {
    if (!this.AudioContextClass) return;
    try {
      const context = new this.AudioContextClass();
      session.audioContext = context;
      const analyser = context.createAnalyser();
      analyser.fftSize = 256;
      const source = context.createMediaStreamSource(session.stream);
      source.connect(analyser);
      session.audioSource = source;
      const samples = new Uint8Array(analyser.fftSize);
      Promise.resolve(context.resume?.()).catch(() => {});
      session.meterTimer = this.setIntervalFn(() => {
        if (this.state !== 'recording') return;
        analyser.getByteTimeDomainData(samples);
        const power = samples.reduce((sum, sample) => sum + ((sample - 128) / 128) ** 2, 0) / samples.length;
        this._call('onLevel', Math.min(1, Math.sqrt(power) * 3));
      }, 80);
      session.meterTimer?.unref?.();
    } catch { this._stopMeter(session); }
  }

  _stopMeter(session) {
    if (session.meterTimer !== undefined) this.clearIntervalFn(session.meterTimer);
    session.meterTimer = undefined;
    try { session.audioSource?.disconnect(); } catch {}
    session.audioSource = null;
    try { Promise.resolve(session.audioContext?.close()).catch(() => {}); } catch {}
    session.audioContext = null;
    this._call('onLevel', 0);
  }

  _emptyResult() { return { blob: new Blob([]), mimeType: '', durationMs: 0 }; }
  _setState(state) { this.state = state; this._call('onState', state); }
  _report(error) { try { this.onError(error instanceof Error ? error : new Error(String(error))); } catch {} }
  _call(name, value) {
    try { Promise.resolve(this[name](value)).catch(error => this._report(error)); }
    catch (error) { this._report(error); }
  }
}
