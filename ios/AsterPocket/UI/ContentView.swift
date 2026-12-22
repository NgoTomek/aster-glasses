// ContentView: the phone app's shell (UI_SPEC §6.1). Owner: U (BIG_ROUND_PLAN §4).
//
// First run shows the 5-step setup (SetupFlowView) until Done or "Set up later". Then there is
// no tab bar: `NavigationStack { HomeView }` with pushes to Recent conversations and Saved
// notes, the Settings sheet, and setup as a sheet (Pair glasses, Allow again, Run setup again).
// Every earlier screen keeps a path: History → Recent conversations, Memory → Saved notes, the
// lens mirror → Settings › Developer › Last on lens, the self-tests → Done › Try it out and
// Settings › Help, Diagnostics / Developer settings / Probe → Settings › Developer.
// Wave 2 cloud bridge (P9): Home's `Jobs ›` row pushes Jobs, a job pushes its detail, and a machine job's notification
// (asterpocket://jobs/<id>, HandsCoordinator.jobsRequest) opens them over whatever shows.
// The phone stays simple on purpose: the glasses and the voice are the interface.

import SwiftUI

enum HomeRoute: Hashable {
    case conversations, notes
    /// Build A: Memory › Voice memos.
    case memos
    /// Wave 2 cloud bridge (P9): Jobs, and one job's detail.
    case jobs
    case job(String)
}

/// A setup sheet's start step (nil = the first step without evidence).
struct SetupSheetRequest: Identifiable, Equatable {
    let id = UUID()
    let start: SetupFlowStep?
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var setup: SetupCoordinator
    @State private var path: [HomeRoute] = []
    @State private var showSettings = false
    @State private var setupSheet: SetupSheetRequest?
    /// The last Jobs request (a notification tap) this view followed: a request is followed once.
    @State private var followedJobsRequest: Date?

    var body: some View {
        Group {
            if setup.needsFirstRun && !setup.isComplete {
                SetupFlowView(setup: setup, isFirstRun: true)
            } else {
                home
            }
        }
        .tint(AsterPalette.accent)
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView(location: model.location, openSetup: { start in
                    showSettings = false
                    // Let the Settings sheet go before setup comes up.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { setupSheet = SetupSheetRequest(start: start) }
                })
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
            }
            .environmentObject(model)
        }
        .sheet(item: $setupSheet) { request in
            SetupFlowView(setup: setup, start: request.start, isFirstRun: false, onClose: { setupSheet = nil })
                .environmentObject(model)
        }
        .onChange(of: setup.isComplete) { _, complete in if complete { setup.noteCompletedIfNeeded() } }
        .onAppear { setup.noteCompletedIfNeeded() }
        .onReceive(model.hands.$jobsRequest.compactMap { $0 }) { request in
            guard request.at != followedJobsRequest else { return }
            followedJobsRequest = request.at
            showSettings = false
            path = [.jobs] + (request.jobId.map { [.job($0)] } ?? [])
        }
    }

    private var home: some View {
        NavigationStack(path: $path) {
            HomeView(conversation: model.conversation, lens: model.lensController, setup: setup, memory: model.memory,
                     memo: model.memo,
                     openSettings: { showSettings = true },
                     openSetup: { start in setupSheet = SetupSheetRequest(start: start) },
                     openConversations: { path.append(.conversations) },
                     openNotes: { path.append(.notes) },
                     openJobs: { path.append(.jobs) })
                .navigationDestination(for: HomeRoute.self) { route in
                    switch route {
                    case .conversations:
                        HistoryView(history: model.history, openRetention: { showSettings = true })
                    case .notes:
                        MemoryView(memory: model.memory, openPairing: { setupSheet = SetupSheetRequest(start: .look) })
                    case .memos:
                        MemosView(vault: model.vault)
                    case .jobs:
                        JobsView(hands: model.hands, store: model.hands.store, openJob: { path.append(.job($0)) })
                    case .job(let id):
                        JobDetailView(hands: model.hands, store: model.hands.store, jobId: id)
                    }
                }
        }
    }
}
