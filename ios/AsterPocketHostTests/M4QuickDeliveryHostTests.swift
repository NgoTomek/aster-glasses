// Patch M4 crash hunt (2 Oct): the whole quick-result path that crashed on the founder's phone, end to end in the
// Debug app: a model `quick_search` call -> ToolRouter.startQuick -> AsterAPI.quickSearch (stubbed HTTP, no network)
// -> ToolRouter.deliverQuick -> ConversationController.toolRouterPresentResultCard(visual:) -> presentRouterAppCard
// -> LensController.presentAppCard -> install. Runtime exclusivity checks are on (Debug, hosted). The realtime call
// is not connected (its sends fail quietly); the display is the Debug stand-in. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

/// Answers every request with one canned quick-search body (no network).
final class StubQuickURLProtocol: URLProtocol {
    static let body = Data("""
    {"answer":"A Pret flat white is £3.95 in London.","facts":["Flat white · £3.95"],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"fact":{"value":"£3.95","label":"Pret flat white"},
     "visual":{"type":"fact","value":"£3.95","label":"Pret flat white","source":"Pret menu"},
     "model":"stub","elapsedMs":900}
    """.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

@MainActor
final class M4QuickDeliveryHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!

    func testQuickResultDeliveryInstallsTheCardWithoutCrashing() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubQuickURLProtocol.self]
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        let api = AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: config))
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        let tools = ToolRouter(api: api)
        let conversation = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                                  tools: tools, speech: SpeechSource(), api: api)
        conversation.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        conversation.lensController = lens
        // A live call with the floor free (the realtime channel itself is not connected: its sends fail quietly).
        conversation.phase = .live
        conversation.channelOpen = true
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()

        tools.handleCompleted([RealtimeFunctionCall(callId: "call_quick_e2e", name: "quick_search",
                                                    arguments: #"{"query":"price of a Pret flat white","label":"Pret prices"}"#,
                                                    itemId: nil, responseId: nil)],
                              responseHadAudio: false)
        // The stubbed answer arrives at once; delivery waits for the floor and the 600 ms image window at most.
        let deadline = Date().addingTimeInterval(8)
        while lens.debugCardIdForTests == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(lens.debugCardIdForTests, "the quick result's card was installed (the crashing frames ran)")
        XCTAssertEqual(lens.availability, .available)
    }
}
