// Memory v2 phone UI support (docs/memory/BUILD_PLAN.md §6 M4). Owner: M4.
//
// - Which Memory screen to show: the 5-note server list until the vault is authoritative
//   (`flagMemoryVault && flagMemoryV2 && migration == .done`, MemoryPath.resolve), then the
//   phone vault. The legacy list keeps working unchanged until migration completes.
// - Privacy facts follow the live path and backup (MemoryPhoneCopy.location), so the copy changes in
//   the same change as the switch-over (MEMORY_SPEC §12 step 10).
// - Forget everything's 30 s Undo window outlives the Memory screen: it is held here, in RAM. What it still has to
//   delete beyond memory (the saved answers, History when asked) is kept in UserDefaults (a date and a flag) until
//   Undo or its end, so a launch after the app died inside it finishes the job (wipe fixes, the skeptic's must-fix).
// Nothing is hardware-verified. Note text is never logged.

import Combine
import LocalAuthentication
import SwiftUI
import UIKit

extension AppModel {
    /// The vault is the source of truth (independent of the Memory on/off switch).
    var vaultAuthoritative: Bool {
        guard settings.experience.flagMemoryVault, settings.experience.flagMemoryV2, case .done = vault.migration else { return false }
        return true
    }

    /// The switch-over screens may appear (S4c): both flags on, migration not done yet.
    var memoryMigrationAvailable: Bool {
        settings.experience.flagMemoryVault && settings.experience.flagMemoryV2 && !vaultAuthoritative
    }

    /// The server notes as migration input: exact text, the phone's saved-date table (MemoryStore).
    var legacyNotesForMigration: [LegacyNote] {
        memory.items.map { LegacyNote(id: $0.id, text: $0.fact, savedAt: $0.savedAt) }
    }
}

// MARK: - Forget everything, held across screens (§7.3)

@MainActor
final class MemoryForgetAllController: ObservableObject {
    static let shared = MemoryForgetAllController()

    struct Pending: Equatable {
        let until: Date
        let alsoHistory: Bool
    }

    /// Wipe fixes (the skeptic's must-fix): what an open window still has to delete beyond memory, kept in UserDefaults
    /// from the moment it opens (a date and a flag, never text) until Undo or the end of its commit. If the app dies inside
    /// the window, or before its commit ends, the vault finishes the memory wipe at its next unlock from its own flag
    /// (§10.1), and the next launch finishes this part (`resumeUnfinished`). Before, it lived only in RAM, so History, the
    /// conversation journal and the saved answers stayed although he had asked for them to go.
    struct Unfinished: Equatable {
        /// When the window opened, the moment he tapped: the saved answers from before it go (wipe fixes, fix-up: never one
        /// saved after it).
        let startedAt: Date
        /// "Also delete History" was on, and History has not been deleted yet.
        var alsoHistory: Bool
    }

    static let unfinishedAtKey = "aster.memory.forgetAll.unfinishedAt"
    static let unfinishedHistoryKey = "aster.memory.forgetAll.unfinishedHistory"

    @Published private(set) var pending: Pending?
    @Published var result: String?
    private var task: Task<Void, Never>?
    /// The window or resume that may clear the request when it ends (a newer one takes it over).
    private var owner: UUID?
    /// Wipe fixes (fix-up, the skeptic's should-fix): this run's window, open or with its commit still running, and the
    /// earlier request it holds aside: one a launch left waiting because the saved answers could not be deleted yet. While
    /// the window is open its own request stands for both (it starts later, so it covers what the earlier one would delete).
    /// However the window ends, the earlier request is put back: that deletion is still owed (a commit deletes only the saved
    /// answers the screen had loaded, none when it could not load them), and the Memory screen said Aster would try again.
    /// Before, Undo cleared it. A window opened while another one's commit still runs carries the same earlier request on,
    /// never that window's own: its commit did what it was asked, and a later launch must not delete History again.
    private struct Window {
        let run: UUID
        let earlier: Unfinished?
    }
    private var window: Window?
    private let defaults: UserDefaults
    /// The Undo window (MemoryPhoneCopy.forgetAllUndoSeconds; hosted tests shorten it).
    var windowSeconds = MemoryPhoneCopy.forgetAllUndoSeconds

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The request an open window holds, or one an earlier run left unfinished (nil = none).
    var unfinished: Unfinished? {
        guard defaults.object(forKey: Self.unfinishedAtKey) != nil else { return nil }
        return Unfinished(startedAt: Date(timeIntervalSince1970: defaults.double(forKey: Self.unfinishedAtKey)),
                          alsoHistory: defaults.bool(forKey: Self.unfinishedHistoryKey))
    }

    private func setUnfinished(_ value: Unfinished?) {
        guard let value else {
            defaults.removeObject(forKey: Self.unfinishedAtKey)
            defaults.removeObject(forKey: Self.unfinishedHistoryKey)
            return
        }
        // The flag first: a request is read only once its date is there.
        defaults.set(value.alsoHistory, forKey: Self.unfinishedHistoryKey)
        defaults.set(value.startedAt.timeIntervalSince1970, forKey: Self.unfinishedAtKey)
    }

    /// Starts the 30 s window. The vault has already hidden everything (`beginForgetEverything`);
    /// nothing is deleted until the window ends, and Undo cancels it. If the app is killed inside
    /// the window, the vault completes the wipe at the next unlock (§7.3, §10.1), and the next
    /// launch deletes the rest he asked for (`resumeUnfinished`).
    func begin(alsoHistory: Bool, commit: @escaping @MainActor (Bool) async -> String) {
        begin(alsoHistory: alsoHistory, hide: { true }, commit: commit)
    }

    /// The same over the vault (MemoryVaultView.startForgetAll): `hide` is the vault's `beginForgetEverything`. Wipe fixes
    /// (fix-up, the skeptic's nit): his request is kept BEFORE the vault hides anything. The vault's begin runs the import
    /// owners' hooks (UpcomingSource, the Memory page, Time to leave), so a crash inside one finds the request already kept,
    /// and the next launch deletes what he asked for along with the memory. Before, the view called the vault first, and
    /// such a crash wiped the memory at the next unlock but kept History and the saved answers. When the vault refuses,
    /// a waiting request is left as it was and no window opens (false).
    @discardableResult
    func begin(alsoHistory: Bool, hide: () -> Bool, commit: @escaping @MainActor (Bool) async -> String) -> Bool {
        let before = unfinished
        // What a launch left waiting, unless a window of this run still owns the request (then what that one held aside).
        let earlier = window == nil ? before : window?.earlier
        let opened = Date()
        setUnfinished(Unfinished(startedAt: opened, alsoHistory: alsoHistory))
        guard hide() else {
            setUnfinished(before)
            return false
        }
        task?.cancel()
        result = nil
        let seconds = windowSeconds
        pending = Pending(until: opened.addingTimeInterval(seconds), alsoHistory: alsoHistory)
        let run = UUID()
        owner = run
        window = Window(run: run, earlier: earlier)
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.pending != nil else { return }
            self.pending = nil
            self.result = await commit(alsoHistory)
            // The commit ran (its result says what failed, as before): its own request is done; an earlier one waits again.
            if self.owner == run { self.endWindow() }
        }
        return true
    }

    func undo() {
        cancel(result: MemoryPhoneCopy.forgetAllUndone)
    }

    /// Undo over the vault (MemoryVaultView's banner): `restore` is the vault's `undoForgetEverything`, and "undone" is said
    /// only when the vault really undid it (review fix). Wipe fixes (fix-up, the skeptic's nit): the request is put back
    /// (the earlier one this window held aside, or none) BEFORE the vault brings everything back, because its Undo runs the
    /// import owners' hooks too: a crash inside one must not leave a request that deletes History and the saved answers at
    /// the next launch, after he pressed Undo.
    func undo(restore: () -> Bool) {
        setUnfinished(window?.earlier)
        cancel(result: restore() ? MemoryPhoneCopy.forgetAllUndone : MemoryPhoneCopy.forgetAllUndoFailed)
    }

    /// The window ended without an Undo the vault could honour (review fix): show `result`. He pressed Undo, so
    /// nothing of this window is left for a later launch either (an earlier request it held aside waits again).
    func cancel(result text: String) {
        task?.cancel()
        task = nil
        pending = nil
        endWindow()
        result = text
    }

    /// The window ended (Undo, or its commit ran): its own request is done, and the earlier one it held aside, if any, waits
    /// again for the next launch.
    private func endWindow() {
        setUnfinished(window?.earlier)
        window = nil
        owner = nil
    }

    /// Wipe fixes (the skeptic's must-fix): at launch, a Forget everything an earlier run left unfinished (the app died
    /// inside the 30 s window, or before its commit ended). The vault finishes the memory wipe at its next unlock (its own
    /// flag, §10.1); this finishes the rest he asked for, as the commit would have. History, and with it the conversation
    /// journal, goes at once when "Also delete History" was on, and only once. Then every saved answer saved before he
    /// tapped goes from Aster's server; when that cannot happen now (offline, not paired), the request waits for the next
    /// launch. The Memory screen says what happened (`result`). nil when nothing was left, or a window is open.
    /// Wipe fixes (fix-up, the skeptic's should-fix): the cut-off is the tap itself. It was the window's nominal end on the
    /// phone's clock (the tap + 30 s), so after a quick relaunch the retry deleted answers he saved after reopening Aster.
    /// The tap has no server time (it may happen offline), so the phone's clock is compared with the server's `savedAt`:
    /// an answer saved after the tap within their difference is the one residual (a network-set clock is normally well
    /// under a second off; a relaunch takes longer). The request has no age limit: waiting never widens what it deletes,
    /// and dropping it would keep what he asked to delete.
    @discardableResult
    func resumeUnfinished(history: HistoryStore, clips: ClipStore, log: ProbeLog) -> Task<Void, Never>? {
        guard pending == nil, var left = unfinished else { return nil }
        let historyNow = left.alsoHistory
        if historyNow {
            history.deleteAll()
            left.alsoHistory = false
            setUnfinished(left)
        }
        let run = UUID()
        owner = run
        let tapped = left.startedAt
        return Task { [weak self] in
            let deleted = await clips.deleteAll(savedBefore: tapped)
            log.log("memory_forget_all_resumed", data: ["history": .bool(historyNow), "answers_deleted": .bool(deleted)])
            guard let self, self.owner == run else { return }
            if deleted { self.setUnfinished(nil) }
            self.result = MemoryPhoneCopy.forgetAllResumed(history: historyNow, answersDeleted: deleted)
        }
    }
}

enum MemoryDeviceAuth {
    /// Face ID (or the passcode) before Forget everything (§7.3). A phone with no passcode set can't
    /// ask, so the two taps stand alone there; a cancel or a failure stops the wipe.
    static func confirm(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            let code = (error as? LAError)?.code
            return code == .passcodeNotSet
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}

// MARK: - Share sheet for the export files (§7.4)

struct MemoryShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onDone: () -> Void = {}

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in onDone() }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct MemoryExportFiles: Identifiable {
    let id = UUID()
    let urls: [URL]
    /// Each export's private folder in the temporary folder: `aster-export-<UUID>`.
    static let folderPrefix = "aster-export-"

    /// Writes the bundle to a private temporary folder (complete file protection). The files hold
    /// plaintext memory, so they are deleted when the share sheet closes.
    static func write(_ bundle: MemoryExportBundle, now: Date = Date()) throws -> MemoryExportFiles {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let names = MemoryPhoneCopy.exportNames(date: now)
        let json = dir.appendingPathComponent(bundle.jsonFileName.isEmpty ? names.json : bundle.jsonFileName)
        let text = dir.appendingPathComponent(names.text)
        try bundle.json.write(to: json, options: [.completeFileProtection, .atomic])
        try Data(bundle.text.utf8).write(to: text, options: [.completeFileProtection, .atomic])
        return MemoryExportFiles(urls: [json, text])
    }

    func remove() {
        guard let dir = urls.first?.deletingLastPathComponent() else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Wipe fixes (audit): every export folder still in the temporary folder. Each goes when its share sheet closes; one is
    /// left only when the app was killed with the sheet open. Forget everything removes those (`vault.onWipe`, wired in
    /// AppModel+M5).
    static func removeLeftovers(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path)) ?? []
        for name in names where name.hasPrefix(folderPrefix) {
            try? FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent(name, isDirectory: true))
        }
    }
}

// MARK: - Small shared pieces

/// "Forgotten: … · Undo" or the Forget everything countdown.
struct MemoryUndoBanner: View {
    let text: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: "arrow.uturn.backward.circle").lineLimit(2)
            Spacer(minLength: 8)
            Button("Undo", action: action).font(.callout.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Undo", action)
    }
}

/// The honest limits (P10), in a sheet.
struct MemoryLimitsSheet: View {
    let location: String
    let lines: [String]
    var close: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section { Text(location + ".").fixedSize(horizontal: false, vertical: true) }
                Section("What Aster can\u{2019}t do") {
                    ForEach(lines, id: \.self) { Text($0).font(.callout).fixedSize(horizontal: false, vertical: true) }
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle("Where memory lives")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", action: close) }
        }
        .presentationDetents([.medium, .large])
    }
}
