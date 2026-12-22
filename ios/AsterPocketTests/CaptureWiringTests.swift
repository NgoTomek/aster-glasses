// Wave 2 capture C8 (docs/wave2/capture-design.md §3 with its Critique B1, B4, M7 and M16; the build plan's C8): the capture
// run's wiring, pinned on the app files this hostless target cannot run (the controller, the router, the session). What the
// run does is CaptureHostTests' (the real ConversationController, ToolRouter and LensController); these pins hold the
// one-line hooks a merge could drop with every behaviour test still green:
// - the renewal floor counts the capture's camera stage only (B1: reading and deciding straddle a swap);
// - the lens's Add, Cancel, picks and Undo on a capture card (`e_`) reach the capture before the look, search and memory
//   paths (B4: by frame id, so a Cancel on another banner never drops the read);
// - the end of a conversation (ToolRouter.cancelAll) resets the turn claims and stops only a capture's camera stage: a
//   reading run keeps going;
// - a same-turn `look` the capture owns is answered with no response (M7: `speak: false`);
// - only the capture file starts a capture: its voice path (C10, the phone-intent chain's capture entry), the problem
//   card's Retry and (C11) the controller's answer to a capture_event call; no button;
// - C11's tool path: the router hands capture_event to the controller with the call's origin and creates a response only
//   for a refusal the model answers (a started capture is answered by the lens), and a streamed call claims the turn only
//   from a response his own turn started;
// - C10's voice switch-on (testHookOrder): the chain's capture entry between the calendar and the leave card at all three
//   trigger points, the capture's short replies before the voice commands, the .look command skipped for a turn the
//   capture claimed, the declined path, the late-reply cancel, the keep rule, the context block's capability line, the
//   stop rule and the phone_claim interrupts.
// Nothing here is hardware-verified.

import XCTest

final class CaptureWiringTests: XCTestCase {
    // MARK: - Source

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("AsterPocket")
    }

    /// A file's code: comment lines and trailing comments left out (so a comment naming a call never counts as the call),
    /// with every run of white space as one space (so a wrapped line reads as one).
    private func code(_ path: String) throws -> String {
        let lines = try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .compactMap { line -> String? in
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
                if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
                return line
            }
        return lines.joined(separator: "\n").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The text from `start` up to (not including) the first `end` after it.
    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "no \(start)")
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[from.lowerBound..<to.lowerBound])
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    private func assertOrder(_ text: String, _ first: String, before second: String, file: StaticString = #filePath,
                             line: UInt = #line) {
        guard let a = text.range(of: first), let b = text.range(of: second) else {
            return XCTFail("missing \(first) or \(second)", file: file, line: line)
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) must come before \(second)", file: file, line: line)
    }

    /// Every Swift file of the app, by its path under AsterPocket/.
    private func appFiles() throws -> [String] {
        let walker = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path), "no \(app.path)")
        return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
    }

    private let capture = "Conversation/ConversationController+Capture.swift"

    // MARK: - The renewal floor (critique B1)

    /// The capture's camera stage keeps a renewal from swapping, as a look does; its reading and deciding stages do not (the
    /// run lives by its id and the conversation's epoch, so it straddles a swap).
    func testRenewalFloorCountsOnlyTheCaptureCameraStage() throws {
        let session = try code("Conversation/ConversationController+Session.swift")
        let floor = try slice(session, from: "var renewalFloorFree: Bool {", to: "var renewalReplyOwed: Bool {")
        XCTAssertEqual(count("lookActive: lookActive || addOns.capture.blocksRenewal", in: floor), 1, floor)
        XCTAssertEqual(count("var blocksRenewal: Bool { run?.stage.blocksRenewal ?? false }", in: try code(capture)), 1)
        XCTAssertEqual(CaptureRunStage.allCases.filter(\.blocksRenewal), [.camera])
        // A new conversation is a new epoch; a renewal swap is not.
        let begin = try slice(session, from: "func beginConversationIfNeeded() {", to: "func openCall(")
        XCTAssertEqual(count("addOns.capture.conversationEpoch += 1", in: begin), 1, begin)
        XCTAssertEqual(count("conversationEpoch += 1", in: session), 1, "only a new conversation bumps it")
    }

    // MARK: - The lens (critique B4)

    /// Add, Cancel, the picks and Undo of a capture card are routed by frame id before the look's Cancel, the search's
    /// Cancel, the choices card's pick and the memory's Undo; the Looking card's Cancel only in the capture's camera stage.
    func testControlsRoutesCaptureFramesBeforeTheLookSearchAndMemoryPaths() throws {
        let controls = try code("Conversation/ConversationController+Controls.swift")
        let action = try slice(controls, from: "func handle(lensAction action: LensAction, frameId: String, source: ActionSource) {",
                               to: "func handle(lensEvent: LensControllerEvent) {")
        let route = "if routeCaptureLensAction(action, frameId: frameId, source: source) { return }"
        XCTAssertEqual(count(route, in: action), 1, action)
        for later in ["switch action {", "cancelLook(source:", "tools.cancelSearch(", "tools.undoLast()", "choicePicked("] {
            assertOrder(action, route, before: later)
        }
        let router = try slice(try code(capture), from: "func routeCaptureLensAction(", to: "func startCapture(")
        for rule in ["let captureFrame = frameId.hasPrefix(CaptureCard.idPrefix)",
                     "case .add: captureDecision(.add, frameId: frameId, source: source)",
                     "case .cancel where captureFrame || (captureCameraStage && Self.isLookingFrame(frameId)):",
                     "case .choiceA where captureFrame, .choiceB where captureFrame:",
                     "captureDecision(.pick(action == .choiceA ? 0 : 1), frameId: frameId, source: source)",
                     "case .undo where captureFrame:",
                     "await self.captureUndo(source: source, frameId: frameId)",
                     "default: return false"] {
            XCTAssertEqual(count(rule, in: router), 1, rule)
        }
        // The lens's events: a card leaving the lens, and the lens coming back.
        let events = try slice(controls, from: "func handle(lensEvent: LensControllerEvent) {", to: "func speakHeldLines() {")
        let cleared = try slice(events, from: "case .cardCleared(let frameId, let reason):", to: "case .cardChanged(")
        XCTAssertEqual(count("captureCardCleared(frameId: frameId, reason: reason)", in: cleared), 1, cleared)
        let availability = try slice(events, from: "case .availabilityChanged:", to: "case .cardCleared(")
        XCTAssertEqual(count("captureLensAvailable()", in: availability), 1, availability)
    }

    // MARK: - The end of a conversation (critique B1)

    /// ToolRouter.cancelAll (a fresh call, OFF, Forget) resets the capture's turn claims next to the calendar's and the
    /// leave's, and stops only a capture's camera stage, through the look's cancel: a run already reading keeps going (its
    /// result waits for the lens, or goes to the phone).
    func testCancelAllKeepsAReadingRun() throws {
        let router = try code("Realtime/ToolRouter.swift")
        let cancel = try slice(router, from: "func cancelAll() {", to: "func sessionRenewed(")
        assertOrder(cancel, "addOns.calendar.reset()", before: "addOns.capture.book.reset()")
        assertOrder(cancel, "leaveIntentTurn = nil", before: "addOns.capture.book.reset()")
        assertOrder(cancel, "addOns.capture.book.reset()", before: "delegate?.toolRouterCancelLook(reason: \"session\")")
        for never in ["addOns.capture.run", "cancelCapture(", "addOns.capture.lastAdded", "addOns.capture.deferred"] {
            XCTAssertEqual(count(never, in: cancel), 0, never)
        }
        let look = try code("Conversation/ConversationController+Look.swift")
        let cancelLook = try slice(look, from: "func toolRouterCancelLook(reason: String) {", to: "func lookRouteChanged() {")
        XCTAssertEqual(count("cancelCaptureCamera(reason: reason)", in: cancelLook), 1, cancelLook)
        let camera = try slice(try code(capture), from: "func cancelCaptureCamera(reason: String) -> Bool {", to: "func ")
        XCTAssertEqual(count("if let queued = capture.queued {", in: camera), 1, "a capture waiting for its camera: \(camera)")
        XCTAssertEqual(count("if let run = capture.run, run.stage == .camera {", in: camera), 1, "the camera stage only: \(camera)")
        for never in [".reading", ".deciding", ".writing", "cancelCapture("] {
            XCTAssertEqual(count(never, in: camera), 0, never)
        }
        // The gate closing (Pause, standby, End, a call, doff, fold) and a route change stop the camera stage the same way,
        // and a late not-addressed verdict withdraws it.
        let gate = try slice(look, from: "func lookGateClosed(reason: MicReason) {", to: "func toolRouterCancelLook(")
        XCTAssertEqual(count("cancelCaptureCamera(reason: \"gate_\" + reason.rawValue)", in: gate), 1, gate)
        let route = try slice(look, from: "func lookRouteChanged() {", to: "func lookTopicChanged()")
        XCTAssertEqual(count("cancelCaptureCamera(reason: \"route_change\")", in: route), 1, route)
        let verdict = try slice(look, from: "func lookTurnVerdict(itemId: String?, sideTalk: Bool, transcript: String?) {",
                                to: "private func showLookProblem(")
        XCTAssertEqual(count("captureTurnVerdict(itemId: itemId, sideTalk: sideTalk, transcript: transcript)", in: verdict), 1, verdict)
    }

    // MARK: - Same-turn looks (critique M7)

    /// The router answers a look only when its dispatch says so; a same-turn look the capture owns is refused busy with
    /// speak false (at the dispatch, after its permission check, and in Remember), so the model says nothing over it.
    func testTheLookCaseHonoursSpeak() throws {
        let router = try code("Realtime/ToolRouter.swift")
        XCTAssertEqual(count("struct LookDispatch: Sendable { let output: JSONValue let started: Bool", in: router), 1)
        XCTAssertEqual(count("var speak: Bool = true", in: try slice(router, from: "struct LookDispatch: Sendable {", to: "}")), 1)
        let completed = try slice(router, from: "case .look?:", to: "case .remember?, .saveNote?:")
        XCTAssertEqual(count("if dispatch.started { lookStarted = true } else if dispatch.speak { needsAnswer = true }", in: completed), 1,
                       completed)
        let look = try code("Conversation/ConversationController+Look.swift")
        let dispatch = try slice(look, from: "func toolRouterLook(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> LookDispatch {",
                                 to: "private func lookRememberRefusal(")
        XCTAssertEqual(count("if captureOwnsTurn { return captureSameTurnLook(callId: call.callId) }", in: dispatch), 2,
                       "at the dispatch, and again after the permission check (the capture may claim while it ran)")
        assertOrder(dispatch, "if captureOwnsTurn { return captureSameTurnLook(callId: call.callId) }",
                    before: "if purpose == .remember, !experience.flagMemoryImport {")
        let remember = try slice(look, from: "private func runLookRemember(callId: String) async -> LookDispatch {", to: "private var ")
        XCTAssertEqual(count("if captureOwnsTurn { return captureSameTurnLook(callId: callId) }", in: remember), 1, remember)
        let silent = try slice(try code(capture), from: "func captureSameTurnLook(callId: String) -> LookDispatch {", to: "func ")
        XCTAssertEqual(count("LookDispatch(output: LookGuard.refusedOutput(.busy), started: false, speak: false)", in: silent), 1, silent)
    }

    /// The c8 fix-up (the skeptic's nit): a look whose permission check overlapped a capture's drain and route settle
    /// still sees the capture's camera stage after the check (the input is filled again there), so it never starts a
    /// second camera.
    func testALookAfterItsPermissionCheckStillSeesTheCaptureCamera() throws {
        let look = try code("Conversation/ConversationController+Look.swift")
        let guardInput = try slice(look, from: "func lookGuardInput(origin: ResponseOrigin?) -> LookGuardInput {", to: "return i")
        XCTAssertEqual(count("i.lookInFlight = look != nil || camera?.inFlight == true || captureCameraStage", in: guardInput), 1,
                       guardInput)
        let dispatch = try slice(look, from: "input.permission = await camera?.checkPermission() ?? .denied",
                                 to: "if let refusal = LookGuard.evaluate(input) {")
        XCTAssertEqual(count("input.lookInFlight = look != nil || camera?.inFlight == true || captureCameraStage", in: dispatch), 1,
                       dispatch)
    }

    // MARK: - Who starts a capture

    /// Only the capture file calls startCapture: its definition, the problem card's Retry (through the router's
    /// retryFailed) and, since C10, the voice path: one decision (`decideCaptureIntent`) that the phone-intent chain's
    /// capture entry and the declined path share. C11's tool path starts its own runs in the same file (its camera and its
    /// words: testTheToolPathIsTheControllersAndSpeaksOnlyForALine). No button.
    func testOnlyTheVoicePathAndTheRetryStartACapture() throws {
        var calls: [String: Int] = [:]
        for file in try appFiles() {
            let n = count("startCapture(", in: try code(file))
            if n > 0 { calls[file] = n }
        }
        XCTAssertEqual(calls, [capture: 3], "the definition, the Retry path and the voice path: \(calls)")
        let file = try code(capture)
        let retry = try slice(file, from: "func toolRouterRetryCapture(want: CaptureWant, dayWords: String?, timeWords: String?) {",
                              to: "func ")
        XCTAssertEqual(count("startCapture(", in: retry), 1, retry)
        let decide = try slice(file, from: "private func decideCaptureIntent(trigger: String, addressedAfterAll: Bool) {", to: " func ")
        XCTAssertEqual(count("startCapture(intent, origin: .voice)", in: decide), 1, decide)
        XCTAssertEqual(count("decideCaptureIntent(trigger:", in: file), 3, "its definition, the chain's entry and the declined path")
        let declined = try slice(file, from: "func captureDeclinedTranscript(_ text: String, itemId: String) {", to: " func ")
        XCTAssertEqual(count("decideCaptureIntent(trigger: \"declined\", addressedAfterAll: true)", in: declined), 1, declined)
        let router = try code("Realtime/ToolRouter.swift")
        let retried = try slice(router, from: "func retryFailed(frameId: String) -> Bool {", to: "private func cardResult(")
        XCTAssertEqual(count("case .capture(let want, let dayWords, let timeWords): delegate?.toolRouterRetryCapture(want: want, "
                             + "dayWords: dayWords, timeWords: timeWords)", in: retried), 1, retried)
        XCTAssertEqual(count("func toolRouterRetryCapture(want: CaptureWant, dayWords: String?, timeWords: String?) {}", in: router), 1,
                       "a delegate without the capture keeps today's Try again")
        XCTAssertEqual(count("capture_event", in: router), 1, "the tool's name, once (C11)")
    }

    /// C11: the router hands capture_event to the controller with the origin of the response that carried it (the
    /// controller refuses one his own turn did not start), sends its output and asks for a response only when the dispatch
    /// says the model answers (a refusal's line, or a note asking it to call again): a started capture is answered by the
    /// lens, like a started look. A delegate without the capture refuses it as Add from camera off. The controller's answer
    /// is the only one, and the only place a tool capture starts (its camera, and its words, CAP-2). A capture_event call
    /// that streamed claims the turn only from a response his own turn started (the controller checks the call's origin).
    func testTheToolPathIsTheControllersAndSpeaksOnlyForALine() throws {
        let router = try code("Realtime/ToolRouter.swift")
        XCTAssertEqual(count("case captureEvent = \"capture_event\"", in: router), 1)
        let completed = try slice(router, from: "case .captureEvent?:", to: "case nil:")
        for step in ["let dispatch = await delegate.toolRouterCapture(call, origin: self.origins.origin(of: call.responseId))",
                     "output = dispatch.output", "if dispatch.speak { needsAnswer = true }",
                     "output = CaptureMessage.refusedOutput(.captureOff)"] {
            XCTAssertEqual(count(step, in: completed), 1, step)
        }
        XCTAssertEqual(count("needsAnswer = true", in: completed), 2, "the dispatch's speak, and the no-delegate refusal: \(completed)")
        XCTAssertEqual(count("lookStarted = true", in: completed) + count("searchStarted = true", in: completed), 0,
                       "a started capture forces no create")
        let defaults = try slice(router, from: "func toolRouterRetryCapture(want: CaptureWant, dayWords: String?, timeWords: String?) {}",
                                 to: "protocol ToolRouterDelegate: AnyObject {")
        XCTAssertEqual(count("CaptureDispatch(output: CaptureMessage.refusedOutput(.captureOff), started: false, speak: true)",
                             in: defaults), 1, defaults)
        var answers: [String: Int] = [:]
        for file in try appFiles() {
            let n = count("func toolRouterCapture(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> CaptureDispatch",
                          in: try code(file))
            if n > 0 { answers[file] = n }
        }
        XCTAssertEqual(answers, ["Realtime/ToolRouter.swift": 2, capture: 1], "the protocol, its default, and the controller's")
        let file = try code(capture)
        let tool = try slice(file, from: "func toolRouterCapture(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> CaptureDispatch {",
                             to: "func captureToolOriginAllowed(")
        for step in ["guard captureSettings.on else {", "capture.book.toolStep(turn: turn)", "CaptureToolArgs.parse(call.arguments)",
                     "CaptureToolReferent.camera(transcript: toolRouterCurrentTurnUtterance(), recentDated: captureRecentDated())",
                     "CaptureWords.plan(args, now:", "_ = capture.book.toolDispatch(turn: turn, callId: call.callId)"] {
            XCTAssertGreaterThanOrEqual(count(step, in: tool), 1, step)
        }
        let events = try code("Conversation/ConversationController+Events.swift")
        XCTAssertEqual(count("if call.name == CaptureReadRouting.toolName { noteCaptureCallStreamed(call) }", in: events), 1)
        let streamed = try slice(file, from: "func noteCaptureCallStreamed(_ call: RealtimeFunctionCall) {", to: " func ")
        XCTAssertEqual(count("captureToolOriginAllowed(", in: streamed), 1, streamed)
        XCTAssertEqual(CaptureReadRouting.toolName, "capture_event", "one name for the tool (the router's case above)")
    }

    // MARK: - The voice switch-on (C10)

    /// C10: the capture is the phone-intent chain's capture entry, between the calendar and the leave card at all three
    /// trigger points (a tool call, the reply's first words, the transcript), claimed before any await, the reply cancelled
    /// once; its short replies run before the voice commands (after the memory acts); a turn the capture claimed skips
    /// VoiceCommandParser's .look; a capture_event call that streamed first is the tool's; a later reply to the item the phone
    /// took is cancelled as it is created; the declined path asks the capture first and counts what it took as a phone
    /// command; a late decline keeps a claim r2 would answer after all; a model card is kept off this turn's capture card;
    /// the context block carries the capability line; "stop" and "cancel" stop the capture by m20's rule; and the phone's
    /// claims log why (phone_claim, cal's too).
    func testHookOrder() throws {
        let order = PhoneIntentChain.order
        let entry = try XCTUnwrap(order.firstIndex(of: .capture))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: .calendar)), entry)
        XCTAssertLessThan(entry, try XCTUnwrap(order.firstIndex(of: .leave)))
        XCTAssertLessThan(entry, try XCTUnwrap(order.firstIndex(of: .phoneIntentCard)))
        XCTAssertEqual(PhoneIntentEntry.capture.triggers, Set(PhoneIntentTrigger.allCases), "all three trigger points")
        XCTAssertEqual(PhoneIntentEntry.capture.fallbackReason, "capture")
        let chain = try code("Conversation/ConversationController+IntentChain.swift")
        for line in ["case .capture: maybeHandleCaptureIntent(trigger: trigger.rawValue)",
                     "case .capture: return captureClaims(utterance)",
                     "case .capture: return captureCardHolds(responseId: responseId)"] {
            XCTAssertEqual(count(line, in: chain), 1, line)
        }
        XCTAssertEqual(count(".capture: break", in: chain) + count(".capture: return false", in: chain), 0, "no capture slot left empty")
        let file = try code(capture)
        let voice = try slice(file, from: "func maybeHandleCaptureIntent(trigger: String) {", to: "func ")
        XCTAssertEqual(count("decideCaptureIntent(trigger: trigger, addressedAfterAll: false)", in: voice), 1, voice)
        let decide = try slice(file, from: "private func decideCaptureIntent(trigger: String, addressedAfterAll: Bool) {", to: " func ")
        assertOrder(decide, "capture.book.claimForPhone(turn: turn, itemId: itemId)", before: "stopSpeaking(source: .voice, why: \"phone_claim\")")
        assertOrder(decide, "stopSpeaking(source: .voice, why: \"phone_claim\")", before: "startCapture(intent, origin: .voice)")
        XCTAssertEqual(count("await", in: decide), 0, "the claim and the start come before any await")
        XCTAssertEqual(count("VoiceCommandParser.parse(", in: decide), 0, "cal's 'a voice command wins' is not copied (.look)")
        XCTAssertEqual(count("tools.notePhoneIntent(turn: turn)", in: decide), 1, decide)

        let events = try code("Conversation/ConversationController+Events.swift")
        let streamed = "if call.name == CaptureReadRouting.toolName { noteCaptureCallStreamed(call) }"
        XCTAssertEqual(count(streamed, in: events), 1)
        assertOrder(events, streamed, before: "runPhoneIntentChain(.toolCall)")
        let created = try slice(events, from: "case .responseCreated(let responseId, let metadata):", to: "case .functionCallArgumentsDone(")
        XCTAssertEqual(count("captureResponseCreated(responseId)", in: created), 1, created)
        assertOrder(created, "tools.noteResponseCreated(id: responseId, metadata: metadata)", before: "captureResponseCreated(responseId)")
        let transcript = try slice(events, from: "func handleWearerTranscript(", to: "func markAddressed()")
        let command = "if handleCaptureCommand(text) { scheduleContextUpdate() return }"
        XCTAssertEqual(count(command, in: transcript), 1, transcript)
        assertOrder(transcript, "runPhoneIntentChain(.transcript)", before: command)
        assertOrder(transcript, "handleMemoryVoiceAct(text, addressed: turnAddressed ||", before: command)
        assertOrder(transcript, command,
                    before: "let parsed = VoiceCommandParser.parse(text, picture: pictureCommandContext, hands: handsCommandContext)")
        let commands = try slice(transcript, from: "if let command = parsed, gate.isOpen {", to: "scheduleContextUpdate()")
        XCTAssertEqual(count("if command == .look, captureOwnsTurn {", in: commands), 1, commands)
        XCTAssertEqual(count("\"skipped\": \"capture\"", in: commands), 1, commands)
        assertOrder(commands, "if command == .look, captureOwnsTurn {", before: "perform(voiceCommand: command, words: text)")
        assertOrder(transcript, "handsDenyHeldApproval(text)", before: "handleDeclinedTranscript(text, itemId: itemId)")
        XCTAssertEqual(count("func noteSideTalkItem() { if captureKeepsClaimOnDecline() { return } lastSideTalkAt = now", in: events), 1)

        let addressing = try code("Conversation/ConversationController+Addressing.swift")
        let declined = try slice(addressing, from: "func handleDeclinedTranscript(_ text: String, itemId: String) {",
                                 to: "func memoryActAddressed(")
        XCTAssertEqual(count("captureDeclinedTranscript(text, itemId: itemId)", in: declined), 1, declined)
        assertOrder(declined, "captureDeclinedTranscript(text, itemId: itemId)", before: "AddressingRules.isMemoryAct(text)")
        assertOrder(declined, "captureDeclinedTranscript(text, itemId: itemId)", before: "decideDeclineOnWords(item: itemId, transcript: text)")
        let verdict = try slice(addressing, from: "private func declineVerdict(", to: "let afterName = addressingBook.afterBareName(item)")
        XCTAssertEqual(count("|| captureDeclineIsPhoneCommand(item: item, transcript: $0) } ?? false", in: verdict), 1, verdict)

        let delegate = try code("Conversation/ConversationController+ToolDelegate.swift")
        let present = try slice(delegate, from: "func toolRouterPresentCard(_ args: ShowCardArgs, callId: String, unsureEvidence:",
                                to: "var context = lc.validationContext(now: now)")
        XCTAssertEqual(count("if captureCardThisTurn {", in: present), 1, present)
        XCTAssertEqual(count("kept.note = CaptureMessage.keptNote", in: present), 1, present)
        assertOrder(present, "\"calendar_kept\"", before: "\"capture_kept\"")
        assertOrder(present, "\"capture_kept\"", before: "\"leave_kept\"")

        let controls = try code("Conversation/ConversationController+Controls.swift")
        let build = try slice(controls, from: "func buildContext() -> ConversationContext {", to: "func sendContextNow() {")
        XCTAssertEqual(count("leaveLine: leave?.text, leaveUrgent: leave?.urgent ?? false, capabilityLines: captureCapabilityLines())",
                             in: build), 1, build)
        let perform = try slice(controls, from: "func perform(voiceCommand command: VoiceCommand, words: String? = nil, sideTalk: Bool = false) {",
                                to: "case .undo:")
        let stop = try slice(perform, from: "case .stop:", to: "case .cancelTool:")
        let stopCall = "captureVoiceStop(asterWasSpeaking: wasSpeaking, words: words, sideTalk: sideTalk)"
        // The merge of main's quality round 3: a spoken "stop" takes main's one wearer Stop step, which stops the speech, so
        // Aster's speaking is read before that step.
        assertOrder(stop, "let wasSpeaking = asterSpeaking", before: "wearerStop(source: .voice)")
        let wearerStop = try slice(controls, from: "func wearerStop(source: ActionSource) {",
                                   to: "func handle(lensAction action: LensAction,")
        XCTAssertEqual(count("stopSpeaking(source: source)", in: wearerStop), 1, wearerStop)
        assertOrder(stop, "cancelLook(source: \"voice_stop\")", before: stopCall)
        let cancelTool = try slice(perform + " END", from: "case .cancelTool:", to: " END")
        assertOrder(cancelTool, "let wasSpeaking = asterSpeaking", before: stopCall)
        let rule = try slice(file, from: "func captureVoiceStop(asterWasSpeaking: Bool, words: String?, sideTalk: Bool) {", to: " func ")
        assertOrder(rule, "if cancelCaptureCamera(reason: \"voice_stop\") { return }", before: "CaptureVoiceStop.takesCard(")
        // The c10 fix-up: the words go with every transcript's command, and r2's declined path says they were side talk.
        XCTAssertEqual(count("perform(voiceCommand: command, words: text, sideTalk: true)", in: declined), 1, declined)
        XCTAssertEqual(count("perform(voiceCommand: command, words: text)", in: transcript), 1, transcript)

        let session = try code("Conversation/ConversationController+Session.swift")
        XCTAssertEqual(count("func stopSpeaking(source: ActionSource, why: String? = nil) {", in: session), 1)
        XCTAssertEqual(count("if let why { data[\"why\"] = .string(why) }", in: session), 1)
        let calendar = try code("Conversation/ConversationController+Calendar.swift")
        XCTAssertEqual(count("if cancelled { stopSpeaking(source: .voice, why: \"phone_claim\") }", in: calendar), 1)
    }
}
