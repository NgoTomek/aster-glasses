// GlassesInputs: optional MWDATInputs capability (EXPERIMENTAL in DAT 1.0.0).
// Owner: P2 (was G1).
//
// Contract (INTERFACES.md "Glasses"):
// - Off by default. Subscribing to `.neuralBand` takes over the band swipe that
//   scrolls Display cards, so `attach(includeNeuralBand:)` makes it explicit.
// - `.back` is "Not currently delivered by real glasses" (Meta docs): never
//   map an essential action to it. Interrupt = voice barge-in or lens Stop.
//   `.back` events are still forwarded and logged, in case they do arrive.
// - Every event is logged ("input_event" with type + source + device
//   timestampMs + phone mono clock) and yielded as a SwiftUI-safe
//   `GlassesInputEvent`.
// - Docs: `addInputs` returns nil unless the session is `.started`; adding the
//   capability starts it (no public start()); the app must have Inputs enabled
//   in the Wearables Developer Center (`InputsError.permissionDenied` otherwise);
//   a terminal error ends the event stream while the capability stays attached.
//   None of this has been observed on hardware.
// - Band Talk (LENS_EXPERIENCE.md §6.1, PM 29): only behind the dev flag
//   `flagExperimentalBandTalk` (`bandTalkEnabled`). A Neural Band select while nothing
//   Aster sent is on the lens calls `onBandTalk` (AppModel turns it into
//   `GlassesDirective.talkRequested(.bandTalk)`, a deliberate act, T1). Never in shipping
//   builds: subscribing to the band takes over the native swipe. Nothing is mapped to Back.

import Foundation
import MWDATCore
import MWDATInputs

enum GlassesInputEvent: Sendable, Equatable {
    case select(source: String, timestampMs: Int64)
    case nav(direction: String, source: String, timestampMs: Int64)
    case back(source: String, timestampMs: Int64)
    case button(source: String, timestampMs: Int64)
    case capture(press: String, source: String, timestampMs: Int64)
    case drag(action: String, x: Float, y: Float, dx: Float, dy: Float, source: String, timestampMs: Int64)
}

enum GlassesInputsError: Error, Sendable {
    case unavailable
    case sdk(String)
}

@MainActor
final class GlassesInputs {
    let events: AsyncStream<GlassesInputEvent>
    private let continuation: AsyncStream<GlassesInputEvent>.Continuation
    private(set) var isAttached = false
    /// Mirror of `InputsState` ("inactive", "activating", "active", "deactivating").
    private(set) var stateName = "detached"
    private(set) var lastError: String?

    /// Optional direct callback (main actor), in addition to `events`.
    var onEvent: (@MainActor (GlassesInputEvent) -> Void)?
    /// Dev flag `flagExperimentalBandTalk`: a band pinch on a blank lens = Talk (§6.1) [HW H3].
    var bandTalkEnabled = false
    /// True when no Aster frame is on the lens (a pinch then has no button to land on).
    /// Unset = never blank (band Talk stays off).
    var lensIsBlank: (@MainActor () -> Bool)?
    /// Band Talk request (wired by AppModel to `glasses.emit(.talkRequested(.bandTalk))`).
    var onBandTalk: (@MainActor () -> Void)?

    private let log: ProbeLog
    private var inputs: Inputs?
    private var pump: Task<Void, Never>?
    private var tokens: [any AnyListenerToken] = []
    private var generation = 0
    /// Drag `.move` events can be frequent; log at most one per this interval.
    var dragLogIntervalMs: Double = 100
    private var lastDragLogNs: UInt64 = 0

    init(log: ProbeLog = .shared) {
        self.log = log
        var captured: AsyncStream<GlassesInputEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(64)) { captured = $0 }
        self.continuation = captured
    }

    /// Adds Inputs to a started session. `includeNeuralBand` adds `.neuralBand`
    /// and `.neuralBandDrag` sources (takes over band swipe on cards).
    func attach(to session: DeviceSession, includeNeuralBand: Bool) throws {
        if inputs != nil { detach(from: session) }
        var sources: Set<InputSource> = [.captouch, .captureButton, .actionButton]
        if includeNeuralBand { sources.formUnion([.neuralBand, .neuralBandDrag]) }
        let attached: Inputs?
        do {
            attached = try session.addInputs(configuration: InputsConfiguration(sources: sources, consumeBack: false))
        } catch {
            log.log("inputs_attach", data: ["ok": false, "error": .string(error.description)])
            throw GlassesInputsError.sdk(error.description)
        }
        guard let inputs = attached else {
            log.log("inputs_attach", data: ["ok": false, "error": "unavailable"])
            throw GlassesInputsError.unavailable
        }
        generation += 1
        let gen = generation
        self.inputs = inputs
        isAttached = true
        lastError = nil
        stateName = String(describing: inputs.state)

        tokens.append(inputs.statePublisher.listen { [weak self] state in
            Task { @MainActor in self?.handleState(state, generation: gen) }
        })
        tokens.append(inputs.errorPublisher.listen { [weak self] error in
            Task { @MainActor in self?.handleError(error, generation: gen) }
        })
        // The SDK stream has room for one reader: drained exactly once, here.
        let stream = inputs.events
        pump = Task { [weak self] in
            for await event in stream {
                guard let self, gen == self.generation else { return }
                self.receive(event)
            }
            self?.log.log("inputs_stream_ended", data: ["current": .bool(gen == self?.generation)])
        }
        log.log("inputs_attach", data: ["ok": true, "neural_band": .bool(includeNeuralBand),
                                        "state": .string(stateName)])
    }

    func detach(from session: DeviceSession?) {
        generation += 1
        pump?.cancel()
        pump = nil
        tokens.removeAll()
        var removeError: String?
        if inputs != nil, let session {
            do { try session.removeInputs() } catch { removeError = error.description }
        }
        inputs = nil
        isAttached = false
        stateName = "detached"
        var data: [String: JSONValue] = [:]
        if let removeError { data["remove_error"] = .string(removeError) }
        log.log("inputs_detach", data: data)
    }

    // MARK: - SDK callbacks (main actor)

    private func handleState(_ state: InputsState, generation gen: Int) {
        guard gen == generation else { return }
        stateName = String(describing: state)
        log.log("inputs_state", data: ["state": .string(stateName)])
    }

    private func handleError(_ error: InputsError, generation gen: Int) {
        guard gen == generation else { return }
        lastError = error.description
        log.log("inputs_error", data: ["error": .string(error.description)])
    }

    private func receive(_ event: InputEvent) {
        let mapped = Self.map(event)
        let now = ProbeClock.monoNs()
        var shouldLog = true
        if case .drag(let action, _, _, _, _, _, _) = event, action == .move {
            shouldLog = ProbeClock.ms(from: lastDragLogNs, to: now) >= dragLogIntervalMs
            if shouldLog { lastDragLogNs = now }
        }
        if shouldLog {
            var data: [String: JSONValue] = [
                "type": .string(Self.typeName(mapped)),
                "source": .string(Self.name(event.source)),
                "device_ts_ms": .int(Int(event.timestampMs)),
            ]
            switch mapped {
            case .nav(let direction, _, _): data["direction"] = .string(direction)
            case .capture(let press, _, _): data["press"] = .string(press)
            case .drag(let action, let x, let y, let dx, let dy, _, _):
                data["action"] = .string(action)
                data["x"] = .double(Double(x)); data["y"] = .double(Double(y))
                data["dx"] = .double(Double(dx)); data["dy"] = .double(Double(dy))
            case .back: data["note"] = "back_is_documented_as_not_delivered"
            default: break
            }
            log.log("input_event", data: data)
        }
        continuation.yield(mapped)
        onEvent?(mapped)
        if bandTalkEnabled, case .select(let source, _) = mapped, source == "neuralBand",
           lensIsBlank?() ?? false {
            log.log("band_talk", data: ["source": .string(source)])
            onBandTalk?()
        }
    }

    // MARK: - Mapping

    private static func map(_ event: InputEvent) -> GlassesInputEvent {
        switch event {
        case .select(let source, let ts):
            return .select(source: name(source), timestampMs: ts)
        case .nav(let direction, let source, let ts):
            return .nav(direction: name(direction), source: name(source), timestampMs: ts)
        case .back(let source, let ts):
            return .back(source: name(source), timestampMs: ts)
        case .button(_, let source, let ts):
            return .button(source: name(source), timestampMs: ts)
        case .capture(let press, let source, let ts):
            return .capture(press: name(press), source: name(source), timestampMs: ts)
        case .drag(let action, let x, let y, let dx, let dy, let source, let ts):
            return .drag(action: name(action), x: x, y: y, dx: dx, dy: dy, source: name(source), timestampMs: ts)
        @unknown default:
            // A future SDK event type; surfaced as a button with a marker source
            // so it is logged without changing the public enum.
            return .button(source: "unknown_event:" + name(event.source), timestampMs: event.timestampMs)
        }
    }

    private static func typeName(_ event: GlassesInputEvent) -> String {
        switch event {
        case .select: return "select"
        case .nav: return "nav"
        case .back: return "back"
        case .button: return "button"
        case .capture: return "capture"
        case .drag: return "drag"
        }
    }

    static func name(_ source: InputSource) -> String {
        switch source {
        case .captouch: return "captouch"
        case .neuralBand: return "neuralBand"
        case .captureButton: return "captureButton"
        case .actionButton: return "actionButton"
        case .neuralBandDrag: return "neuralBandDrag"
        case .unknown: return "unknown"
        }
    }

    static func name(_ direction: NavDirection) -> String {
        switch direction {
        case .up: return "up"
        case .down: return "down"
        case .left: return "left"
        case .right: return "right"
        }
    }

    static func name(_ press: CapturePressType) -> String {
        switch press {
        case .shortPress: return "shortPress"
        case .hold: return "hold"
        case .doublePress: return "doublePress"
        }
    }

    static func name(_ action: DragAction) -> String {
        switch action {
        case .down: return "down"
        case .move: return "move"
        case .up: return "up"
        }
    }
}
