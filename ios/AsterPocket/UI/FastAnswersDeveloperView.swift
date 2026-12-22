// Settings › Developer › Fast answers (Wave 2 fast answers FA1-7; docs/wave2/fast-answers-design.md §3.4 with critique
// D6). Owner: fast-answers.
//
// One read-only status line for now: whether Aster's server admits speculative searches on this app run
// (`AsterAPI.quickSpecAdmission`, FA1-4) and when a quick answer last named its fast lane (`quickFastLaneSeenAt`).
// The toggles come with FA1-8 and FA-2; there is no "last 20 lookups" table (D6). The words are
// `FastAnswersSettingsCopy`'s (App/Logic/SettingsCopy.swift), pinned in the hostless bundle. Nothing here has run on
// the phone or the glasses.

import SwiftUI

struct FastAnswersDeveloperView: View {
    let api: AsterAPI

    var body: some View {
        Form {
            Section {
                // Both values sit in AsterAPI's lock box and publish nothing, so the line is read again every 2 s.
                TimelineView(.periodic(from: .now, by: 2)) { context in
                    Text(FastAnswersSettingsCopy.developerStatus(specAdmission: api.quickSpecAdmission,
                                                                 fastLaneSeen: api.quickFastLaneSeenAt,
                                                                 now: context.date))
                        .font(.callout.monospacedDigit())
                }
            } header: {
                Text(FastAnswersSettingsCopy.developerStatusTitle)
            } footer: {
                Text(FastAnswersSettingsCopy.developerFooter)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(FastAnswersSettingsCopy.developerTitle)
    }
}
