// ConversationController: the `look` tool (FAST_SEARCH_AND_VISION_SPEC §9.2-§9.6, §10, §13).
// Owner: IOS.
//
// Sequence for a look the wearer asked for (§9.3):
//  0  LookGuard (rules 1-8 here, rule 9 a silent DAT permission check). A refusal never opens
//     the camera and never asks for permission: output {"status":"refused"} + its fixed line.
//  1  output {"status":"started"}; never forces a create (ResponseOrdering.lookStarted).
//  2  wait for the preamble to finish playing (<= 1.5 s) so an A2DP stop cannot cut it [HW V3].
//  3  LOOKING (lens card with Cancel primary, phone, Live Activity).
//  4  GlassesCamera.captureOnce (6 s); the camera stops on every path before anything is said.
//  5  encode (768 px, q0.7 -> ladder; whole event <= 200 KB) [HW T1].
//  6  conversation.item.create (client id img_…), checked sendData BOOL, then wait <= 5 s for
//     conversation.item.added.
//  7  buffers released (in memory only; nothing written, cached, logged or shown).
//  8  response.create (reason look_result) through the create gate.
// Whole-look watchdog 12 s (dispatch -> step 8), else a terminal failure (T7).
// The look never touches AVAudioSession (§10.4 rule 1). Cancel: lens / voice / phone, Pause,
// STANDBY, End, call / Siri, doff, fold, rotation. The image item is deleted at the next look,
// the "new topic" clear, 2 min after its answer, Pause / STANDBY / End; never carried into a
// new call.
// Status line (big round V, requirement 4): Looking · <topic> while it runs, Look done when the photo
// went to the model, Look failed on a terminal failure (Try again only where the problem card
// offers it); a cancel clears the line.
// HARDWARE: nothing here has run on glasses. Look stays refused (`camera_route`) on every audio
// config until the probes in §14 are recorded as proven in the device-facts ledger.

import Foundation

/// Wear / health state of the session's glasses for LookGuard (rules 6 and 8).
struct LookDeviceSnapshot: Sendable, Equatable {
    var don = "unknown"
    var hinge = "unknown"
    var thermal = "unknown"
    var battery: Int?
    /// DeviceSessionState `.paused` (temple tap).
    var systemPaused = false
}

/// One look in progress.
struct LookRun {
    enum Stage: String { case draining, capturing, encoding, sending, done }
    let callId: String
    let question: String
    let topic: String
    let startedAt: Double
    /// The wearer's input item that asked (late side-talk / strict-mode verdicts cancel it).
    let turnItemId: String?
    var stage: Stage = .draining
    var itemId: String?
    var task: Task<Void, Never>?
    var watchdog: Task<Void, Never>?
}

/// The photo currently in the conversation (at most one).
struct LookImageItem {
    let itemId: String
    /// response.done of the answer to it (the 2 min TTL counts from here).
    var answeredAt: Double?
    var awaitingAnswer = true
    var deleteSentAt: Double?
    var deleteRetried = false
}

extension ConversationController {
    /// LOOKING topic while the camera runs (steps 3-8), nil otherwise.
    /// Wave 2 capture C8 (critique M16): the capture's camera stage is a look's Looking ("" for the verb alone), so the lens's
    /// own clear on Looking parks a pending Add card, and the phone and the Live Activity say Looking too.
    var lookingTopic: String? {
        if captureCameraStage { return "" }
        guard let look, look.stage != .draining, look.stage != .done else { return nil }
        return look.topic
    }

    var lookActive: Bool { look != nil }

    // MARK: Dispatch (ToolRouterDelegate)

    func toolRouterLook(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> LookDispatch {
        // Wave 2 capture C8 (critique M7): this turn's capture owns the camera and answers the turn: its look (Remember too)
        // is refused busy, and no response follows it.
        if captureOwnsTurn { return captureSameTurnLook(callId: call.callId) }
        let args = JSONValue.decode(Data(call.arguments.utf8))
        let purpose = LookPurpose.parse(args?["purpose"]?.stringValue)
        // S1023 fix backend-compat#0: "Send things to memory" off (import "on" for the calendar alone): no photo is
        // taken; "save that" saves the card just shown (remember path C), otherwise the model is sent to `remember`.
        // Skeptic's should-fix (coordinator decision a): with no photo, LookGuard's camera rules (worn, thermal, the 2 s
        // gap, 6 looks per 10 min, the permission check) never apply: only off the record and memory off refuse it.
        if purpose == .remember, !experience.flagMemoryImport {
            if let refused = lookRememberRefusal(callId: call.callId) {
                return LookDispatch(output: refused, started: false)
            }
            return LookDispatch(output: await lookRememberWithoutImporter(callId: call.callId), started: false)
        }
        guard let raw = args?["question"]?.stringValue else {
            return LookDispatch(output: ["error": "invalid_arguments"], started: false)
        }
        let question = String(LookMessage.clean(raw).prefix(200))
        guard !question.isEmpty else { return LookDispatch(output: ["error": "invalid_arguments"], started: false) }

        var input = lookGuardInput(origin: origin)
        // Rules 1-8 first: the input's permission is not known yet, so rule 9 is not judged here.
        if let refusal = LookGuard.evaluateBeforePermission(input) {
            return refuseLook(refusal, callId: call.callId)
        }
        // Rule 9: silent permission check, only after rules 1-8 passed.
        input.permission = await camera?.checkPermission() ?? .denied
        // Wave 2 capture C8 (M7): the capture may have claimed the turn while the check ran.
        if captureOwnsTurn { return captureSameTurnLook(callId: call.callId) }
        // The wearer may have paused or ended while the check ran.
        input.micGateOpen = gate.isOpen
        input.gateClosedSinceTurn = gateClosedSinceTurn
        // W2 capture (the c8 fix-up): a capture's camera stage that began while the check ran is the one camera too.
        input.lookInFlight = look != nil || camera?.inFlight == true || captureCameraStage
        if let refusal = LookGuard.evaluate(input) {
            return refuseLook(refusal, callId: call.callId)
        }
        // Patch M5 (memory-import SPEC §3.3, owner P5): `purpose: remember` captures the original still, commits it as a
        // document, and only then answers `saved` (else `failed` + its fixed line). Nothing is added to the Realtime
        // conversation; a question in the same turn runs the normal look separately.
        if purpose == .remember {
            // Review fix: off the record or memory off -> refused before the camera runs; nothing is submitted.
            if let refused = lookRememberRefusal(callId: call.callId) {
                return LookDispatch(output: refused, started: false)
            }
            return await runLookRemember(callId: call.callId)
        }

        // Build B (B-D1): a look is one of the 3 tasks that may run at once (one camera: LookGuard already
        // refused a second look). A 4th task is refused; the model says the fixed line (# Tasks).
        if experience.flagTaskBoard, !tools.board.admits(.look) {
            log.log("task_refused", data: ["kind": "look", "running": .int(tools.board.running.count)])
            return LookDispatch(output: TaskToolOutput.tooMany(tools.board), started: false)
        }
        // At most one image in the conversation: the previous one goes now (§9.4).
        deleteLookImage(reason: .nextLook)
        let t = now
        lookStarts.append(t)
        lookStarts.removeAll { t - $0 >= LookGuard.loopWindowSeconds }
        var run = LookRun(callId: call.callId, question: question, topic: LookTopic.from(question: question),
                          startedAt: t, turnItemId: turnSpeechItemId)
        let gen = generation
        run.task = Task { @MainActor [weak self] in await self?.runLook(callId: call.callId, gen: gen) }
        run.watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(LookTimeline.wholeLook * 1_000_000_000))
            guard !Task.isCancelled, let self, self.look?.callId == call.callId, self.look?.stage != .done else { return }
            self.log.log("look_watchdog", data: ["call_id": .string(call.callId)])
            self.failLook(.timeout, stage: "watchdog")
        }
        look = run
        // Patch M4 Step 6 (SPEC §5): the status line names the work ("Looking"), never the wearer's question.
        toolRouterTaskStatus(.started(id: call.callId, kind: .look, topic: "", at: t))
        tools.applyTask(.started(id: call.callId, kind: .look, query: question, at: t, promotedFrom: nil))
        log.log("look_start", data: ["call_id": .string(call.callId), "origin": .string(origin?.logName ?? "unknown"),
                                     "question_len": .int(question.count)])
        toolRouterSearchChanged()
        return LookDispatch(output: LookGuard.startedOutput, started: true)
    }

    /// Review fix: off the record or memory off refuses `remember` (logged `look_remember_refused`); nil = go ahead.
    /// Track cal (design §4): `import:"on"` may now be sent for the calendar alone, which also gives `look` its purpose.
    /// S1023 fix backend-compat#0: "Send things to memory" off is no longer refused before the camera (the server sends
    /// "save that" here): `lookRememberWithoutImporter` takes no photo. A photo captured while the importer was turned
    /// off (`afterCapture`) is still dropped with the import-off line.
    /// Skeptic's should-fix: `tools.vaultEngine?.modeRefusal() ?? .memoryOff` flattened "the engine has no refusal" (nil)
    /// into `.memoryOff`, so every look-remember was refused with "Memory is off" while memory was on and ready. Only no
    /// engine (not the vault path) or the engine's own refusal refuses now.
    private func lookRememberRefusal(callId: String, afterCapture: Bool = false) -> JSONValue? {
        let memoryRefusal: MemoryToolError?
        if !experience.memoryEnabled {
            memoryRefusal = .memoryOff
        } else if let engine = tools.vaultEngine {
            memoryRefusal = engine.modeRefusal()
        } else {
            memoryRefusal = .memoryOff
        }
        if let refused = LookRemember.modeRefusal(offRecord: offRecord, memoryRefusal: memoryRefusal) {
            log.log("look_remember_refused", data: ["call_id": .string(callId),
                                                    "code": .string(offRecord ? "off_record" : (memoryRefusal?.rawValue ?? ""))])
            return refused
        }
        if afterCapture, !experience.flagMemoryImport {
            log.log("look_remember_refused", data: ["call_id": .string(callId), "code": "import_off"])
            return LookRemember.failedOutput(LookRememberLine.importOff)
        }
        return nil
    }

    /// S1023 fix backend-compat#0 (docs/s1023/REVIEW_FINDINGS.md §2): `look(purpose: remember)` with "Send things to
    /// memory" off. No photo is taken: the memory engine saves the card the wearer saw in the last 30 s ("save that",
    /// remember path C, with the Saved card) and answers `saved`, or tells the model to call `remember` with the
    /// wearer's own words. App only: works on the older server and on the S1023 backend.
    private func lookRememberWithoutImporter(callId: String) async -> JSONValue {
        guard let engine = tools.vaultEngine else { return LookRemember.failedOutput(LookRememberLine.memoryOff) }
        let output = tools.audited(await engine.lookRememberWithoutImporter())
        log.log("look_remember_card", data: ["call_id": .string(callId), "status": .string(output["status"]?.stringValue ?? "")])
        return output
    }

    /// Patch M5 (SPEC §3.3): capture within 8 s, commit through `MemoryImporter`, then `saved` / `failed`.
    private func runLookRemember(callId: String) async -> LookDispatch {
        // Wave 2 capture C8 (critique M7): never a second camera in the turn the capture owns, and no response.
        if captureOwnsTurn { return captureSameTurnLook(callId: callId) }
        guard let camera else {
            return LookDispatch(output: LookRemember.failedOutput(LookRememberLine.noPhoto), started: false)
        }
        if camera.inFlight || look != nil {
            return LookDispatch(output: LookRemember.failedOutput(LookRememberLine.cameraBusy), started: false)
        }
        let t = now
        lookStarts.append(t)
        lookStarts.removeAll { t - $0 >= LookGuard.loopWindowSeconds }
        log.log("look_remember_start", data: ["call_id": .string(callId)])
        let result = await LookRemember.run(capture: {
            let still: CapturedStill
            do {
                still = try await camera.captureOnce(deadline: LookTimeline.captureDeadline)
            } catch let error as LookCaptureError {
                switch error.failure {
                case .deviceWait, .paused, .thermalHot, .peakPowerLimit: throw LookRememberCaptureError(line: LookRememberLine.cameraBusy)
                default: throw LookRememberCaptureError(line: LookRememberLine.noPhoto)
                }
            }
            // The ORIGINAL glasses JPEG (or the fallback frame at q0.9); the 768 px model encode is not used.
            if let jpeg = still.jpeg, !jpeg.isEmpty { return jpeg }
            if let image = still.image, let jpeg = ImportImaging.jpeg(image, quality: 0.9) { return jpeg }
            throw LookRememberCaptureError(line: LookRememberLine.noPhoto)
        }, recheck: { [weak self] in
            // Round-2 review fix: the wearer may have gone off the record during the capture.
            guard let self else { return LookRemember.failedOutput(LookRememberLine.memoryOff) }
            return self.lookRememberRefusal(callId: callId, afterCapture: true)
        }, commit: { data in
            let job = ImportJob(id: UUID(), origin: ImportOrigin.glasses, createdAt: Date(), timezone: TimeZone.current.identifier,
                                items: [ImportJobItem(kind: .image, uti: "public.jpeg", name: nil, data: data)])
            return await MemoryImporter.shared.submit(job)
        })
        var fields: [String: JSONValue] = ["call_id": .string(callId), "status": .string(result.output["status"]?.stringValue ?? "")]
        if case .refused(let why)? = result.accept { fields["code"] = .string(why.rawValue) }
        log.log("look_remember_done", data: fields)
        if result.output["status"]?.stringValue == "saved" {
            toolRouterMemoryChanged(saved: nil, removed: nil)
            // Patch M5 Step 6: the existing "Saved" card with Undo, after the commit (SPEC §3.3 step 2).
            if case .accepted(let ids)? = result.accept, let id = ids.first, let engine = tools.vaultEngine {
                Task { @MainActor in await engine.presentDocumentSaved(documentId: id) }
            }
        }
        return LookDispatch(output: result.output, started: false)
    }

    private var gateClosedSinceTurn: Bool {
        guard let closed = gateClosedAt, let ended = turnSpeechEndedAt else { return false }
        return closed >= ended
    }

    /// Wave 2 capture C8: internal, so the capture's guard (CaptureGuardInput.look) reads the look's rules 1-8 from the same
    /// state.
    func lookGuardInput(origin: ResponseOrigin?) -> LookGuardInput {
        var i = LookGuardInput()
        i.cameraSetting = experience.glassesCamera
        i.cameraFlag = experience.flagGlassesCamera && camera != nil
        if let config = options?.audioConfig { i.routeAllowed = lookRouteAllowed?(config) ?? false }
        i.origin = origin
        if let item = turnSpeechItemId { i.turnIsSideTalk = sideTalkItemIds.contains(item) }
        i.strictMode = addressing.strict
        // The latest transcript belongs to this turn only when it is not older than the speech end.
        if let u = lastUserUtterance, let ended = turnSpeechEndedAt, u.at >= ended - 0.5 { i.turnTranscript = u.text }
        i.turnAddressed = turnAddressedByPolicy
        i.speechEndedAt = turnSpeechEndedAt
        i.micGateOpen = gate.isOpen
        i.gateClosedSinceTurn = gateClosedSinceTurn
        i.held = toolRouterIsHeld()
        let device = lookDeviceState?() ?? LookDeviceSnapshot()
        i.systemPaused = device.systemPaused
        i.don = device.don
        i.hinge = device.hinge
        i.thermal = device.thermal
        i.batteryPercent = device.battery
        // Wave 2 capture C8: a capture's camera stage is the one camera too (its drain and settle included).
        i.lookInFlight = look != nil || camera?.inFlight == true || captureCameraStage
        i.lastCameraStopAt = camera?.lastStopAt
        i.recentLookStarts = lookStarts
        i.now = now
        return i
    }

    private func refuseLook(_ refusal: LookRefusal, callId: String) -> LookDispatch {
        // Patch M4 P5 (visuals-m4 SPEC §8.3): Meta AI is asked only with Aster in front and the phone unlocked;
        // otherwise the camera flow posts the notice and shows its own card ("Tap the notice on your phone").
        let gate = CameraNoticeController.shared.requestGate(appActive: addOns.appIsActive())
        let blocker = CameraAccessCopy.blocker(for: refusal, gate: gate)
        log.log("look_refused", data: ["call_id": .string(callId), "reason": .string(refusal.rawValue),
                                       "blocker": .string(blocker?.rawValue ?? "none")])
        if !(refusal == .permission && gate != .requestNow) {
            showLookProblem(LookProblems.forRefusal(refusal))
        }
        // Patch M2 C12: a permission refusal starts the Meta AI request itself (the line already says so).
        if refusal == .permission {
            startCameraFlow(question: currentTurnUtterance?.text ?? look?.question, announce: false, source: "look_tool")
        }
        // Patch M4 P5: the output names the switch that is off (Meta AI vs Aster's Seeing), so the model never
        // sends the wearer to the Aster app when the problem is Meta AI.
        return LookDispatch(output: LookGuard.refusedOutput(refusal, blocker: blocker), started: false)
    }

    // MARK: Run (§9.3)

    private func runLook(callId: String, gen: Int) async {
        func current() -> Bool { gen == generation && look?.callId == callId && !Task.isCancelled }
        // 2 Let the preamble finish playing (an A2DP stop could cut it) [HW V3].
        let drainStart = now
        while current(), realtime.playoutActive, now - drainStart < LookTimeline.drainMax {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // §10.4 rule 1: a route configured or changed < 2 s ago settles before the camera starts.
        let settle = LookTimeline.routeSettleRemaining(routeSince: routeSettledFrom, now: now)
        if settle > 0 {
            log.log("look_route_settle", data: ["ms": .double(settle * 1000)])
            try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        }
        guard current(), let camera else { return }
        // 3 LOOKING on lens, phone and Live Activity.
        look?.stage = .capturing
        refreshVoiceState()
        // 4 One still; the camera has stopped by the time this returns (any path).
        let still: CapturedStill
        do {
            still = try await camera.captureOnce(deadline: LookTimeline.captureDeadline)
        } catch let error as LookCaptureError {
            guard gen == generation, look?.callId == callId else { return }
            var failure = error.failure
            if failure == .permissionDenied, await camera.checkPermission() == .granted { failure = .notApproved }
            if failure == .cancelled { return }   // cancelLook already handled it
            failLook(failure, stage: "capture")
            return
        } catch {
            guard gen == generation, look?.callId == callId else { return }
            failLook(.internalError, stage: "capture")
            return
        }
        guard current() else { return }
        // 5 Encode (off the main actor), measured on the whole event.
        look?.stage = .encoding
        let itemId = LookMessage.makeItemId()
        let text = LookMessage.imageText(question: look?.question ?? "")
        let encodeStart = ProbeClock.monoNs()
        let encoded = await Task.detached(priority: .userInitiated) { () -> Result<EncodedLookImage, CameraFailure> in
            LookImageEncoder.encodeForEvent(jpeg: still.jpeg, image: still.image) { url in
                // + event_id ("evt_" + 12) and its key, added by RealtimeClient.
                RealtimeClientEvent.imageItem(itemId: itemId, text: text, jpegDataURL: url).encoded().count + 40
            }
        }.value
        guard current() else { return }
        let image: EncodedLookImage
        switch encoded {
        case .success(let e): image = e
        case .failure(let f):
            log.log("look_encode", data: ["src": .string(still.source.rawValue), "ok": false, "error": .string(f.rawValue)])
            failLook(f, stage: "encode")
            return
        }
        log.log("look_encode", data: ["src": .string(still.source.rawValue), "w": .int(image.width), "h": .int(image.height),
                                      "quality": .double(image.quality), "jpeg_bytes": .int(image.jpegBytes),
                                      "ms": .double(ProbeClock.ms(from: encodeStart, to: ProbeClock.monoNs()))])
        // 6 Send on the existing data channel; check the BOOL; wait for the server's ack.
        guard phase == .live, channelOpen else { failLook(.notDelivered, stage: "send"); return }
        look?.stage = .sending
        look?.itemId = itemId
        let sendStart = now
        let ok = realtime.sendLargeEvent(.imageItem(itemId: itemId, text: text, jpegDataURL: image.dataURL),
                                         maxBytes: LookImagePlan.hardCeilingBytes)
        log.log("look_send", data: ["ok": .bool(ok), "bytes": .int(image.dataURL.utf8.count)])
        guard ok else { failLook(.notDelivered, stage: "send"); return }
        lookImage = LookImageItem(itemId: itemId)
        if !experience.lookCreateWithoutAck {
            let acked = await waitForItemAck(itemId)
            guard current() else { return }
            guard acked else { failLook(.notDelivered, stage: "ack"); return }
            log.log("look_item_added", data: ["ms": .double((now - sendStart) * 1000)])
        }
        // 7 The JPEG / frame / data URL lived only in this task's locals; they are released here.
        // 8 One response for the photo (held during a call / Siri like any create).
        guard current() else { return }
        look?.stage = .done
        let run = look
        look = nil
        run?.watchdog?.cancel()
        history?.appendCard(kind: "look", summary: LookMessage.historySummary(question: run?.question ?? ""), sent: true)
        toolRouterTaskStatus(.finished(id: callId, at: now))
        // The look's answer is the reply about to be spoken: done and given (no Open target).
        tools.applyTask(.finished(id: callId, result: nil, at: now))
        tools.applyTask(.opened(id: callId))
        tools.respond(reason: LookTimeline.resultReason)
        log.log("look_done", data: ["call_id": .string(callId), "src": .string(still.source.rawValue),
                                    "total_ms": .double((now - (run?.startedAt ?? now)) * 1000)])
        toolRouterSearchChanged()
        refreshVoiceState()
    }

    private func waitForItemAck(_ itemId: String) async -> Bool {
        let gen = generation
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(LookTimeline.itemAckWait * 1_000_000_000))
            guard !Task.isCancelled, let self, gen == self.generation else { return }
            self.resolveItemAck(itemId, acked: false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { c in lookAckWaiter = (itemId, c) }
    }

    private func resolveItemAck(_ itemId: String, acked: Bool) {
        guard let waiter = lookAckWaiter, waiter.itemId == itemId else { return }
        lookAckWaiter = nil
        waiter.continuation.resume(returning: acked)
    }

    // MARK: Server events (Events forwards them)

    func lookItemAdded(_ itemId: String?) {
        guard let itemId, LookMessage.isItemId(itemId) else { return }
        resolveItemAck(itemId, acked: true)
    }

    func lookItemDeleted(_ itemId: String?) {
        guard let itemId, LookMessage.isItemId(itemId) else { return }
        log.log("look_item_deleted", data: ["confirmed": true])
        if lookImage?.itemId == itemId { lookImage = nil }
    }

    /// Every response.done: the 2 min TTL starts at the done of the response the phone created
    /// for the photo (origin `phone(look_result)`), never at an unrelated response that ended
    /// while that create was still owed (held by a call / Siri, or waiting for the floor).
    func lookResponseDone(responseId: String?) {
        guard var image = lookImage, image.awaitingAnswer, look == nil,
              tools.origins.origin(of: responseId) == .phone(reason: LookTimeline.resultReason) else { return }
        image.awaitingAnswer = false
        image.answeredAt = now
        lookImage = image
    }

    // MARK: Failure, cancel, lifetime

    /// A terminal failure (T7): camera already stopped; lens / line / earcon / notice per §9.6.
    func failLook(_ failure: CameraFailure, stage: String) {
        guard let run = look else { return }
        look = nil
        run.task?.cancel()
        run.watchdog?.cancel()
        resolveItemAck(run.itemId ?? "", acked: false)
        camera?.cancel(reason: "fail_" + failure.rawValue)
        if let itemId = run.itemId, lookImage?.itemId == itemId { deleteLookImage(reason: .cancel) }
        log.log("look_failed", data: ["call_id": .string(run.callId), "code": .string(failure.rawValue), "stage": .string(stage)])
        tools.inject(LookMessage.failedNote(callId: run.callId, reason: failure.rawValue))
        let problem = LookProblems.forFailure(failure)
        var retry: RetryTarget?
        if case .card(_, _, _, true) = problem.lens {
            retry = .look(question: run.question)
            tools.noteFailure(.look(question: run.question))
        }
        showLookProblem(problem, retry: retry)
        toolRouterTaskStatus(.lookFailed(id: run.callId, failure: failure, at: now))
        tools.applyTask(.failed(id: run.callId, code: failure.rawValue, retryable: retry != nil, at: now))
        toolRouterSearchChanged()
        refreshVoiceState()
    }

    /// Lens Cancel on the Looking card, "cancel" / "never mind" / "stop looking", phone Cancel.
    /// Returns true when a look was running.
    @discardableResult
    func cancelLook(source: String) -> Bool {
        guard let run = look else { return false }
        look = nil
        run.task?.cancel()
        run.watchdog?.cancel()
        resolveItemAck(run.itemId ?? "", acked: false)
        camera?.cancel(reason: source)
        log.log("look_cancel", data: ["call_id": .string(run.callId), "stage": .string(run.stage.rawValue),
                                      "source": .string(source)])
        toolRouterTaskStatus(.cancelled(id: run.callId))
        tools.applyTask(.cancelled(id: run.callId, reason: source == "session" ? .session : .wearer, at: now))
        if let itemId = run.itemId, lookImage?.itemId == itemId {
            // After step 6, before step 8: the photo leaves the conversation. No response for it
            // exists yet (conversation.item.create creates none), so an active response belongs to
            // something else (a result, the wearer's next turn) and is NOT cancelled here.
            deleteLookImage(reason: .cancel)
        }
        if phase == .live, channelOpen { tools.inject(LookMessage.cancelNote(callId: run.callId)) }
        toolRouterSearchChanged()
        refreshVoiceState()
        return true
    }

    /// The gate closed (Pause, STANDBY, End, call / Siri, doff, fold): the look is withdrawn and
    /// the photo leaves the conversation.
    func lookGateClosed(reason: MicReason) {
        if look != nil { cancelLook(source: "gate_" + reason.rawValue) }
        // Wave 2 capture C8: as a look, a capture's camera stage stops (its read, once begun, goes on).
        cancelCaptureCamera(reason: "gate_" + reason.rawValue)
        let trigger: LookItemLifetime.Trigger = reason == .windowExpired || reason == .voicePause ? .standby
            : reason == .ended ? .end : .pause
        deleteLookImage(reason: trigger)
    }

    /// Session end / rotation / reconnect (ToolRouter.cancelAll): stop now; nothing carries over.
    func toolRouterCancelLook(reason: String) {
        if look != nil { cancelLook(source: reason) }
        // Wave 2 capture C8 (critique B1): only a capture's camera stage stops; a reading run keeps going.
        cancelCaptureCamera(reason: reason)
        // The call that held the photo is gone; the item cannot (and need not) be deleted there.
        if lookImage != nil {
            log.log("look_item_deleted", data: ["reason": "call_ended"])
            lookImage = nil
        }
    }

    /// The audio route changed (§10.4 rule 5): a capture racing route recovery fails; a look
    /// still draining waits out the settle time again before the camera starts.
    func lookRouteChanged() {
        routeSettledFrom = now
        // Wave 2 capture C8: a capture's camera stage racing the route's recovery stops, as a look's capture fails.
        cancelCaptureCamera(reason: "route_change")
        guard let run = look else { return }
        switch run.stage {
        case .capturing, .encoding, .sending:
            failLook(.notDelivered, stage: "route_change")
        case .draining, .done:
            break
        }
    }

    /// The lens cleared its card for a new topic (§9.1): the photo is no longer the topic.
    func lookTopicChanged() { deleteLookImage(reason: .newTopic) }

    func deleteLookImage(reason: LookItemLifetime.Trigger) {
        guard var image = lookImage, image.deleteSentAt == nil else { return }
        guard phase == .live, channelOpen else {
            lookImage = nil
            return
        }
        toolRouterSend(.itemDelete(itemId: image.itemId))
        image.deleteSentAt = now
        lookImage = image
        log.log("look_item_deleted", data: ["reason": .string(reason.rawValue), "confirmed": false])
    }

    /// Ticker: the 2 min TTL, and one retry of an unconfirmed delete.
    func lookTick(at t: Double) {
        guard var image = lookImage else { return }
        if image.deleteSentAt == nil, LookItemLifetime.ttlDue(answeredAt: image.answeredAt, now: t) {
            deleteLookImage(reason: .ttl)
            return
        }
        if let sent = image.deleteSentAt, t - sent > LookTimeline.itemAckWait {
            if image.deleteRetried || phase != .live || !channelOpen {
                lookImage = nil   // the call ends anyway; never carried into a new one
                return
            }
            image.deleteRetried = true
            image.deleteSentAt = t
            lookImage = image
            toolRouterSend(.itemDelete(itemId: image.itemId))
            log.log("look_item_delete_retry")
        }
    }

    /// A late transcript or side-talk verdict for the turn that asked: the look is withdrawn.
    func lookTurnVerdict(itemId: String?, sideTalk: Bool, transcript: String?) {
        // Wave 2 capture C8: the same verdict withdraws a capture's camera stage for that turn.
        captureTurnVerdict(itemId: itemId, sideTalk: sideTalk, transcript: transcript)
        guard let run = look, run.turnItemId != nil, run.turnItemId == itemId else { return }
        if sideTalk || transcript.map({ LookGuard.lateTranscriptWithdraws(strict: addressing.strict, transcript: $0) }) == true {
            log.log("look_refused", data: ["call_id": .string(run.callId), "reason": "not_addressed", "late": true])
            cancelLook(source: "late_not_addressed")
        }
    }

    // MARK: Presentation (§9.6)

    private func showLookProblem(_ problem: LookProblem, retry: RetryTarget? = nil) {
        switch problem.lens {
        case .none, .cleared:
            break
        case .note(let glyph, let text):
            // A status note: one Done, nothing to retry.
            Task { @MainActor [weak self] in
                _ = await self?.toolRouterPresentAppCard(.problem(glyph: glyph, fact: text, wayOut: "See the Aster app"),
                                                         primary: .done, secondary: nil)
            }
        case .card(let glyph, let fact, let wayOut, let tryAgain):
            Task { @MainActor [weak self] in
                let sent = await self?.toolRouterPresentAppCard(.problem(glyph: glyph, fact: fact, wayOut: wayOut),
                                                                primary: tryAgain ? .tryAgain : .done,
                                                                secondary: tryAgain ? .done : nil)
                // Only this card's Try again re-asks for the look (RetryBook).
                if let retry, let sent, sent.sent { self?.tools.attachRetryCard(sent.cardId, to: retry) }
            }
        }
        if problem.problemEarcon { toolRouterPlay(.problem) }
        if let line = problem.line { tools.speak(line, reason: "look_line") }
        if let text = problem.phoneNotice {
            notice = PhoneNotice(id: "look_fix", channel: .status, phoneText: text, spoken: nil)
        }
    }
}

// MARK: - Patch M2 C12: the camera permission flow (founder item c; FIX_PLAN rank 28; audit voice V11)

extension ConversationController {
    /// "what am I looking at" heard by the phone. With camera look on and no permission the session has no
    /// `look` tool, so the model cannot do it: the phone asks Meta AI (CameraPermissionFlow). Otherwise the
    /// model handles the ask as before.
    func voiceLook() {
        startCameraFlow(question: currentTurnUtterance?.text, announce: true, source: "voice")
    }

    /// Starts the flow (voice, a `look` refused for permission, or the Settings Allow button while live).
    /// `announce`: the phone says "Allow the camera on your phone, in Meta AI." first.
    func startCameraFlow(question: String?, announce: Bool, source: String, rechecked: Bool = false) {
        // Patch M3: the next look re-checks the permission silently first (the wearer may have allowed it in Meta
        // AI since the last check: N1's request timed out, nothing was denied). Settings asks directly.
        if !rechecked, source != "settings", addOns.cameraPermission() != .granted, addOns.camera.phase == .idle,
           addOns.cameraWanted(), let recheck = addOns.recheckCameraPermission {
            let gen = generation
            Task { @MainActor [weak self] in
                let permission = await recheck()
                guard let self, gen == self.generation, self.phase == .live else { return }
                self.log.log("camera_perm_flow", data: ["phase": "recheck", "granted": .bool(permission == .granted),
                                                        "source": .string(source)])
                self.startCameraFlow(question: question, announce: announce, source: source, rechecked: true)
            }
            return
        }
        // Patch M3 review: Settings › Allow in Meta AI while a flow is on its way (line playing / Meta AI asking)
        // keeps that flow and its one DAT request (a second request would fail with requestInProgress and end
        // the flow as "not answered" while Meta AI is still asking). The tap re-checks silently; a grant settles
        // the kept flow. No new flow, no cancel, no `cameraFlowSeq` bump.
        if source == "settings", CameraPermissionFlow.settingsTapKeepsFlow(phase: addOns.camera.phase) {
            log.log("camera_perm_flow", data: ["phase": "settings_kept", "flow": .string(addOns.camera.phase.rawValue)])
            if addOns.camera.phase == .requesting, let recheck = addOns.recheckCameraPermission {
                let flowId = addOns.cameraFlowSeq
                Task { @MainActor [weak self] in
                    let permission = await recheck()
                    guard let self, CameraPermissionFlow.ownsFlow(flowId, current: self.addOns.cameraFlowSeq),
                          self.addOns.camera.phase == .requesting, permission == .granted else { return }
                    self.cameraFlowResolved(permission, via: "settings_recheck")
                }
            }
            return
        }
        // Patch M2 review: a route that never allows a look is decided BEFORE anything is cancelled or asked.
        let routeAllowed = options.map { lookRouteAllowed?($0.audioConfig) ?? false } ?? false
        let start = addOns.camera.start(question: question, cameraWanted: addOns.cameraWanted(),
                                        permission: addOns.cameraPermission(),
                                        sessionHasLook: options?.cameraEnabled == true, routeAllowed: routeAllowed, now: now)
        log.log("camera_perm_flow", data: ["phase": "start", "source": .string(source),
                                           "outcome": .string(Self.cameraStartName(start))])
        if start == .routeBlocked {
            // The phone knows it acts: the model's own reply (it has no look tool) is replaced by one honest line.
            stopSpeaking(source: .voice)
            sayPhoneLine(LookProblems.forRefusal(.cameraRoute).line, reason: "camera_perm")
            return
        }
        if start == .renewOnly {
            // Allowed already, but this call has no look tool: renew it with the camera, then ask.
            stopSpeaking(source: .voice)
            Task { @MainActor [weak self] in await self?.renewForCamera() }
            return
        }
        guard start == .begin else { return }
        // Patch M4 P5 (visuals-m4 SPEC §8.3): Meta AI is asked only with Aster in front AND the phone unlocked
        // (runN2: a locked phone at 09:56:56, the background at 10:03:50, both hit the SDK's time limit). Otherwise
        // no request: the notice (notification + Live Activity button) brings Aster forward, then it asks once.
        let gate = CameraNoticeController.shared.requestGate(appActive: addOns.appIsActive())
        if case .notice(let why) = gate {
            beginCameraNotice(question: question, why: why, stopModel: announce, source: source)
            return
        }
        if announce {
            // The model has no look tool here: whatever it was about to say would be wrong.
            stopSpeaking(source: .voice)
            // r2: the ask only while the flow still asks (a grant or a refusal since then makes it wrong).
            sayPhoneLine(CameraPermissionFlow.askLine, reason: "camera_perm", stillValid: { [weak self] in
                let phase = self?.addOns.camera.phase
                return phase == .announcing || phase == .requesting ? .holds : .gone
            })
        }
        notice = PhoneNotice(id: "camera_perm", channel: .status, phoneText: CameraPermissionFlow.phoneNotice, spoken: nil)
        // r2 follow-up (renewal skeptic): the announce wait belongs to the conversation, not to one call: a renewal swap
        // inside it (the ask line on its way is said on the new call, review #1, #11) used to reset the flow, and Meta AI
        // was never asked.
        let conversation = conversationSeq
        addOns.cameraFlowSeq += 1
        let flowId = addOns.cameraFlowSeq
        addOns.cameraTask?.cancel()
        addOns.cameraTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Let the line play (bounded) before Meta AI takes the screen.
            let t0 = self.now
            try? await Task.sleep(nanoseconds: 500_000_000)
            while announce, self.now - t0 < CameraPermissionFlow.announceMaxSeconds,
                  self.responseActive || self.asterSpeaking || self.tools.createOwed || self.tools.phoneLineInFlight {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, conversation == self.conversationSeq, self.phase == .live else {
                // Patch M3 review: a cancelled / older task never resets a newer flow's state.
                if CameraPermissionFlow.ownsFlow(flowId, current: self.addOns.cameraFlowSeq) { self.addOns.camera.reset() }
                return
            }
            // Patch M3: Meta AI can only come to the front from an app in the front; in the background the
            // request is not made (it would park the conversation until the SDK's time limit, N1 t=151.8-165.3).
            // Patch M4 P5: nor on a locked phone; instead of ending as "not answered", the notice is posted.
            if case .notice(let why) = CameraNoticeController.shared.requestGate(appActive: self.addOns.appIsActive()) {
                self.log.log("camera_perm_flow", data: ["phase": "request_skipped", "why": .string(why.rawValue)])
                self.beginCameraNotice(question: question, why: why, stopModel: false, source: source)
                return
            }
            // Park: the conversation does not listen while Meta AI asks (a mic already parked stays parked).
            self.addOns.cameraParkedMic = self.addOns.cameraParkedMic || self.gate.isOpen
            if self.gate.isOpen { self.pauseMic(cause: .phone, trigger: PhonePauseTrigger.cameraPermission.rawValue) }
            self.addOns.camera.requestStarted()
            self.addOns.cameraRequestAt = self.now
            self.log.log("camera_perm_flow", data: ["phase": "request", "parked": .bool(self.addOns.cameraParkedMic)])
            guard let request = self.addOns.requestCameraPermission else {
                self.cameraFlowResolved(.unknown, via: "not_wired")
                return
            }
            let watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(CameraPermissionFlow.requestTimeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, flowId == self.addOns.cameraFlowSeq,
                      self.addOns.camera.phase == .requesting else { return }
                // Patch M3: only a grant settles it; anything else is "not answered", never a denial.
                self.cameraFlowResolved(CameraPermissionFlow.unansweredResult(cached: self.addOns.cameraPermission()),
                                        via: "timeout")
            }
            let permission = await request()
            watchdog.cancel()
            // Patch M3: a newer flow started meanwhile (the conversation ended and a new one asked): this answer
            // belongs to the old one. (Patch M3 review: Settings no longer starts a second flow while one runs.)
            guard CameraPermissionFlow.ownsFlow(flowId, current: self.addOns.cameraFlowSeq) else {
                self.log.log("camera_perm_flow", data: ["phase": "result_stale", "granted": .bool(permission == .granted)])
                return
            }
            self.cameraFlowResolved(permission, via: "request")
        }
    }

    /// The app came back to the front with a silent check (the request may never call back).
    /// Patch M2 review: only a GRANTED check settles it here. A deferred or stale check (no glasses session yet,
    /// so the cached value is .unknown or old) never settles the flow as denied; the request's own callback or
    /// the watchdog does.
    func cameraFlowForeground(_ permission: CameraPermission) {
        // Patch M3: allowed in Meta AI after a request nobody answered: the pending notice goes.
        if permission == .granted, notice?.id == "camera_perm_pending" { notice = nil }
        // Patch M4 P5: and the camera notice (notification + Live Activity button).
        if permission == .granted { CameraNoticeController.shared.withdraw(reason: "granted") }
        guard addOns.camera.phase == .requesting, let at = addOns.cameraRequestAt, now - at > 2,
              permission == .granted else { return }
        cameraFlowResolved(permission, via: "foreground")
    }

    /// The request returned (or the foreground check / watchdog answered): resume, then renew or say no.
    func cameraFlowResolved(_ permission: CameraPermission, via: String) {
        let live = phase == .live
        // Patch M3: `.unknown` (the SDK's time limit, an error, no callback, the background) is not a denial.
        let outcome = addOns.camera.requestFinished(permission: permission, conversationLive: live)
        log.log("camera_perm_flow", data: ["phase": "result", "granted": .bool(permission == .granted), "via": .string(via),
                                           "outcome": .string(Self.cameraOutcomeName(outcome))])
        guard outcome != .dropped else { return }
        if notice?.id == "camera_perm" || notice?.id == "camera_perm_pending" { notice = nil }
        if permission == .granted { CameraNoticeController.shared.withdraw(reason: "granted") }
        let reopen = addOns.cameraParkedMic
        addOns.cameraParkedMic = false
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self, gen == self.generation, self.phase == .live else { return }
            // Resume the Talk the phone parked (the wearer asked; T1 holds).
            if reopen, !self.gate.isOpen { _ = await self.talk(source: .phoneApp) }
            switch outcome {
            case .denied:
                self.addOns.capture.awaitingCamera = false
                self.sayPhoneLine(CameraPermissionFlow.deniedLine, reason: "camera_perm")
            case .notAnswered:
                self.addOns.capture.awaitingCamera = false
                self.sayPhoneLine(CameraPermissionFlow.notAnsweredLine, reason: "camera_perm")
                self.notice = PhoneNotice(id: "camera_perm_pending", channel: .status,
                                          phoneText: CameraPermissionFlow.notAnsweredNotice, spoken: nil)
            case .renew:
                if self.addOns.capture.awaitingCamera {
                    // Wave 2 capture C8 (design §2.6): the capture never restarts by itself after the grant (he had the
                    // phone in his hand; the scene has changed): the flow ends with no renewal, and he hears to ask again.
                    self.captureCameraAllowed()
                } else {
                    await self.renewForCamera()
                }
            case .dropped:
                break
            }
        }
    }

    /// Renews the call with `camera:"on"` (I-K2 make-before-break when adopted, else the rotation); the
    /// wearer's ask goes to the model once the renewed call is live (`cameraCallRenewed`).
    func renewForCamera() async {
        // The renewed call carries camera:"on" only when every gate allows it (setting, ledger).
        guard addOns.cameraForNextCall() else {
            log.log("camera_perm_flow", data: ["phase": "renew", "ok": false, "why": "camera_gate"])
            addOns.camera.finished()
            // Patch M2 review: never silent (the wearer asked and the model's reply was cancelled).
            sayPhoneLine(LookProblems.forRefusal(.cameraRoute).line, reason: "camera_perm")
            return
        }
        let previousCamera = options?.cameraEnabled
        let previousLastCamera = lastOptions?.cameraEnabled
        options?.cameraEnabled = true
        tools.afterHandOver.append { [weak self] in self?.cameraCallRenewed() }
        // K's make-before-break renewal (I-K2) when adopted; else the close-then-open rotation (tasks kept,
        // hand-over summary).
        if let renewing = callRenewing {
            log.log("camera_perm_flow", data: ["phase": "renew", "mode": "handover"])
            renewing.renewCall(reason: "camera", cameraEnabled: true)
            // Patch M2 review: wait for the hand-over (the flow leaves `.renewing`) or for the renewal to stop
            // trying, at most `CameraPermissionFlow.renewWaitSeconds`; no fixed 30 s sleep.
            let t0 = now
            try? await Task.sleep(nanoseconds: 300_000_000)
            while addOns.camera.phase == .renewing, now - t0 < CameraPermissionFlow.renewWaitSeconds,
                  phase == .live || isConnectingOrReconnecting {
                let nothingInFlight = !renewal.preOpenInFlight && renewal.ready == nil && !callInFlight
                    && !renewalSwapInProgress
                let gaveUp = renewal.failures > 0 ? renewal.retryAt == .infinity : now - t0 > 1.5
                if nothingInFlight, gaveUp { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        } else {
            log.log("camera_perm_flow", data: ["phase": "renew", "mode": "rotation"])
            await rotate(kind: .rotation)
        }
        if addOns.camera.phase == .renewing {
            // No hand-over happened (busy, failed or refused): no look this time. Patch M2 review: the options go
            // back to what the live call really has, and the wearer hears why.
            log.log("camera_perm_flow", data: ["phase": "renew", "ok": false, "why": "no_handover"])
            tools.afterHandOver.removeAll()
            addOns.camera.finished()
            if let previousCamera { options?.cameraEnabled = previousCamera }
            if let previousLastCamera { lastOptions?.cameraEnabled = previousLastCamera }
            sayPhoneLine(CameraPermissionFlow.renewFailedLine, reason: "camera_perm")
        }
    }

    /// The renewed call (camera on) took over: once its channel is live, the wearer's ask goes to the model
    /// as the deliberate-act create LookGuard accepts (`look_retry`).
    func cameraCallRenewed() {
        guard let question = addOns.camera.renewed() else { return }
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            let t0 = self.now
            while !(self.phase == .live && self.channelOpen), self.now - t0 < 10 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            defer { self.addOns.camera.finished() }
            guard gen == self.generation, self.phase == .live, self.channelOpen else { return }
            self.log.log("camera_perm_flow", data: ["phase": "ask"])
            self.tools.inject(CameraPermissionFlow.askNote(question: question))
            self.tools.respond(reason: LookTimeline.retryReason)
        }
    }

    // MARK: Patch M4 P5: the notice path (visuals-m4 SPEC §8.3)

    /// Aster is in the background or the phone is locked: no request. The notification and the Live Activity
    /// button go up, the lens shows "Camera not allowed yet · Tap the notice on your phone", one line is said,
    /// and (for an ask the phone heard itself) the model gets the exact reason as a note. The flow goes back
    /// to idle; the tap starts a new one (`cameraNoticeOpened`).
    func beginCameraNotice(question: String?, why: CameraRequestGate.Why, stopModel: Bool, source: String) {
        addOns.camera.reset()
        let deliverable = CameraNoticeController.shared.post(question: question, why: why)
        log.log("camera_perm_flow", data: ["phase": "notice", "why": .string(why.rawValue), "source": .string(source),
                                           "deliverable": .bool(deliverable)])
        let problem = CameraNotice.problem(deliverable: deliverable)
        if stopModel { stopSpeaking(source: .voice) }
        // The look tool's own output already carries the reason; an ask the phone handled gets it as a note.
        if source != "look_tool" { tools.inject(CameraAccessCopy.modelNote(.metaAINotice)) }
        showLookProblem(problem)
        notice = PhoneNotice(id: "camera_perm_pending", channel: .status,
                             phoneText: problem.phoneNotice ?? CameraPermissionFlow.notAnsweredNotice, spoken: nil)
    }

    /// `asterpocket://allow-camera` opened and Aster is active with the phone unlocked (CameraNoticeController):
    /// the conversation's flow asks Meta AI once (a silent re-check first; a grant meanwhile only renews).
    func cameraNoticeOpened(question: String?) {
        if notice?.id == "camera_perm_pending" { notice = nil }
        log.log("camera_perm_flow", data: ["phase": "notice_opened", "has_question": .bool(question != nil)])
        startCameraFlow(question: question, announce: false, source: "notice")
    }

    static func cameraStartName(_ s: CameraPermissionFlow.Start) -> String {
        switch s {
        case .begin: return "begin"
        case .renewOnly: return "renew_only"
        case .modelHandles: return "model_handles"
        case .alreadyRunning: return "already_running"
        case .routeBlocked: return "route_blocked"
        }
    }

    static func cameraOutcomeName(_ o: CameraPermissionFlow.Outcome) -> String {
        switch o {
        case .renew: return "renew"
        case .denied: return "denied"
        case .notAnswered: return "not_answered"
        case .dropped: return "dropped"
        }
    }
}
