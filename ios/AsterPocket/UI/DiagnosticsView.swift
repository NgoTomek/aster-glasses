// Diagnostics (LENS_EXPERIENCE.md §11.6; for the founder and support, never on the lens).
// Owner: P5.
//
// Versions · lens self-test ("sent N · confirmed N"; confirmed = the card's own click came
// back, PM 2) · voice self-test (Stop Δt from the audio evidence clock; earcon playback) ·
// latency p50/p95 over the last 50 turns · send and route logs · battery and thermal ·
// the device-facts ledger (every [HW Hn] item: proven / refuted / not run) · export ·
// developer settings and the probe. Reached from Settings only with Developer mode on.
// Log rows show event names and numbers only: no transcripts, card text or tokens.
// Big round (owner R; docs/lens-fix/FIX_PLAN.md §6): a Glasses session section (session, this
// wear's sessions, next create, display app health, last display start, HFP, last 5 voice calls),
// Mark moment buttons (`founder_mark`), Reconnect lens / Stop glasses session through the policy,
// and the hand-typed versions in amber while empty. Developer-only; nothing here is a claim that
// the glasses behave this way (only the founder's re-test can say).

import SwiftUI

struct DiagnosticsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var conversation: ConversationController
    @ObservedObject var setup: SetupCoordinator
    @State private var logTick = 0
    @State var sessionStopMessage: String?
    /// Patch M5: "Key: app only" or a problem line (SPEC §2.6).
    @State private var memoryKeyLine: String?

    var body: some View {
        List {
            versions
            glassesSession
            markMoments
            lensSelfTest
            voiceSelfTest
            latency
            logs
            power
            ledger
            // W2 leave-now L11 (design §7.3): one row, codes and times only.
            LeaveNowDiagnosticsSection(leaveNow: model.leaveNow)
            // Patch M5 (SPEC §2.6, BUILD_PLAN P2): the master key item's access group, read back on this phone.
            Section("Memory") {
                Text(memoryKeyLine ?? MemoryImportCopy.keyNotRead)
                    .foregroundStyle(memoryKeyLine == MemoryImportCopy.keyAppOnly ? AsterPalette.ink : AsterPalette.degraded)
            }
            .task { memoryKeyLine = MemoryImportCopy.keyAccessLine(report: KeychainMemoryKeyStore().accessGroupReport()) }
            Section("Export") {
                if let url = model.log.exportURL() {
                    ShareLink(item: url) { Label("Export probe log (JSONL)", systemImage: "square.and.arrow.up") }
                }
                // Patch M4 (SPEC §7): the lens text log (plain JSONL, the founder's own data; written when tapped).
                LensTextLogExportButton(model: model)
                ShareLink(item: ledgerJSON) { Label("Export device-facts ledger", systemImage: "doc.text") }
                Text("Logs hold events and timings: no audio, transcripts or memory.")
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            Section("Developer") {
                NavigationLink("Developer settings") { DeveloperSettingsView() }
                NavigationLink("Probe (hardware tests)") { ProbeView(runner: model.probe, log: model.log) }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Diagnostics")
        .refreshable { logTick += 1 }
    }

    // MARK: Versions

    private var versions: some View {
        Section("Versions") {
            LabeledContent("iPhone", value: "iOS \(UIDevice.current.systemVersion)")
            LabeledContent("Aster Pocket", value: "\(Self.appVersion) (\(Self.appBuild))")
            LabeledContent("Glasses SDK (DAT)", value: "1.0.0")
            LabeledContent("WebRTC", value: "154.0.0")
            // Typed by the tester (the SDK doesn't report them): label left, value right.
            versionField("Meta AI app", text: $model.settings.metaAIAppVersion)
            versionField("Glasses firmware", text: $model.settings.glassesFirmware)
            versionField("On-glasses DAT app", text: $model.settings.datGlassesAppVersion)
        }
    }

    private func versionField(_ label: String, text: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField("not entered", text: text)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                // FIX_PLAN §8.0 step 2: amber until the tester types it (the SDK can't read it).
                .foregroundStyle(text.wrappedValue.isEmpty ? Color.orange : Color.primary)
        }
        .listRowBackground(text.wrappedValue.isEmpty ? Color.orange.opacity(0.08) : nil)
    }

    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    static var appBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }

    // MARK: Lens self-test (§11.6, G5)

    private var lensSelfTest: some View {
        Section {
            Button {
                Task { await setup.runLensSelfTest() }
            } label: {
                Label(setup.selfTestRunning ? "Running\u{2026} pinch \u{201C}I see it\u{201D} on each card" : "Run lens self-test",
                      systemImage: "rectangle.stack")
            }
            .disabled(setup.selfTestRunning || model.conversationLive || !model.lensAttached)
            if let run = setup.selfTest ?? model.lastSelfTest {
                LabeledContent("Result", value: run.summary)
                    .accessibilityLabel("Result: \(run.sentCount) sent, \(run.confirmedCount) confirmed")
                ForEach(run.items) { item in
                    HStack {
                        Text(item.kind)
                        Spacer()
                        Text(item.confirmed ? "confirmed" : item.sent ? "sent, not confirmed" : "not sent")
                            .foregroundStyle(item.confirmed ? AsterPalette.accent : AsterPalette.muted)
                    }
                    .font(.footnote)
                }
            }
        } header: {
            Text("Lens self-test")
        } footer: {
            Text(model.conversationLive ? "End the conversation first: the test uses the lens."
                 : !model.lensAttached ? "Connect the glasses first."
                 : "Sends 8 cards. \u{201C}Sent\u{201D} only means the phone sent it; a card counts as confirmed when you pinch it.")
        }
    }

    // MARK: Voice self-test

    private var voiceSelfTest: some View {
        Section {
            LabeledContent("Stop \u{0394}t (last)", value: setup.lastStopSilenceMs.map { "\(Int($0.rounded())) ms" } ?? "not measured")
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                LabeledContent("Speech path", value: Self.speechPathSummary(model.realtime.speechPathEvidence,
                                                                            live: model.conversationLive))
            }
            Button("Play every earcon") { model.cues.playSelfTest() }
            .disabled(!model.conversationLive)
        } header: {
            Text("Voice self-test")
        } footer: {
            Text("\u{201C}Mixed\u{201D} means the sound was put into Aster's output, not that it was heard. Earcons play through the voice session's output, so a conversation must be open. The echo test (20 loud replies, 0 self-triggers) is in the Probe.")
        }
    }

    // MARK: Latency (§9.4)

    private var latency: some View {
        Section("Latency, end of speech to first audio") {
            if let s = LatencyStats.summary(model.turnLatenciesMs) {
                LabeledContent("p50", value: "\(Int(s.p50)) ms")
                LabeledContent("p95", value: "\(Int(s.p95)) ms")
                LabeledContent("Turns", value: "\(s.count)")
                Text("Targets: p50 ≤ 1200 ms, p95 ≤ 2500 ms. Phone-side timestamps; not acoustic ground truth.")
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
            } else {
                Text("No turns measured yet.").foregroundStyle(AsterPalette.muted)
            }
        }
    }

    // MARK: Logs

    private var logs: some View {
        let records = model.log.tail(limit: 400)
        let sends = records.filter { Self.sendEvents.contains($0.ev) }.suffix(15).reversed()
        let routes = records.filter { $0.ev == "audio_route_change" }.suffix(10).reversed()
        return Group {
            if sends.isEmpty && routes.isEmpty {
                Section("Send and route logs") {
                    Text("No activity yet.").foregroundStyle(AsterPalette.muted)
                }
            } else {
                Section("Send log") {
                    if sends.isEmpty { Text("Nothing sent yet.").foregroundStyle(AsterPalette.muted) }
                    ForEach(Array(sends)) { r in logRow(r, detailKeys: ["kind", "frame_id", "cls", "ms", "error"]) }
                }
                Section("Route log") {
                    if routes.isEmpty { Text("No route changes yet.").foregroundStyle(AsterPalette.muted) }
                    ForEach(Array(routes)) { r in logRow(r, detailKeys: ["reason"]) }
                }
            }
        }
        .id(logTick)
    }

    static let sendEvents: Set<String> = ["card_sent", "card_send_ok", "card_send_err", "card_superseded",
                                          "card_seen_click", "lens_click", "lens_availability"]

    private func logRow(_ r: ProbeRecord, detailKeys: [String]) -> some View {
        let detail = detailKeys.compactMap { k -> String? in
            guard let v = r.data[k] else { return nil }
            return "\(k)=\(Self.short(v))"
        }.joined(separator: " ")
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(String(r.wall.dropFirst(11).prefix(8)))  \(r.ev)").font(.footnote.monospaced())
            if !detail.isEmpty { Text(detail).font(.caption.monospaced()).foregroundStyle(AsterPalette.muted).lineLimit(2) }
        }
    }

    private static func short(_ v: JSONValue) -> String {
        let s = v.encodedString()
        return s.count > 40 ? String(s.prefix(40)) + "\u{2026}" : s
    }

    // MARK: Power

    private var power: some View {
        Section("Battery and heat") {
            LabeledContent("Glasses battery", value: model.glassesDevice?.batteryLevel.map { "\($0)%" } ?? "unknown")
            LabeledContent("Phone thermal state", value: Self.thermal(ProcessInfo.processInfo.thermalState))
        }
    }

    private static func thermal(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    // MARK: Device-facts ledger (§11.6, §13)

    private var ledger: some View {
        Section {
            ForEach(model.deviceFacts.facts) { fact in
                NavigationLink {
                    DeviceFactEditor(fact: fact) { model.setFact($0) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(fact.test.rawValue).font(.callout.monospaced().weight(.semibold))
                            Spacer()
                            Text(Self.statusText(fact.status))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(fact.status == .proven ? AsterPalette.accent
                                                 : fact.status == .refuted ? AsterPalette.failed : AsterPalette.muted)
                        }
                        Text(fact.test.question).font(.footnote).foregroundStyle(AsterPalette.muted)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } header: {
            Text("Device-facts ledger")
        } footer: {
            Text("\(model.deviceFacts.provenCount) of \(model.deviceFacts.facts.count) proven on hardware. Features that depend on a fact stay off or provisional until it is proven.")
        }
    }

    static func statusText(_ s: FactStatus) -> String {
        switch s {
        case .notRun: return "not run"
        case .proven: return "proven"
        case .refuted: return "refuted"
        }
    }

    private var ledgerJSON: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? enc.encode(model.deviceFacts)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// Edit one ledger entry: status, firmware, on-glasses DAT version, date, note.
struct DeviceFactEditor: View {
    @State var fact: DeviceFact
    var onSave: (DeviceFact) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Form {
            Section(fact.test.question) {
                // Segmented controls don't grow with Dynamic Type: a menu does.
                if typeSize.isAccessibilitySize {
                    statusPicker.pickerStyle(.menu)
                } else {
                    statusPicker.pickerStyle(.segmented)
                }
            }
            Section("Recorded with") {
                TextField("Glasses firmware", text: binding(\.firmware))
                TextField("On-glasses DAT app", text: binding(\.datGlassesApp))
                TextField("Date (YYYY-MM-DD)", text: binding(\.date))
                TextField("Note", text: binding(\.note), axis: .vertical)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(fact.test.rawValue)
        .toolbar {
            Button("Save") { onSave(fact); dismiss() }
        }
    }

    private var statusPicker: some View {
        Picker("Status", selection: $fact.status) {
            Text("not run").tag(FactStatus.notRun)
            Text("proven").tag(FactStatus.proven)
            Text("refuted").tag(FactStatus.refuted)
        }
    }

    private func binding(_ kp: WritableKeyPath<DeviceFact, String?>) -> Binding<String> {
        Binding(get: { fact[keyPath: kp] ?? "" },
                set: { fact[keyPath: kp] = $0.isEmpty ? nil : $0 })
    }
}

#Preview("Ledger editor") {
    NavigationStack { DeviceFactEditor(fact: DeviceFact(test: .h4)) { _ in } }
}


extension DiagnosticsView {

    /// One line from the speech-path device's own counters (software evidence, not audibility).
    static func speechPathSummary(_ e: SpeechPathEvidence?, live: Bool) -> String {
        guard live else { return "no conversation" }
        guard let e else { return "stock WebRTC device" }
        guard e.running else { return "not running" }
        let rate = e.sampleRate > 0 ? "\(Int(e.sampleRate)) Hz" : "rate unknown"
        return "running · \(rate) · mic \(e.inputActive ? "capturing" : "off")"
    }
}

// MARK: - Glasses session (FIX_PLAN §6)

extension DiagnosticsView {
    var glassesSession: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let rows = GlassesSessionRows.make(model: model)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(rows) { row in
                        HStack(alignment: .top) {
                            Text(row.label).font(.caption.monospaced()).foregroundStyle(AsterPalette.muted)
                                .frame(width: 92, alignment: .leading)
                            Text(row.value).font(.caption.monospaced())
                        }
                    }
                }
            }
            Button(model.isReconnectingLens ? "Reconnecting lens\u{2026}" : "Reconnect lens") {
                Task { await model.reconnectLens() }
            }
            .disabled(model.isReconnectingLens)
            if let why = model.lastReconnectRefusal {
                Text(why).font(.caption).foregroundStyle(AsterPalette.muted)
            }
            Button("Stop glasses session", role: .destructive) {
                sessionStopMessage = model.stopGlassesSessionForDiagnostics() ?? "Stopped."
            }
            if let sessionStopMessage {
                Text(sessionStopMessage).font(.caption).foregroundStyle(AsterPalette.muted)
            }
        } header: {
            Text("Glasses session")
        } footer: {
            Text("What the phone saw, for the re-test (FIX_PLAN §8). Not tested on glasses. Both buttons go through the session policy and say why when refused.")
        }
    }

    var markMoments: some View {
        Section {
            ForEach(Self.markLabels, id: \.self) { label in
                Button(label) { model.markMoment(label) }
            }
        } header: {
            Text("Mark moment")
        } footer: {
            Text("One tap logs the moment (founder_mark) next to the Meta log line count, so the run can be matched to what you did.")
        }
    }

    static let markLabels = ["Opened Meta AI", "Locked phone", "Home screen", "Touched glasses",
                             "Took glasses off", "Lens vanished", "Other"]
}

struct GlassesSessionRow: Identifiable {
    let id: Int
    let label: String
    let value: String
}

/// Plain monospace rows for the Glasses session section (developer-only).
@MainActor
enum GlassesSessionRows {
    static func make(model: AppModel) -> [GlassesSessionRow] {
        let g = model.glasses
        let now = Double(ProbeClock.monoNs()) / 1e9
        let p = g.lifecycle
        var rows: [(String, String)] = []
        let session: String
        if g.deviceSession == nil {
            session = "none"
        } else if g.sessionIsDead {
            session = "dead (stops when audio is quiet)"
        } else {
            let age = g.wearSessions.last.map { " · \(Int(now - $0.startedAt)) s" } ?? ""
            session = g.status.rawValue + age
        }
        rows.append(("Session", session))
        let lifetimes = g.wearSessions.compactMap { $0.lifetime.map { "\(Int($0)) s" } }
        rows.append(("This wear", "\(g.wearSessions.count) sessions" + (lifetimes.isEmpty ? "" : " · " + lifetimes.suffix(6).joined(separator: ", "))))
        if let stop = g.lastStop {
            rows.append(("Last end", "\(stop.kind)" + (stop.error.map { " · \($0)" } ?? "") + " · app \(stop.appState) · \(Int(now - stop.at)) s ago"))
        }
        rows.append(("Next create", p.nextCreateText(conversationLive: model.conversation.voiceState != .off,
                                                     now: now, clock: { clock(at: $0, now: now) })))
        if let decision = g.lastCreateDecision { rows.append(("Last decision", decision)) }
        rows.append(("Display app", dwaText(p.dwa, now: now)))
        if let start = model.lens.lastStartResult {
            rows.append(("Display start", start.ok ? "ok \(Int(start.ms)) ms" : "failed \(start.verdict) \(String(format: "%.1f", start.ms / 1000)) s"))
        } else {
            rows.append(("Display start", "none yet"))
        }
        let hfpAge = model.audio.lastHFPChangeMonoNs.map { Int(ProbeClock.ms(from: $0, to: ProbeClock.monoNs()) / 1000) }
        rows.append(("HFP", (model.audio.hfpActive ? "up" : "down") + (hfpAge.map { " for \($0) s" } ?? "")))
        rows.append(("Budget", "\(p.budgetUsed(now: now))/\(SessionLifecyclePolicy.autoCreateBudget) automatic in 10 min"))
        let calls = AsterAPI.voiceCallTimings.recent
        if calls.isEmpty {
            rows.append(("Voice calls", "none yet"))
        } else {
            for (i, c) in calls.reversed().enumerated() {
                let up = c.upstreamMs.map { " up \(Int($0)) ms" } ?? ""
                rows.append((i == 0 ? "Voice calls" : "", "\(c.at.formatted(date: .omitted, time: .standard)) \(c.status) \(c.code) \(Int(c.totalMs)) ms" + up))
            }
        }
        return rows.enumerated().map { GlassesSessionRow(id: $0.offset, label: $0.element.0, value: $0.element.1) }
    }

    static func dwaText(_ d: DWAHealth, now: Double) -> String {
        switch d {
        case .unknown: return "not checked yet"
        case .ok: return "ok"
        case .unreachable(let since): return "not responding for \(Int(now - since)) s"
        case .pendingVerify(let since): return "fresh session, unverified (\(Int(now - since)) s)"
        case .wedged(let since): return "stuck for \(Int(now - since)) s: power-cycle"
        }
    }

    static func clock(at t: Double, now: Double) -> String {
        Date().addingTimeInterval(t - now).formatted(date: .omitted, time: .shortened)
    }
}


/// Patch M4 (SPEC §7): writes the decrypted lens text log to a temporary JSONL file only when asked, then offers it.
private struct LensTextLogExportButton: View {
    @ObservedObject var model: AppModel
    @State private var url: URL?
    @State private var empty = false

    var body: some View {
        if let url {
            ShareLink(item: url) { Label("Share lens text log (JSONL)", systemImage: "text.bubble") }
        } else {
            Button {
                url = model.lensController.lensTextLogExportURL()
                empty = url == nil
            } label: {
                Label(empty ? "Lens text log is empty" : "Export lens text log (JSONL)", systemImage: "text.bubble")
            }
        }
    }
}
