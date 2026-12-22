// Jobs: Aster's machine jobs on the phone (docs/wave2/cloud-bridge-design.md §1.8, §5.8, §5.11; wave-2 build plan step
// P9). Home's `Jobs ›` row and a machine job's notification open it.
//
// - JobsScreen takes HandsPresentation's plain values (previews and tests need no network), like HomeScreen: the machine
//   line, NEEDS YOU, RUNNING, TODAY and EARLIER, each job with its buttons (an option, Reply / Other, Decline / Approve
//   with the 10 s undo, Cancel, Try again, Open). Approve on the phone stands in for the pinch (CB14).
// - Stop everything is one tap with no confirmation (it only stops), in the navigation bar; while the machine is stopped
//   a Resume banner shows instead.
// - A job's detail (JobDetailScreen): what he said, what Aster asked the machine, the step log, the result with its
//   sources (links open in Safari), Run again and Remove from phone.
// - With the switch off (or a server without the lane) both are read-only (design §5.11): only Open is left.
// - A row's decision, and the reply sheet's Send, carry the row as it was drawn: the coordinator acts only while its
//   open item is still the one shown. A delete's Approve asks "Delete for good?" first (design §1.3's second step); the
//   question keeps the row it was asked on (HandsJobQuestion), closes when the row's item changes, and its Delete acts
//   on that item only.
// - An OK whose target line doesn't name everyone it goes to lists them ("To: …") above its whole preview.
// Nothing here has run against aster-api with the lane, the machine, the phone or the glasses.

import SwiftUI

struct JobsActions {
    var stopEverything: () -> Void = {}
    var resume: () -> Void = {}
    /// A row's button other than Open and a typed answer, with the row as it was drawn (its job id and open item's ref).
    var job: (HandsJobAction, HandsJobRow) -> Void = { _, _ in }
    /// A job tapped, or its Open: the job's detail.
    var open: (String) -> Void = { _ in }
    /// The reply sheet's Send: the row it was opened on, and the answer.
    var reply: (HandsJobRow, String) -> Void = { _, _ in }
}

struct JobsScreen: View {
    let presentation: HandsJobsScreen
    var actions = JobsActions()
    @State private var replying: HandsJobRow?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(presentation.machineLine)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let banner = presentation.resumeBanner {
                    AsterBannerView(channel: .degraded, text: banner, actionTitle: presentation.resumeButton,
                                    action: presentation.resumeButton == nil ? nil : actions.resume)
                }
                if let empty = presentation.empty {
                    Text(empty).font(.callout).foregroundStyle(AsterPalette.muted)
                }
                ForEach(presentation.sections, id: \.kind) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(section.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AsterPalette.muted)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.rows) { row in
                            HandsJobRowCard(row: row, open: { actions.open(row.id) }, tap: { tap($0, $1) })
                        }
                    }
                }
            }
            .padding(16)
        }
        .asterScreen()
        .navigationTitle(HandsPresentation.jobsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let stop = presentation.stopEverything {
                    Button(stop, action: actions.stopEverything)
                        .fontWeight(.semibold)
                        .tint(AsterPalette.failed)
                        .accessibilityHint("Stops every machine job now. Nothing is asked first.")
                }
            }
        }
        .sheet(item: $replying) { row in
            HandsReplySheet(row: row) { actions.reply(row, $0) }
        }
    }

    private func tap(_ action: HandsJobAction, _ row: HandsJobRow) {
        switch action {
        case .open: actions.open(row.id)
        case .typeAnswer: replying = row
        default: actions.job(action, row)
        }
    }
}

/// One job: what it is and where it stands, everyone an OK goes to, an OK's whole preview, a warning or notice, and its
/// buttons.
struct HandsJobRowCard: View {
    let row: HandsJobRow
    /// Tapping the job's words opens its detail (nil in the detail itself).
    var open: (() -> Void)?
    /// A button, with the row as it was drawn when he tapped it (its job id and its open item's ref).
    var tap: (HandsJobAction, HandsJobRow) -> Void
    /// A button that asks first (a delete's Approve), with the row it was asked on, while its question shows. It closes
    /// when the row's open item changes, and its Delete confirms only the item it was asked on.
    @State private var asking: HandsJobQuestion?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let open {
                Button(action: open) { heading(chevron: true) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the job's details.")
            } else {
                heading(chevron: false)
            }
            if let recipients = row.recipients {
                // Everyone it goes to, when the target line doesn't name them all.
                Text(recipients)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(recipients)
            }
            if let preview = row.preview {
                // The whole preview as the machine sent it (after the guard): he judges what goes out.
                Text(preview)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AsterPalette.bg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityLabel("Preview: \(preview)")
            }
            if let warning = row.warning { note("\u{25B3}", warning, AsterPalette.degraded, prefix: "Warning") }
            if let notice = row.notice { note("\u{2139}\u{FE0E}", notice, AsterPalette.accent, prefix: "Note") }
            if !row.buttons.isEmpty { buttons }
        }
        .asterSurface()
        .accessibilityElement(children: .contain)
        .confirmationDialog(asking?.button.asks ?? "",
                            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { question in
            Button(HandsPresentation.deleteButton, role: .destructive) {
                if let confirmed = question.confirmed(current: row) { tap(confirmed.action, confirmed.row) }
            }
        }
        .onChange(of: row.ref) { _, _ in asking = nil }
    }

    private func heading(chevron: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(row.detail)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AsterPalette.control)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func note(_ glyph: String, _ text: String, _ tint: Color, prefix: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(glyph).foregroundStyle(tint).accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(prefix): \(text)")
        }
    }

    /// Two buttons or fewer side by side (Decline · Approve, Cancel); a question's options one under another.
    @ViewBuilder private var buttons: some View {
        if row.buttons.count <= 2 {
            HStack(spacing: 12) {
                ForEach(Array(row.buttons.enumerated()), id: \.offset) { _, item in button(item) }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(row.buttons.enumerated()), id: \.offset) { _, item in button(item) }
            }
        }
    }

    private func button(_ item: HandsJobButton) -> some View {
        Button(role: item.destructive ? .destructive : nil) {
            if item.asks != nil { asking = HandsJobQuestion(button: item, row: row) } else { tap(item.action, row) }
        } label: {
            Text(item.title).frame(minHeight: 32)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("\(item.title), \(row.title)")
    }
}

// MARK: - A job's detail

struct JobDetailActions {
    /// A button of the job's row (an option, Decline / Approve, Cancel, the undo window's Cancel), with the row as drawn.
    var job: (HandsJobAction, HandsJobRow) -> Void = { _, _ in }
    /// The reply sheet's Send: the row it was opened on, and the answer.
    var reply: (HandsJobRow, String) -> Void = { _, _ in }
    var runAgain: () -> Void = {}
    /// After its question.
    var remove: () -> Void = {}
}

struct JobDetailScreen: View {
    let detail: HandsJobDetail
    var actions = JobDetailActions()
    /// The row the reply sheet was opened on (its question stays the one answered, however the detail redraws).
    @State private var replying: HandsJobRow?
    @State private var confirmRemove = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HandsJobRowCard(row: detail.row, open: nil) { action, drawn in
                    if action == .typeAnswer { replying = drawn } else { actions.job(action, drawn) }
                }
                if let error = detail.errorText {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let result = detail.result { resultBlock(result) }
                if !detail.youSaid.isEmpty { linesBlock(HandsPresentation.youSaidTitle, detail.youSaid) }
                if !detail.asked.isEmpty { linesBlock(HandsPresentation.askedTitle, detail.asked) }
                if !detail.steps.isEmpty { stepsBlock }
                if detail.runAgain != nil || detail.remove != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        if let runAgain = detail.runAgain {
                            Button(runAgain, action: actions.runAgain).buttonStyle(AsterTextButtonStyle())
                        }
                        if let remove = detail.remove {
                            Button(remove) { confirmRemove = true }.buttonStyle(AsterTextButtonStyle(role: .failed))
                        }
                    }
                }
            }
            .padding(16)
        }
        .asterScreen()
        .navigationTitle(detail.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $replying) { row in HandsReplySheet(row: row) { actions.reply(row, $0) } }
        .confirmationDialog(HandsPresentation.removeQuestion, isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(HandsPresentation.removeTitle, role: .destructive, action: actions.remove)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AsterPalette.muted)
            .accessibilityAddTraits(.isHeader)
    }

    private func resultBlock(_ result: HandsDetailResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header(HandsPresentation.resultTitle)
            if let hero = result.hero {
                Text(hero).font(AsterType.stateWord(34)).fixedSize(horizontal: false, vertical: true)
            }
            if let label = result.label {
                Text(label).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(result.rows.enumerated()), id: \.offset) { _, row in
                LabeledContent(row.label, value: row.value).font(.callout)
            }
            if let summary = result.summary {
                Text(summary).font(.callout).foregroundStyle(AsterPalette.muted).fixedSize(horizontal: false, vertical: true)
            }
            Text(result.checked).font(.footnote.monospacedDigit()).foregroundStyle(AsterPalette.muted)
            if !result.sources.isEmpty {
                header(HandsPresentation.sourcesTitle).padding(.top, 4)
                ForEach(Array(result.sources.enumerated()), id: \.offset) { _, source in
                    Link(destination: source.url) {
                        Label(source.title, systemImage: "arrow.up.right.square")
                    }
                    .font(.callout)
                }
            }
        }
        .asterSurface()
    }

    private func linesBlock(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header(title)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    private var stepsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            header(HandsPresentation.stepsTitle)
            ForEach(Array(detail.steps.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(step.time).font(.footnote.monospacedDigit()).foregroundStyle(AsterPalette.muted)
                    Text(step.text).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The reply sheet: the answer to a free-text question, or Other. The question stays in view; Send waits for words.
struct HandsReplySheet: View {
    let row: HandsJobRow
    var send: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(row.detail).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    TextField(HandsPresentation.answerPlaceholder, text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($focused)
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle(row.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(HandsPresentation.answerSend) {
                        send(text)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onChange(of: text) { _, new in
                if new.count > HandsLimits.decideText { text = String(new.prefix(HandsLimits.decideText)) }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Bound to the app

/// Binds JobsScreen to the coordinator: redrawn every second (running times, the undo countdown) and at once when a job,
/// the machine or a held send changes. The pump runs while it shows (crit S20).
struct JobsView: View {
    @ObservedObject var hands: HandsCoordinator
    @ObservedObject var store: HandsStore
    var openJob: (String) -> Void = { _ in }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            JobsScreen(presentation: hands.jobsScreen(now: context.date), actions: actions)
        }
        .onAppear {
            hands.noteJobsScreen(appeared: true)
            Task { _ = await hands.probe(.jobsScreen) }
        }
        .onDisappear { hands.noteJobsScreen(appeared: false) }
    }

    private var actions: JobsActions {
        let hands = self.hands
        return JobsActions(stopEverything: { hands.stopEverythingFromPhone() },
                           resume: { hands.resumeFromPhone() },
                           job: { action, row in hands.phoneAction(action, jobId: row.id, ref: row.ref) },
                           open: openJob,
                           reply: { row, text in hands.answerFromPhone(jobId: row.id, ref: row.ref, text: text) })
    }
}

/// Binds JobDetailScreen to the coordinator. Run again goes back to the list (the new job shows there); so does Remove.
struct JobDetailView: View {
    @ObservedObject var hands: HandsCoordinator
    @ObservedObject var store: HandsStore
    let jobId: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let detail = hands.jobDetail(jobId: jobId, now: context.date) {
                JobDetailScreen(detail: detail, actions: actions)
            } else {
                Text(HandsPresentation.goneFromPhone)
                    .font(.callout)
                    .foregroundStyle(AsterPalette.muted)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .asterScreen()
            }
        }
        .onAppear { hands.noteJobsScreen(appeared: true) }
        .onDisappear { hands.noteJobsScreen(appeared: false) }
    }

    private var actions: JobDetailActions {
        let hands = self.hands
        let id = jobId
        let dismiss = self.dismiss
        return JobDetailActions(job: { action, row in hands.phoneAction(action, jobId: id, ref: row.ref) },
                                reply: { row, text in hands.answerFromPhone(jobId: id, ref: row.ref, text: text) },
                                runAgain: { if hands.runAgain(jobId: id) { dismiss() } },
                                remove: {
                                    hands.removeFromPhone(jobId: id)
                                    dismiss()
                                })
    }
}

/// Synthetic jobs for the previews: a question, a running job and a result.
private enum JobsPreview {
    static func state(halted: Bool = false) -> HandsPhoneState {
        let now = Date()
        let limits = HandsKindLimits.of(.prices).limits
        var asking = HandsJob(jobId: "j_0000000000000001", no: 1, state: .needsYou, kind: .prices, label: "Flights WAW",
                              understood: "LON → WAW · Mon 2 Nov", createdAt: now.addingTimeInterval(-90), limits: limits)
        asking.pending = HandsPending(item: .question(HandsQuestion(
            ref: "q_000000000001", header: "Airports", question: "Which London airports are OK?",
            options: ["Any", "Heathrow only", "Not Luton"], multi: false, other: true, expiresAt: nil)), decided: false)
        let running = HandsJob(jobId: "j_0000000000000002", no: 2, state: .running, kind: .lookup, label: "Gym prices",
                               understood: "gyms near me · monthly price", createdAt: now.addingTimeInterval(-40),
                               startedAt: now.addingTimeInterval(-40), lastStep: "Google Maps · gym prices", limits: limits)
        var done = HandsJob(jobId: "j_0000000000000003", no: 3, state: .done, kind: .prices, label: "Train MAN",
                            understood: "London → Manchester · Fri", createdAt: now.addingTimeInterval(-900),
                            closedAt: now.addingTimeInterval(-600), limits: limits)
        done.result = HandsResult(hero: "£54", label: "Avanti 08:30", rows: [], summary: "", sources: [],
                                  checkedAt: now.addingTimeInterval(-600), confidence: .checked, isPrivate: false,
                                  stoppedAt: nil)
        return HandsPhoneState(jobs: [asking, running, done], machine: .never, halted: halted, everPaired: true)
    }
}

#Preview("Jobs") {
    NavigationStack {
        JobsScreen(presentation: HandsPresentation.jobsScreen(JobsPreview.state(), now: Date(), clock: HandsLensClock()))
    }
}

#Preview("Jobs · stopped") {
    NavigationStack {
        JobsScreen(presentation: HandsPresentation.jobsScreen(JobsPreview.state(halted: true), now: Date(),
                                                              clock: HandsLensClock()))
    }
}
