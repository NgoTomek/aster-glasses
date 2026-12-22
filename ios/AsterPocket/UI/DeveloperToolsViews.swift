// Developer › Last on lens and Developer › Device facts (UI_SPEC §6.11). Owner: U.
//
// The lens mirror moved off Home (no answer content on resting screens, UI_SPEC §6.7): it is a
// developer view of the last frame SENT to the lens ("sent", never "shown", PM 2), with Show
// again and Hide lens. The device-facts ledger is the same one Diagnostics lists.

import SwiftUI

struct LastOnLensView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var lens: LensController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let mirror = lens.mirror {
                    Text(mirror.ok ? "Sent \(AsterTime.clock(mirror.sentAt))" : "Last send failed \(AsterTime.clock(mirror.sentAt))")
                        .font(.footnote).foregroundStyle(AsterPalette.muted)
                    LensMirrorView(frame: mirror.frame, onAction: { action in
                        // The phone equivalent of a pinch on the mirrored frame (§12). Setup frames'
                        // "I see it" must come from the lens itself (PM 2), never from the phone.
                        guard action != .confirmSeen else { return }
                        if action == .stop { model.noteStopRequested() }
                        lens.perform(action, source: .phone)
                    })
                    if case .chart(let spec)? = mirror.frame.content {
                        // The bitmap chart as drawn for the lens (the plate above is its text).
                        LensChartMirror(spec: spec, status: .onLens)
                    }
                } else {
                    Text("Nothing was sent to the lens since Aster started.")
                        .font(.callout).foregroundStyle(AsterPalette.muted)
                }
                HStack(spacing: 20) {
                    Button("Show again") { Task { await lens.showAgain() } }
                        .disabled(!lens.lastCardAvailable)
                    Button(lens.availability == .hidden ? "Show lens" : "Hide lens") {
                        if lens.availability == .hidden { lens.showLens(source: .phone) } else { lens.hideLens(source: .phone) }
                    }
                }
                .buttonStyle(AsterTextButtonStyle())
                Text("A phone drawing of what was sent. The phone can't see whether it appeared on the lens.")
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
        .asterScreen()
        .navigationTitle("Last on lens")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DeviceFactsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            Section {
                ForEach(model.deviceFacts.facts) { fact in
                    NavigationLink {
                        DeviceFactEditor(fact: fact) { model.setFact($0) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fact.test.rawValue).font(.callout.monospaced().weight(.semibold))
                            Text(DiagnosticsView.statusText(fact.status)).font(.footnote.weight(.semibold))
                                .foregroundStyle(fact.status == .proven ? AsterPalette.accent
                                                 : fact.status == .refuted ? AsterPalette.failed : AsterPalette.muted)
                            Text(fact.test.question).font(.footnote).foregroundStyle(AsterPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } footer: {
                Text("\(model.deviceFacts.provenCount) of \(model.deviceFacts.facts.count) proven on hardware.")
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Device facts")
        .navigationBarTitleDisplayMode(.inline)
    }
}
