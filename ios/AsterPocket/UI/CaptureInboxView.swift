// Wave 2 capture C9 (docs/wave2/capture-design.md §2.8 with its Critique M11 and M12; the build plan's C9): Home's "To add"
// list. Owner: capture (this file; HomeView gets one block call, schedule.json).
//
// - Shown only while something waits in C7's inbox, and for the 60 s Undo of an add from the phone (or the 8 s line of a
//   tap that added nothing): otherwise Home is unchanged. It sits above Home's rows, so before the bridge's Jobs row; the
//   meeting brief's block goes between them when it lands (schedule.json: To add, meeting brief, Jobs).
// - The c9 fix-up: never while Add from camera is off (HomeView passes the switch). What waits is kept, sealed and
//   hidden, for the rest of its 24 h, and shows again if the switch comes back on within it; Forget everything wipes it.
//   Its own 1 s clock ends an Undo's 60 s and a line's 8 s on time; an item past its 24 h never shows; the Undo shows only
//   while its add is still the run's open Undo. HomeView reads the inbox again when Home appears and when Aster comes to
//   the front.
// - One row per waiting capture: its events (the date and time as the lens shows them, then the title; a private title
//   stays off Home), why it waits, and Add (one per event when there are several) or Open Settings while the access is
//   off, and Dismiss. A write approved while the phone was locked has no Add: it goes in at the unlock.
// - Add and Dismiss act through AppModel (C8's capture run and C7's writer): Add asks iOS for access only on the tap,
//   writes with Undo and the vault note, and shows the Added card on the lens when its conversation is still live; the Undo
//   here removes what went in. Forget everything empties the list (the inbox's own wipe, and AppModel's phone wipe).
// The words are App/Logic/CaptureSettingsCopy.swift's (CaptureInboxCopy). Nothing here asks, writes or logs by itself, and
// nothing here has run on the phone or the glasses.

import SwiftUI

struct CaptureInboxActions {
    /// Add one waiting capture (its event `index` when it has several).
    var add: (_ id: String, _ index: Int?) -> Void = { _, _ in }
    var dismiss: (_ id: String) -> Void = { _ in }
    var undo: () -> Void = {}
    var openSettings: () -> Void = {}
}

/// The list from plain values (previews and tests build it with no app model).
struct CaptureInboxBlockView: View {
    let block: CaptureInboxBlock
    var actions = CaptureInboxActions()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(block.title).font(.footnote.weight(.semibold)).foregroundStyle(AsterPalette.muted)
                .accessibilityAddTraits(.isHeader)
            ForEach(block.rows) { row in rowView(row) }
            if let added = block.added {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(added).font(.footnote).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(CaptureInboxCopy.undo, action: actions.undo)
                        .buttonStyle(AsterTextButtonStyle())
                        .disabled(block.busy)
                }
                .accessibilityElement(children: .contain)
            }
            if let message = block.message {
                Text(message).font(.footnote).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .asterSurface()
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func rowView(_ row: CaptureInboxRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(row.events) { event in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(event.text).font(.body).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if row.button == .add, row.events.count > 1 {
                        Button(CaptureInboxCopy.add) { actions.add(row.id, event.index) }
                            .buttonStyle(AsterTextButtonStyle())
                            .disabled(block.busy)
                            .accessibilityLabel("\(CaptureInboxCopy.add) \(event.text)")
                    }
                }
            }
            if let more = row.more {
                Text(more).font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            Text(row.why).font(.footnote).foregroundStyle(AsterPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 20) {
                if row.button == .add, row.events.count <= 1 {
                    Button(CaptureInboxCopy.add) { actions.add(row.id, nil) }
                        .buttonStyle(AsterTextButtonStyle())
                        .disabled(block.busy)
                }
                if row.button == .openSettings {
                    Button(CaptureInboxCopy.openSettings, action: actions.openSettings)
                        .buttonStyle(AsterTextButtonStyle())
                }
                Button(CaptureInboxCopy.dismiss) { actions.dismiss(row.id) }
                    .buttonStyle(AsterTextButtonStyle())
                    .disabled(block.busy)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Binds the list to the app: the inbox's items and the phone's state, observed, so a tap shows at once. The c9 fix-up:
/// nothing at all while Add from camera is off; its access and its taps are given (HomeView binds them to AppModel below),
/// so a host test can draw it.
struct CaptureInboxHome: View {
    @ObservedObject var services: CaptureServices
    @ObservedObject var inbox: CaptureInbox
    /// Settings › Personal › Add from camera: while it is off, nothing of capture shows on Home (what waits stays hidden
    /// for the rest of its 24 h, and shows again if the switch comes back on within it).
    let captureOn: Bool
    /// The access now (C7's writer; it never asks).
    let access: (CaptureWant) -> CalendarAccess
    /// The c9 fix-up (the skeptic's nit): this run's add is still the open Undo (C8's lastAdded).
    let undoOpen: (String) -> Bool
    let actions: CaptureInboxActions

    init(services: CaptureServices, captureOn: Bool, access: @escaping (CaptureWant) -> CalendarAccess,
         undoOpen: @escaping (String) -> Bool = { _ in true }, actions: CaptureInboxActions) {
        self.services = services
        self.inbox = services.inbox
        self.captureOn = captureOn
        self.access = access
        self.undoOpen = undoOpen
        self.actions = actions
    }

    var body: some View {
        if captureOn {
            // The c9 fix-up: its own 1 s clock, so an add's 60 s Undo and a line's 8 s end on time wherever the list sits
            // (Home's 1 s tick never redrew it: nothing it observes changes when they end).
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let context = CaptureCard.Context(now: timeline.date, zone: .current, uses24h: ConversationController.phoneUses24h)
                if let block = CaptureInboxCopy.block(items: inbox.items, state: services.phone, access: access, context: context,
                                                      undoOpen: undoOpen) {
                    CaptureInboxBlockView(block: block, actions: actions)
                        .padding(.top, 16)
                }
            }
        }
    }
}

extension CaptureInboxHome {
    /// Home's list bound to the app (HomeView): the writer's access, and Add, Dismiss, Undo and Open Settings through
    /// AppModel (C8's capture run and C7's writer); the Undo only while its add is still the run's open Undo.
    init(services: CaptureServices, captureOn: Bool, model: AppModel) {
        self.init(services: services, captureOn: captureOn, access: { model.captureAccess($0) },
                  undoOpen: { model.conversation.captureUndoOpen(runId: $0) },
                  actions: CaptureInboxActions(
                    add: { id, index in model.captureAddFromPhone(id: id, eventIndex: index) },
                    dismiss: { model.captureDismissFromPhone(id: $0) },
                    undo: { model.captureUndoFromPhone() },
                    openSettings: { model.openSystemSettings() }))
    }
}

#Preview("To add") {
    let zone = TimeZone(identifier: "Europe/London")!
    let now = Date()
    let today = CaptureClock.wall(now, zone: zone).day
    let event = CaptureEvent(index: 0, title: "Northbridge Hackathon", kind: .event, day: today.adding(days: 7), start: 600,
                             end: 1080, place: "Shoreditch Town Hall")
    let item = CaptureInboxItem(id: "e_run_preview", want: .calendar, reason: .expired, parkedAt: now, events: [event])
    let block = CaptureInboxCopy.block(items: [item], state: CapturePhoneState(), access: { _ in .full },
                                       context: CaptureCard.Context(now: now, zone: zone, uses24h: true))
    return ScrollView { if let block { CaptureInboxBlockView(block: block).padding(16) } }
}
