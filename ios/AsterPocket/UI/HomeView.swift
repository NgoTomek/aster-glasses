// Home: the pocket status (UI_SPEC §6.7). Owner: U (BIG_ROUND_PLAN §4; was NowView).
//
// Layout: the wordmark and the gear in the navigation bar, then flexible space, then ONE
// bottom-anchored stack in the thumb zone: state word · fact line (+ the status line) · privacy
// fact · lens line and notes · Recent conversations › and Saved notes › with their lives-in
// lines · the one contextual primary (or a quiet line).
// - No note text, no answer, no lens mirror (Developer › Last on lens), no battery and no Open
//   Meta AI here. Answers are never on this resting screen.
// - Glasses only: every control acts on a conversation whose audio is the glasses'. "Start on
//   glasses" starts it on the glasses; there is no phone talk, hold-to-speak or phone mic.
// - Colour never carries state alone: a degraded / failed state puts △ / ✕ before the fact line.
// `HomeScreen` takes plain values so previews and the simulator need no glasses.
// - Build A (U): while a voice memo records, one line "● Recording · 0:42" with Stop (ends the memo,
//   never the conversation); afterwards "Memo saved · 2 to-dos" for a short while.
// - Wave 2 cloud bridge (P9; design §1.8): one more row, `Jobs ›` with its lives-in line, only once a machine was ever
//   paired or a job is on this phone (HomePresentation.jobsRow). Until then Home is unchanged.
// - Wave 2 capture C9 (design §2.8): the "To add" block (UI/CaptureInboxView.swift) above the rows, only while a capture
//   waits on the phone (or the Undo of one added here shows). The fixed order is To add, the meeting brief's block, then
//   the Jobs row (schedule.json). Until then Home is unchanged.

import SwiftUI

struct HomeActions {
    var primary: (HomePrimary) -> Void = { _ in }
    var line: (NowBannerAction) -> Void = { _ in }
    var stop: () -> Void = {}
    var cancelLook: () -> Void = {}
    var saveOffer: () -> Void = {}
    var declineOffer: () -> Void = {}
    /// Review fix: a pending save that would change an older note.
    var updateOffer: () -> Void = {}
    var keepBothOffer: () -> Void = {}
    var openConversations: () -> Void = {}
    var openNotes: () -> Void = {}
    var setOffRecord: (Bool) -> Void = { _ in }
    /// Build A: Stop on the Recording line.
    var stopMemo: () -> Void = {}
    /// Build B Now list: one task row's Cancel / Open / Try again (by task id).
    var task: (TaskCopy.PhoneRow.Action, String) -> Void = { _, _ in }
    /// Wave 2 cloud bridge (P9): the `Jobs ›` row.
    var openJobs: () -> Void = {}
}

struct HomeScreen: View {
    let presentation: HomePresentation
    /// Wave 2 capture C9: Home's "To add" list (CaptureInboxHome, which shows nothing while nothing waits); nil in previews.
    var toAdd: AnyView? = nil
    var actions = HomeActions()
    @State private var confirmOffRecord = false

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 24)
                    stack
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(minHeight: geo.size.height, alignment: .bottom)
            }
        }
        .asterScreen()
    }

    private var p: HomePresentation { presentation }

    private var stack: some View {
        VStack(alignment: .leading, spacing: 0) {
            stateBlock
            if let memo = p.memoLine { memoBlock(memo).padding(.top, 16) }
            if !p.taskRows.isEmpty { taskList.padding(.top, 16) }
            if let offer = p.offerFact { offerBlock(offer).padding(.top, 16) }
            if p.lensLine != nil || !p.notes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let lens = p.lensLine { lineView(lens) }
                    ForEach(p.notes) { lineView($0) }
                }
                .padding(.top, 16)
            }
            // W2 capture C9: To add, before the rows (and so before the bridge's Jobs row); the meeting brief's block goes
            // between them when it lands.
            if let toAdd { toAdd }
            rows.padding(.top, 24)
            primaryBlock.padding(.top, 20)
        }
    }

    // MARK: State

    private var toneColor: Color {
        switch p.tone {
        case .normal: return AsterPalette.ink
        case .degraded: return AsterPalette.degraded
        case .failed: return AsterPalette.failed
        }
    }

    private var stateBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(p.stateWord)
                .font(AsterType.stateWord(40))
                .foregroundStyle(toneColor)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let g = p.tone.glyph { Text(g).foregroundStyle(toneColor) }
                Text(p.factLine)
                    .foregroundStyle(p.tone == .normal ? AsterPalette.muted : toneColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote)
            if let status = p.statusLine {
                Text(status).font(.footnote).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(p.privacyFact)
                .font(.footnote)
                .foregroundStyle(AsterPalette.muted)
            if let quiet = p.quietNote {
                Text(quiet).font(.footnote).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stateLabel)
        .accessibilityAddTraits([.isHeader, .updatesFrequently])
    }

    private var stateLabel: String {
        [p.stateAccessibilityLabel, p.quietNote].compactMap { $0 }.joined(separator: ". ")
    }

    // MARK: Lines (lens cause, notices) with at most one text action each

    private func lineView(_ line: HomeLine) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(glyph(line.channel)).foregroundStyle(line.channel.tint).accessibilityHidden(true)
                Text(line.text).font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("\(line.channel.accessibilityPrefix): \(line.text)")
            }
            if let action = line.action, let title = line.actionTitle {
                Button(title) { actions.line(action) }
                    .buttonStyle(AsterTextButtonStyle())
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func glyph(_ c: NoteChannel) -> String {
        switch c {
        case .failed: return "\u{2715}"
        case .degraded: return "\u{25B3}"
        default: return "\u{2139}\u{FE0E}"
        }
    }

    // MARK: Now list (Build B, BUILD_B_PLAN §2.1 T7)

    /// Every visible task: glyph, title, state word, elapsed, and its one action. Mirrors the lens panel's
    /// words (`TaskCopy`); the phone may tick seconds.
    private var taskList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(p.taskRows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: row.symbol)
                        .font(.footnote)
                        .foregroundStyle(AsterPalette.muted)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).font(.footnote.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text([row.state, row.elapsed].compactMap { $0 }.joined(separator: " \u{00B7} "))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(AsterPalette.muted)
                    }
                    Spacer(minLength: 8)
                    ForEach(row.actions, id: \.self) { action in
                        Button(Self.taskActionTitle(action)) { actions.task(action, row.id) }
                            .buttonStyle(AsterTextButtonStyle())
                            .accessibilityLabel("\(Self.taskActionTitle(action)) \(row.title)")
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func taskActionTitle(_ action: TaskCopy.PhoneRow.Action) -> String {
        switch action {
        case .cancel: return "Cancel"
        case .open: return "Open"
        case .tryAgain: return "Try again"
        }
    }

    // MARK: Voice memo (Build A)

    private func memoBlock(_ memo: HomeMemoLine) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if memo.showStop {
                // The REC dot; the word "Recording" carries the state (never colour alone).
                Circle().fill(AsterPalette.failed).frame(width: 8, height: 8).accessibilityHidden(true)
            } else {
                Text(glyph(memo.channel)).foregroundStyle(memo.channel.tint).accessibilityHidden(true)
            }
            Text(memo.text)
                .font(.footnote.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(memo.accessibilityLabel)
            Spacer(minLength: 8)
            if memo.showStop {
                Button(MemoPhoneCopy.stop, action: actions.stopMemo)
                    .buttonStyle(AsterTextButtonStyle())
                    .accessibilityLabel("Stop recording")
                    .accessibilityHint("Ends the voice memo. The conversation continues.")
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Offer (T6: the exact words, decided on the phone)

    @ViewBuilder private func offerBlock(_ fact: String) -> some View {
        if let old = p.offerOldText {
            // Review fix: the lens could not ask "Update this?", so the phone does (§5.4, D10).
            VStack(alignment: .leading, spacing: 8) {
                Text("Update this note?").font(.footnote.weight(.semibold)).foregroundStyle(AsterPalette.muted)
                Text(fact).font(.body).fixedSize(horizontal: false, vertical: true)
                if !old.isEmpty {
                    Text("Older note: \(old)").font(.footnote).foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Update replaces the older note. Keep both saves this as a new note.")
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
                HStack(spacing: 20) {
                    Button("Update", action: actions.updateOffer).buttonStyle(AsterTextButtonStyle())
                    Button("Keep both", action: actions.keepBothOffer).buttonStyle(AsterTextButtonStyle())
                    Button("Cancel", action: actions.declineOffer).buttonStyle(AsterTextButtonStyle())
                }
            }
            .asterSurface()
            .accessibilityElement(children: .contain)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Save this note?").font(.footnote.weight(.semibold)).foregroundStyle(AsterPalette.muted)
                Text(fact).font(.body).fixedSize(horizontal: false, vertical: true)
                Text("Aster saves exactly these words.").font(.footnote).foregroundStyle(AsterPalette.muted)
                HStack(spacing: 20) {
                    Button("Save", action: actions.saveOffer).buttonStyle(AsterTextButtonStyle())
                    Button("Not now", action: actions.declineOffer).buttonStyle(AsterTextButtonStyle())
                }
            }
            .asterSurface()
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: Rows

    private var rows: some View {
        VStack(spacing: 0) {
            Button(action: actions.openConversations) {
                AsterRowLabel(title: "Recent conversations", livesIn: p.conversationsRowDetail, chevron: true)
                    .padding(.horizontal, 16).padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            Divider().overlay(AsterPalette.line).padding(.leading, 16)
            Button(action: actions.openNotes) {
                AsterRowLabel(title: p.notesRowTitle, livesIn: p.notesRowDetail, chevron: true)
                    .padding(.horizontal, 16).padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            if let jobs = p.jobsRow {
                Divider().overlay(AsterPalette.line).padding(.leading, 16)
                Button(action: actions.openJobs) {
                    AsterRowLabel(title: jobs.title, livesIn: jobs.livesIn, chevron: true)
                        .padding(.horizontal, 16).padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
            if let off = p.offRecord {
                Divider().overlay(AsterPalette.line).padding(.leading, 16)
                // §5.6: this conversation only; memory refuses, History does not keep it.
                // Review fix: one-way for the conversation (History already dropped what it held),
                // with the honest limit that live audio still goes to OpenAI.
                if off {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OffRecordCopy.onTitle).foregroundStyle(AsterPalette.ink)
                        Text(OffRecordCopy.onDetail).font(.footnote).foregroundStyle(AsterPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                } else {
                    Button { confirmOffRecord = true } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OffRecordCopy.button).foregroundStyle(AsterPalette.ink)
                            Text("This conversation only").font(.footnote).foregroundStyle(AsterPalette.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .confirmationDialog(OffRecordCopy.button, isPresented: $confirmOffRecord, titleVisibility: .visible) {
                        Button(OffRecordCopy.button) { actions.setOffRecord(true) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(OffRecordCopy.confirm)
                    }
                }
            }
        }
        .background(AsterPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: The one primary (or a quiet line)

    @ViewBuilder private var primaryBlock: some View {
        VStack(spacing: 8) {
            if let title = p.primary.title {
                Button(title) { actions.primary(p.primary) }
                    .buttonStyle(AsterPrimaryButtonStyle())
                    .accessibilityHint(p.primary.hint)
            }
            if let under = p.underPrimary {
                Text(under)
                    .font(.footnote)
                    .foregroundStyle(AsterPalette.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if p.showStop {
                Button("Stop talking", action: actions.stop)
                    .buttonStyle(AsterTextButtonStyle())
                    .accessibilityHint("Stops Aster's answer. Running work continues.")
            }
            if p.showCancelLook {
                Button("Cancel looking", action: actions.cancelLook)
                    .buttonStyle(AsterTextButtonStyle())
                    .accessibilityHint("Stops the glasses camera. No photo is sent.")
            }
        }
    }
}

/// The How to fix sheet for a stuck glasses display (FIX_PLAN §2.5).
struct LensFixSheet: View {
    var reconnecting = false
    var refusal: String?
    var openMetaAI: () -> Void = {}
    var reconnect: () -> Void = {}
    var close: () -> Void = {}

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(LensFixCopy.intro).font(.callout).foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    NumberedSteps(steps: LensFixCopy.steps)
                    Button("Open Meta AI", action: openMetaAI).buttonStyle(AsterTextButtonStyle())
                    Button(reconnecting ? "Reconnecting lens\u{2026}" : "Reconnect lens", action: reconnect)
                        .buttonStyle(AsterPrimaryButtonStyle())
                        .disabled(reconnecting)
                    if let refusal, !refusal.isEmpty {
                        Text(refusal).font(.footnote).foregroundStyle(AsterPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
            .navigationTitle(LensFixCopy.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) } }
            .asterScreen()
        }
        .presentationDetents([.large])
    }
}

/// The §10.2 rule 7 bystander and mic facts (Home's note when they were never read, and
/// Settings › Help › What Aster can't do). The button records them as read.
struct GoodToKnowSheet: View {
    let lines: [String]
    var buttonTitle = "Got it"
    var onConfirm: () -> Void = {}
    var onCancel: () -> Void = {}

    var body: some View {
        NavigationStack {
            CantDoScreen(lines: lines, buttonTitle: buttonTitle, onConfirm: onConfirm)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Not now", action: onCancel) } }
        }
        .presentationDetents([.large])
    }
}

/// "What Aster can't do" (§10.2 rule 7 statement plus Done's list).
struct CantDoScreen: View {
    let lines: [String]
    var buttonTitle: String? = "Got it"
    var onConfirm: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(SetupStep.whatAsterCantDo.instruction)
                    .font(.callout)
                    .foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines, id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\u{2022}").foregroundStyle(AsterPalette.muted).accessibilityHidden(true)
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.body)
                    }
                }
                if let buttonTitle {
                    Button(buttonTitle, action: onConfirm).buttonStyle(AsterPrimaryButtonStyle())
                }
            }
            .padding(16)
        }
        .navigationTitle("What Aster can't do")
        .navigationBarTitleDisplayMode(.inline)
        .asterScreen()
    }
}

/// Binds HomeScreen to the live app objects.
struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var conversation: ConversationController
    @ObservedObject var lens: LensController
    @ObservedObject var setup: SetupCoordinator
    @ObservedObject var memory: MemoryStore
    /// Build A: the voice memo recorder (Home's Recording line).
    @ObservedObject var memo: MemoController
    var openSettings: () -> Void
    var openSetup: (SetupFlowStep?) -> Void
    var openConversations: () -> Void
    var openNotes: () -> Void
    /// Wave 2 cloud bridge (P9): Jobs.
    var openJobs: () -> Void = {}
    @State private var showFix = false
    @State private var showGoodToKnow = false
    /// W2 capture (the c9 fix-up): Aster coming to the front reads the To add list's inbox again.
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // A 1 s tick so a finished status line goes away after its linger time.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HomeScreen(presentation: HomePresentation.make(homeInput), toAdd: toAdd, actions: actions)
        }
        // W2 capture (the c9 fix-up): the To add list's inbox is read again when Home appears and when Aster comes to the
        // front (a launch before the first unlock, an item past its 24 h). Reading never asks for anything.
        .onAppear { model.refreshCaptureInbox() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.refreshCaptureInbox() } }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { AsterWordmark().fixedSize().padding(.horizontal, 4) }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: openSettings) { Image(systemName: "gearshape") }
                    .tint(AsterPalette.ink)
                    .accessibilityLabel("Settings")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.isPaired, model.settings.experience.memoryEnabled { try? await memory.refresh() } }
        .sheet(isPresented: $showFix) {
            LensFixSheet(reconnecting: model.isReconnectingLens, refusal: model.lastReconnectRefusal,
                         openMetaAI: { setup.openMetaAIApp() },
                         reconnect: { Task { await model.reconnectLens() } },
                         close: { showFix = false })
        }
        .sheet(isPresented: $showGoodToKnow) {
            GoodToKnowSheet(lines: SetupCopy.cantDoLines(noMicLight: model.deviceFacts.status(.h14),
                                                         micWindow: model.settings.experience.micWindow),
                            onConfirm: { setup.acknowledgeCantDo(); showGoodToKnow = false },
                            onCancel: { showGoodToKnow = false })
        }
    }

    /// W2 capture C9: the "To add" list, observing the inbox and the phone's last add (it shows nothing while nothing waits,
    /// and, the c9 fix-up, nothing while Add from camera is off).
    private var toAdd: AnyView? {
        model.captureServices.map {
            AnyView(CaptureInboxHome(services: $0, captureOn: model.settings.experience.captureCalendar, model: model))
        }
    }

    /// The Now input plus the machine jobs for the `Jobs ›` row (wave 2 cloud bridge, P9).
    private var homeInput: NowInput {
        var input = model.nowInput
        input.hands = model.hands.phoneState()
        return input
    }

    private var actions: HomeActions {
        let model = self.model
        let lens = self.lens
        return HomeActions(
            primary: { primary in
                switch primary {
                case .pauseMic: model.pauseFromPhone(trigger: .homePrimary)
                // Glasses only: these start or resume the conversation on the glasses' audio.
                case .resumeMic, .startOnGlasses, .tryAgain: Task { await model.talkFromPhone() }
                case .pairGlasses: openSetup(.look)
                case .allowAgain: openSetup(.allow)
                case .openSettings: model.openSystemSettings()
                case .finishSetup: openSetup(nil)
                case .updateMetaAI: Task { await model.openUpdateInMetaAI() }
                case .reconnectLens: Task { await model.reconnectLens() }
                case .howToFix: showFix = true
                case .none: break
                }
            },
            line: { action in
                switch action {
                case .showLens: lens.showLens(source: .phone)
                case .talk: Task { await model.talkFromPhone() }
                case .pause: model.pauseFromPhone(trigger: .homeReminder); model.dismissReminder()
                case .dismissReminder: model.dismissReminder()
                case .openSetup: openSetup(nil)
                case .dismissNotice: model.dismissNotice()
                case .openSystemSettings: model.dismissNotice(); model.openSystemSettings()
                case .pair: model.dismissNotice(); openSetup(.look)
                case .connectGlasses: model.dismissNotice(); Task { await model.connectGlasses() }
                case .goodToKnow: showGoodToKnow = true
                case .howToFix: showFix = true
                case .reconnectLens: Task { await model.reconnectLens() }
                }
            },
            stop: { model.stopFromPhone() },
            cancelLook: { model.conversation.cancelLook(source: "phone") },
            saveOffer: { Task { await model.conversation.savePhoneOffer() } },
            declineOffer: { model.conversation.declinePhoneOffer() },
            updateOffer: { Task { await model.conversation.updatePhoneOffer() } },
            keepBothOffer: { Task { await model.conversation.keepBothPhoneOffer() } },
            openConversations: openConversations,
            openNotes: openNotes,
            setOffRecord: { model.conversation.setOffRecord($0) },
            stopMemo: { model.stopMemoFromPhone() },
            task: { action, id in
                switch action {
                case .cancel: model.conversation.cancelTask(id: id)
                case .open: model.conversation.openTask(id: id)
                case .tryAgain: model.conversation.retryTask(id: id)
                }
            },
            openJobs: openJobs)
    }
}

#Preview("Home · listening") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.listening)) }
}

#Preview("Home · mic off") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.paused(.userPinch))) }
}

#Preview("Home · off") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.off)) }
}

#Preview("Home · not paired") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.off, paired: false)) }
}

#Preview("Home · recording") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.listening, memo: .recording(since: 0), now: 42)) }
}

#Preview("Home · lens stuck") {
    NavigationStack { HomeScreen(presentation: PreviewData.home(.listening, lens: .lost(.lensOff), cause: .glassesAppStuck)) }
}
