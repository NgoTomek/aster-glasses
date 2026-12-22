// Wave 2 capture C7 (docs/wave2/capture-design.md §1.1, §1.3, §2.8, §2.9 and §5.3 with its Critique M11 and M12; the build
// plan's C7): the phone's capture services, pinned on the app files this hostless target cannot run (the AppModel+Capture
// wiring, the camera, the EventKit writer). Nothing triggers a capture in this build (C8 does); these pins hold what the
// founder decided for it:
// - the look keeps today's camera stream (.hvc1, .medium, 15 fps) at every call, and only a capture asks for Developer ›
//   Capture stream's, falling back once to the look's own when addCamera refuses it; `cam_add` logs what was asked for;
// - the photo is read through the live import route directly (never MemoryImporter, which keeps the original; never
//   behind flagMemoryImport), and the vault note is a lens save from the glasses with no document;
// - one EventKit store (UpcomingSource's), the Reminders ask only in the writer, and nothing asked at launch;
// - the unlock observer is registered once; C8 sets its hook, once, to finish the write a locked phone deferred.
// Nothing here is hardware-verified, and nothing here says what the glasses accept.

import XCTest

final class CaptureServicesWiringTests: XCTestCase {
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

    /// The argument text of every call of `name(` in `text` (up to its matching parenthesis).
    private func arguments(of name: String, in text: String) -> [String] {
        var out: [String] = []
        var rest = text[...]
        while let open = rest.range(of: name + "(") {
            var depth = 1
            var i = open.upperBound
            while i < rest.endIndex, depth > 0 {
                if rest[i] == "(" { depth += 1 } else if rest[i] == ")" { depth -= 1 }
                if depth > 0 { i = rest.index(after: i) }
            }
            out.append(String(rest[open.upperBound..<i]))
            rest = i < rest.endIndex ? rest[rest.index(after: i)...] : rest[rest.endIndex...]
        }
        return out
    }

    /// Every Swift file of the app, by its path under AsterPocket/.
    private func appFiles() throws -> [String] {
        let root = app.path + "/"
        let walker = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path), "no \(root)")
        return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
    }

    // MARK: - The camera (design §1.1, §5.3)

    /// "Pin it": every look keeps exactly today's stream (.hvc1, .medium, 15 fps). captureOnce's two new parameters default
    /// to it, and no look call passes either: the look's own capture, Remember, the magnifier and Developer › Test camera.
    /// Only a capture's still (AppModel+Capture) asks for another, and `cam_add` logs the config that was asked for.
    func testTheLookKeepsTodaysCameraStream() throws {
        let camera = try code("Glasses/GlassesCamera.swift")
        XCTAssertEqual(count("func captureOnce(deadline: Double = LookTimeline.captureDeadline, resolution: StreamingResolution = "
                             + ".medium, frameRate: UInt = 15) async throws -> CapturedStill {", in: camera), 1, "today's defaults")
        XCTAssertEqual(count("StreamConfiguration(", in: camera), 1, "one stream configuration")
        XCTAssertEqual(count("StreamConfiguration(videoCodec: .hvc1, resolution: resolution, frameRate: frameRate)", in: camera), 1)
        XCTAssertEqual(count("log.log(\"cam_add\", data: [\"codec\": \"hvc1\", \"resolution\": .string(Self.resolutionName(resolution)), "
                             + "\"fps\": .int(Int(frameRate))])", in: camera), 1, "cam_add logs the config used")
        XCTAssertEqual(count("case .medium: return \"medium\"", in: camera), 1, "the look's own still logs resolution medium")
        // Every call outside the declaration, file by file: the look's sites pass no stream, only the capture's do.
        var sites: [String: [String]] = [:]
        for file in try appFiles() {
            let calls = arguments(of: "captureOnce", in: try code(file)).filter { !$0.hasPrefix("deadline: Double") }
            if !calls.isEmpty { sites[file] = calls }
        }
        XCTAssertEqual(sites["Conversation/ConversationController+Look.swift"],
                       ["deadline: LookTimeline.captureDeadline", "deadline: LookTimeline.captureDeadline"])
        XCTAssertEqual(sites["Conversation/ConversationController+Controls.swift"], [""], "the magnifier")
        XCTAssertEqual(sites["App/AppModel.swift"], [""], "Developer › Test camera")
        XCTAssertEqual(sites["App/AppModel+Capture.swift"],
                       ["deadline: LookTimeline.captureDeadline, resolution: stream.datResolution, frameRate: stream.datFrameRate",
                        "deadline: LookTimeline.captureDeadline, resolution: fallback.datResolution, frameRate: fallback.datFrameRate"])
        XCTAssertEqual(Set(sites.keys), ["Conversation/ConversationController+Look.swift", "Conversation/ConversationController+Controls.swift",
                                         "App/AppModel.swift", "App/AppModel+Capture.swift"], "\(sites)")
    }

    /// Developer › Capture stream (High · 7 by default, M18), and once more with the look's own stream when addCamera
    /// refuses that config (both addCamera refusals say so); any other failure is the capture's.
    func testACaptureAsksForItsStreamAndFallsBackOnce() throws {
        let camera = try code("Glasses/GlassesCamera.swift")
        XCTAssertEqual(count("throw LookCaptureError(.noSession, addCameraRefused: true)", in: camera), 1, "addCamera returned nil")
        XCTAssertEqual(count("throw LookCaptureError(.internalError, addCameraRefused: true)", in: camera), 1, "addCamera threw")
        XCTAssertEqual(count("addCameraRefused: true", in: camera), 2, "only the two addCamera refusals")
        let still = try slice(try code("App/AppModel+Capture.swift"), from: "func captureStill() async throws -> CapturedStill {",
                              to: " } }")
        for step in ["let stream = settings.experience.captureStream",
                     "catch let error as LookCaptureError where error.addCameraRefused {",
                     "guard let fallback = stream.fallbackAfterRefusal else { throw error }",
                     "log.log(\"cam_config_fallback\", data: [\"from\": .string(stream.rawValue), \"to\": .string(fallback.rawValue)])"] {
            XCTAssertEqual(count(step, in: still), 1, step)
        }
        XCTAssertEqual(count("camera.captureOnce(", in: still), 2, "the stream, then at most once the look's")
    }

    /// The fallback is the look's own stream, tried once: from Medium · 15 there is nothing further to try. Medium · 15 is
    /// what the look sends and `cam_add` logs ("medium", 15 fps).
    func testTheFallbackIsTheLookStreamAndOnlyOnce() {
        XCTAssertEqual(CaptureStream.high7.fallbackAfterRefusal, .medium15)
        XCTAssertEqual(CaptureStream.high15.fallbackAfterRefusal, .medium15)
        XCTAssertNil(CaptureStream.medium15.fallbackAfterRefusal, "never a second fallback")
        XCTAssertEqual(CaptureStream.allCases.compactMap(\.fallbackAfterRefusal).compactMap(\.fallbackAfterRefusal), [])
        XCTAssertEqual(CaptureStream.medium15.resolution, "medium")
        XCTAssertEqual(CaptureStream.medium15.frameRate, 15)
        XCTAssertEqual(ExperienceSettings().captureStream, .high7, "Developer › Capture stream's default (M18) is unchanged")
    }

    // MARK: - The read and the note (design §2.8; the build plan's C7)

    /// The live import route, straight: G1's import body (origin glasses, one image, no hint, notes or schedules) to
    /// `api.memoryImport`, read from the model's current client at each call. Never MemoryImporter (it would keep the photo as
    /// an original), never behind flagMemoryImport. The vault note after an add is a lens save from the glasses, with no
    /// document; Undo is the vault's own.
    func testTheReadIsTheImportRouteAndTheNoteALensSave() throws {
        let file = try code("App/AppModel+Capture.swift")
        let wire = try slice(file, from: "func wireCapture() {", to: " func captureStill()")
        for step in ["CaptureRequestBuilder.importBody(imageBase64: imageBase64, mime: mime, jobId: jobId, "
                        + "timezone: TimeZone.current.identifier, at: at)",
                     "return try await self.api.memoryImport(body)",
                     "self.vault.saveImported(MemorySaveRequest(text: text, source: .lensSave, surface: .lens, "
                        + "sourceConversation: conversation), importOrigin: ImportOrigin.glasses, documentId: nil)",
                     "await self?.vault.undoSave(id: id) ?? false"] {
            XCTAssertEqual(count(step, in: wire), 1, step)
        }
        for never in ["MemoryImporter", "flagMemoryImport", "write(to:", "FileManager", "createFile"] {
            XCTAssertEqual(count(never, in: file), 0, never)
        }
    }

    /// C11: the capture route (POST /api/device/capture/read, C13's) has its own client and body: C4's capture body (job,
    /// timezone, at, want, image) to `api.captureRead`, read from the model's current client at each call, handed to the
    /// run beside the import route's. Whether it is tried is the run's (only while the session pins capture_event).
    func testTheCaptureRouteIsReadThroughItsOwnClient() throws {
        let wire = try slice(try code("App/AppModel+Capture.swift"), from: "func wireCapture() {", to: " func captureStill()")
        for step in ["CaptureRequestBuilder.captureBody(imageBase64: imageBase64, mime: mime, jobId: jobId, "
                        + "timezone: TimeZone.current.identifier, at: at, want: want)",
                     "return try await self.api.captureRead(body)",
                     "capture.readCapture = services.readCapture"] {
            XCTAssertEqual(count(step, in: wire), 1, step)
        }
        let client = try code("Aster/AsterAPI+Capture.swift")
        XCTAssertEqual(count("static let captureReadRoute = \"/api/device/capture/read\"", in: client), 1)
        XCTAssertEqual(count("static let captureReadTimeoutSeconds: TimeInterval = CaptureTiming.captureRouteDeadline", in: client), 1)
        XCTAssertEqual(count("try await sendJSON(route: Self.captureReadRoute, method: \"POST\", body: body, device: try currentDevice(), "
                             + "timeout: Self.captureReadTimeoutSeconds)", in: client), 1, client)
    }

    // MARK: - EventKit, permissions and the unlock (design §1.3; critique M11)

    /// One store: the writer is made over UpcomingSource's (internal since leave-now L10) and never makes its own.
    /// Reminders are asked for only in the writer's requestAccess (C10's activation ask, below, goes through it too);
    /// wireCapture asks for nothing, takes no photo and posts nothing, and the notice never asks for notification permission.
    func testOneStoreAndNothingAskedAtLaunch() throws {
        let file = try code("App/AppModel+Capture.swift")
        let wire = try slice(file, from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("CaptureCalendarWriter(store: upcoming.eventStore, log: log)", in: wire), 1, wire)
        XCTAssertEqual(count("EKEventStore(", in: try code("App/CaptureCalendarWriter.swift")), 0, "no third store")
        for never in ["requestAccess", "requestFullAccess", "requestAuthorization", "requestPermission", "captureOnce"] {
            XCTAssertEqual(count(never, in: wire), 0, never)
        }
        XCTAssertEqual(count("requestAuthorization", in: file), 0, "the notice never asks for notification permission")
        var reminderAsks: [String: Int] = [:]
        for path in try appFiles() {
            let n = count("requestFullAccessToReminders", in: try code(path))
            if n > 0 { reminderAsks[path] = n }
        }
        XCTAssertEqual(reminderAsks, ["App/CaptureCalendarWriter.swift": 1], "the Reminders ask is the writer's only")
        let ask = try slice(try code("App/CaptureCalendarWriter.swift"),
                            from: "func requestAccess(_ want: CaptureWant) async -> CalendarAccess {", to: " func ")
        XCTAssertEqual(count("requestFullAccessToReminders()", in: ask), 1, ask)
        XCTAssertEqual(count("guard app.applicationState == .active, app.isProtectedDataAvailable else {", in: ask), 1,
                       "never asked from the background or with the phone locked")
    }

    /// W2 capture C10 (founder decision CAP-5's default, design §2.8): Aster coming to the front asks for Reminders once while
    /// Add from camera is on, through the writer (with Aster in front and the phone unlocked only), never after a No
    /// (CaptureReminderAsk), from AppModel's one line in sceneDidChange("active") and nowhere else; it never asks for the
    /// calendar (that is asked at his ask, his pinch or Settings' Allow).
    func testRemindersAreAskedAtActivationOnlyThroughTheWriter() throws {
        let model = try code("App/AppModel.swift")
        let scene = try slice(model, from: "func sceneDidChange(_ phase: String) {", to: "func applyBaseURL(")
        let active = try slice(scene, from: "if phase == \"active\" {", to: "} else {")
        XCTAssertEqual(count("captureAppBecameActive()", in: active), 1, active)
        var callers: [String: Int] = [:]
        for path in try appFiles() {
            let text = try code(path)
            let n = count("captureAppBecameActive()", in: text) - count("func captureAppBecameActive()", in: text)
            if n > 0 { callers[path] = n }
        }
        XCTAssertEqual(callers, ["App/AppModel.swift": 1], "one line, in the active scene")
        let file = try code("App/AppModel+Capture.swift")
        let ask = try slice(file, from: "func captureAppBecameActive() {", to: " func ")
        XCTAssertEqual(count("CaptureReminderAsk.shouldAsk(captureOn: settings.experience.captureCalendar,", in: ask), 1, ask)
        XCTAssertEqual(count("writer.requestAccess(.reminder)", in: ask), 1, ask)
        XCTAssertEqual(count("requestAccess(.calendar)", in: ask), 0, "the calendar is never asked here")
        XCTAssertEqual(count("requestFullAccess", in: ask), 0, "only through the writer")
    }

    /// Critique M11: the unlock C8's deferred write waits for is observed once. Its hook did nothing until C8; C8 sets it, once,
    /// to the capture run's unlock, which finishes the write his pinch approved while the phone was locked (what the unlock
    /// does is CaptureHostTests' testLockedWriteIsDeferredAndCompletesOnUnlock).
    func testTheUnlockObserverIsOneAndFinishesTheDeferredWrite() throws {
        let file = try code("App/AppModel+Capture.swift")
        let wire = try slice(file, from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("forName: UIApplication.protectedDataDidBecomeAvailableNotification", in: file), 1)
        XCTAssertEqual(count("forName: UIApplication.protectedDataDidBecomeAvailableNotification", in: wire), 1)
        XCTAssertEqual(count("MainActor.assumeIsolated { services?.onUnlock() }", in: wire), 1)
        XCTAssertEqual(count("var onUnlock: @MainActor () -> Void = {}", in: file), 1)
        XCTAssertEqual(count("onUnlock =", in: file), 1, "set once, by C8's wiring")
        XCTAssertEqual(count("services.onUnlock = { [weak self] in self?.conversation.captureUnlocked() }", in: wire), 1, wire)
        XCTAssertEqual(count("captureServices = services", in: wire), 1)
    }

    /// The c8 fix-up (critique M11): an unlock while Aster was suspended, or a relaunch, brings no
    /// protectedDataDidBecomeAvailable, so coming to the front with protected data available calls the same unlock hook,
    /// once observed: what waits for the unlock in the inbox is written then (CaptureHostTests'
    /// testADeferredWriteSurvivesARelaunch).
    func testComingToTheFrontFinishesWhatWaitsForTheUnlock() throws {
        let file = try code("App/AppModel+Capture.swift")
        let wire = try slice(file, from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("forName: UIApplication.didBecomeActiveNotification", in: file), 1)
        XCTAssertEqual(count("forName: UIApplication.didBecomeActiveNotification", in: wire), 1)
        XCTAssertEqual(count("MainActor.assumeIsolated { if UIApplication.shared.isProtectedDataAvailable { services?.onUnlock() } }",
                             in: wire), 1, wire)
        let hook = try XCTUnwrap(wire.range(of: "services.onUnlock = { [weak self] in self?.conversation.captureUnlocked() }"))
        let front = try XCTUnwrap(wire.range(of: "forName: UIApplication.didBecomeActiveNotification"))
        XCTAssertLessThan(hook.lowerBound, front.lowerBound, "the hook is set before either observer can call it")
    }

    // MARK: - The inbox at launch and at a master key change (critique M12)

    /// What waited on the phone before this launch is read once at launch (`inbox.refresh()`), and a master key change (a
    /// restore adopted the iCloud Keychain copy) seals the items again under the new key (`vault.onKeyChanged`), so the
    /// next launch still reads them. What the rekey does is CaptureInboxRulesTests'.
    func testTheInboxIsReadAtLaunchAndSealedAgainOnAKeyChange() throws {
        let wire = try slice(try code("App/AppModel+Capture.swift"), from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("vault.onKeyChanged.append { [weak inbox] in inbox?.rekey() }", in: wire), 1, wire)
        XCTAssertEqual(count("onKeyChanged", in: wire), 1, "one key-change hook")
        XCTAssertEqual(count("inbox.refresh()", in: wire), 1, "read once at launch")
        let rekey = try slice(try code("App/CaptureInbox.swift"), from: "func rekey() {", to: " }")
        XCTAssertEqual(count("store.rekey(now: now())", in: rekey), 1, rekey)
    }
}
