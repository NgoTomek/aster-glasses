// Mock data for SwiftUI previews and simulator smoke runs. Owner: P5.
// Nothing here is real user data; it never ships to the lens.

import Foundation

enum PreviewData {
    static let compareFrame = LensFrames.card(
        id: "c_preview",
        .compare(topic: "Trains to Leeds · Tue",
                 rows: [CompareRow(label: "09:10", value: "£24 · 2h10"), CompareRow(label: "09:40", value: "£31 · 1h55")],
                 pick: 0, provenance: .sources("nationalrail.co.uk", more: 1)),
        rail: LensRail(.listening, primary: .done, secondary: .sources))

    static let mirror = LensMirror(frame: compareFrame, sentAt: Date(timeIntervalSinceNow: -40), ok: true)

    static func home(_ voice: VoiceState, lens: LensAvailability = .available, cause: LensLossCause? = nil,
                     paired: Bool = true, memo: MemoPhase = .idle, now: Double = 0) -> HomePresentation {
        var i = NowInput()
        i.memoPhase = memo
        i.now = now
        i.voice = voice
        i.lens = lens
        i.lensCause = cause
        i.glassesConnected = true
        i.paired = paired
        i.voiceReady = paired
        i.savedNotesCount = 2
        return HomePresentation.make(i)
    }

    static let conversations: [ConversationRecord] = {
        let now = Date()
        var a = ConversationRecord(id: UUID(), startedAt: now.addingTimeInterval(-3600), endedAt: now.addingTimeInterval(-3300),
                                   topic: "Trains to Leeds")
        a.lines = [HistoryLine(id: UUID(), speaker: .you, text: "Aster, trains to Leeds on Tuesday morning?", at: a.startedAt),
                   HistoryLine(id: UUID(), speaker: .aster, text: "The 09:10 is cheapest at £24 and takes 2 hours 10.",
                               at: a.startedAt.addingTimeInterval(3))]
        a.cards = [HistoryCardEntry(id: UUID(), kind: "compare", summary: "Trains to Leeds · 09:10 £24 · 09:40 £31",
                                    sent: true, at: a.startedAt.addingTimeInterval(3))]
        a.sources = [HistorySourceLink(title: "National Rail", url: "https://www.nationalrail.co.uk")]
        var b = ConversationRecord(id: UUID(), startedAt: now.addingTimeInterval(-86_400 - 600), endedAt: nil,
                                   topic: "Reset the router")
        b.lines = [HistoryLine(id: UUID(), speaker: .you, text: "How do I reset the router?", at: b.startedAt)]
        return [a, b]
    }()

    static let memory: [MemoryItem] = [
        MemoryItem(id: "m1", fact: "Sam's flat is 4B", savedAt: Date(timeIntervalSinceNow: -7 * 86_400)),
        MemoryItem(id: "m2", fact: "Locker 214, 2nd floor", savedAt: Date()),
        MemoryItem(id: "m3", fact: "Prefers aisle seats", savedAt: nil),
    ]

    /// Build A: two memos for the Memos list preview (invented; never real data).
    static let memos: [VoiceMemo] = [
        VoiceMemo(id: "memo1", createdAt: Date(timeIntervalSinceNow: -1800), durationSeconds: 161,
                  title: "Kitchen quote with Sam", summary: "Sam quoted £4,200 for the kitchen; work can start on the 14th.",
                  todos: ["Send Sam the floor plan", "Check the deposit terms"],
                  transcript: "Okay so the quote is four thousand two hundred…", levels: nil),
        VoiceMemo(id: "memo2", createdAt: Date(timeIntervalSinceNow: -90_000), durationSeconds: 48,
                  title: "Gift ideas", summary: "Ideas for Mum's birthday.", todos: [],
                  transcript: "Maybe the blue scarf, or the book…", levels: nil),
    ]

    static var setupEvidence: SetupEvidence {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.registered = true
        e.glassesConnected = true
        e.paired = true
        return e
    }
}
