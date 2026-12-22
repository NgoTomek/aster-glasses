// "What leaves your phone" (LENS_EXPERIENCE.md §10.3). Owner: P5.
// Generated from `PrivacyFacts` and the current settings (PrivacyCopy.rows); this view holds
// no privacy sentences of its own (PM 25). Build A: the memo, weather, quick-search and camera
// facts come from `PrivacyPersonal` (the live settings) and `AsterPrivacyConfig`.

import SwiftUI

struct WhatLeavesScreen: View {
    let rows: [DataFlowRow]

    var body: some View {
        List {
            ForEach(rows) { row in
                Section(row.data) {
                    fact("Goes to", row.goesTo)
                    fact("When", row.when)
                    fact("Kept", row.kept)
                    fact("Your control", row.control)
                }
            }
            Section {
                Link(destination: PrivacyCopy.openAIPolicyURL) {
                    Label(PrivacyCopy.openAIPolicyLinkTitle, systemImage: "arrow.up.right.square")
                }
            } footer: {
                Text(PrivacyCopy.openAIPolicyNote)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("What leaves your phone")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.footnote).foregroundStyle(AsterPalette.muted)
            Text(value).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct WhatLeavesView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // Memory v2 (M4): the memory row follows the live path and backup (MEMORY_SPEC §12 step 10).
        WhatLeavesScreen(rows: PrivacyCopy.rows(model.privacyFacts, location: model.settings.experience.location,
                                                memoryEnabled: model.settings.experience.memoryEnabled,
                                                memoryOnPhone: model.vaultAuthoritative, personal: personal))
    }

    private var personal: PrivacyPersonal {
        var p = PrivacyPersonal(model.settings.experience, captureLight: model.deviceFacts.status(.v2))
        // s1023 journal (critique C14a): the conversation journal's own row while it is on or holds files.
        let journal = model.journalPrivacy
        p.journalOn = journal.on
        p.journalConversations = journal.conversations
        // W2 leave-now L11 (design §6.11): Time to leave's location row while it is on.
        p.leaveNow = LeaveSettings(model.settings.experience).active
        // Wave 2 cloud bridge (P9): the machine jobs row while Aster's machine is on, or once a machine was ever paired.
        p.machineJobs = model.settings.experience.flagHands || model.hands.everPaired
        // W2 capture C9 (critique M9): the Calendar captures row while Add from camera is on.
        p.captureCalendar = model.settings.experience.captureCalendar
        return p
    }
}

#Preview("What leaves your phone") {
    NavigationStack {
        WhatLeavesScreen(rows: PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .off,
                                                memoryEnabled: true))
    }
}
