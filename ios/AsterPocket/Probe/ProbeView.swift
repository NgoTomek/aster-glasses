// ProbeView: phone-screen operator panel (script, run, config, steps, verdicts,
// marker chirp, card burst, lens-experience tools, live event tail, export).
// Owner: P6 (was G5).
//
// Big tap targets on purpose: the operator is wearing the glasses and may be
// walking. Every button here only logs or asks the host to act; whether
// anything happened on the hardware is decided later from the JSONL.

import SwiftUI

struct ProbeView: View {
    @ObservedObject var runner: ProbeRunner
    let log: ProbeLog
    @State private var tail: [ProbeRecord] = []
    @State private var noteText = ""
    @State private var showNoisy = false
    @State private var showAllVerdicts = false
    @State private var pickedConfig: AudioConfig = .c1
    @State private var files: [URL] = []

    /// High-rate events hidden from the tail unless "Show levels" is on.
    private static let noisyEvents: Set<String> = ["audio_levels", "probe_heartbeat"]

    var body: some View {
        List {
            runSection
            configSection
            stepSection
            verdictSection
            toolsSection
            eventsSection
            filesSection
        }
        .onAppear {
            pickedConfig = runner.effectiveConfig ?? .c1
            files = log.allLogFiles()
        }
        .task {
            tail = log.tail(limit: 120).filter { showNoisy || !Self.noisyEvents.contains($0.ev) }
            for await record in log.records() {
                if !showNoisy && Self.noisyEvents.contains(record.ev) { continue }
                tail.append(record)
                if tail.count > 200 { tail.removeFirst(tail.count - 200) }
            }
        }
    }

    // MARK: Sections

    private var runSection: some View {
        Section("Run") {
            Picker("Script", selection: Binding(get: { runner.scriptKind }, set: { runner.selectScript($0) })) {
                ForEach(ProbeScriptKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Probe script")
            HStack {
                Text(runner.runId.map { "Run \($0.prefix(8))" } ?? "No run")
                    .font(.caption.monospaced())
                Spacer()
                if log.droppedWrites > 0 {
                    Text("dropped \(log.droppedWrites)").font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                Button(runner.runId == nil ? "Start run" : "Restart run") {
                    runner.beginRun()
                    files = log.allLogFiles()
                }
                .buttonStyle(.borderedProminent)
                if runner.runId != nil {
                    Button("End run") {
                        runner.endRun()
                        files = log.allLogFiles()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                if let url = log.fileURL {
                    ShareLink(item: url) { Label("Export", systemImage: "square.and.arrow.up") }
                }
            }
            Text("Nothing here is proof by itself. Export the log after every run.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var configSection: some View {
        Section("Audio config") {
            Picker("Config", selection: $pickedConfig) {
                ForEach(AudioConfig.allCases) { config in
                    Text(config.rawValue).tag(config)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: pickedConfig) { _, newValue in
                if newValue != runner.effectiveConfig { runner.selectConfig(newValue) }
            }
            Text((runner.effectiveConfig ?? pickedConfig).title + ((runner.effectiveConfig ?? pickedConfig).isExperimental ? " (experimental)" : ""))
                .font(.caption)
            if let message = runner.configMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var stepSection: some View {
        Section("Step \(runner.currentIndex + 1) of \(runner.steps.count)") {
            if let step = runner.currentStep {
                Text(step.test.map { "\($0) · \(step.id) · \(step.title)" } ?? "Item \(step.item) · \(step.id) · \(step.title)")
                    .font(.headline)
                Text(step.instructions).font(.body)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(runner.stepEnteredAt)))
                    HStack {
                        Text("In step \(elapsed / 60):\(String(format: "%02d", elapsed % 60))")
                            .font(.caption.monospacedDigit())
                        if let minute = step.atMinute {
                            Text("· run turns at \(minute) min after locking").font(.caption)
                        }
                    }
                }
            }
            HStack {
                Button("Next step") { runner.next() }
                    .buttonStyle(.borderedProminent)
                    .disabled(runner.isLastStep || runner.runId == nil)
                Spacer()
                Menu("Jump") {
                    ForEach(Array(runner.steps.enumerated()), id: \.element.id) { index, step in
                        Button("\(step.id) · \(step.title)") { runner.select(index: index) }
                    }
                }
                .disabled(runner.runId == nil)
            }
        }
    }

    private var verdictSection: some View {
        Section("Verdicts") {
            if let current = runner.currentStep?.id, let series = ProbeRunner.item7Series(of: current) {
                // Item 7: tap verdicts after unlocking, for the time mark they belong to.
                Picker("Verdict for", selection: Binding(get: { runner.verdictTarget ?? current },
                                                          set: { runner.verdictTarget = $0 })) {
                    ForEach(series, id: \.self) { id in Text(id).tag(id) }
                }
                .pickerStyle(.segmented)
                if let minutes = runner.minutesSinceLock {
                    Text(String(format: "%.1f min since lock", minutes)).font(.caption.monospacedDigit())
                }
            }
            let primary = runner.currentStep?.verdicts ?? []
            ForEach(primary, id: \.self) { verdict in verdictRow(verdict) }
            DisclosureGroup("Other verdicts", isExpanded: $showAllVerdicts) {
                ForEach(ProbeVerdict.allCases.filter { !primary.contains($0) }, id: \.self) { verdict in
                    verdictRow(verdict)
                }
            }
            HStack {
                TextField("Note (what you saw or heard)", text: $noteText)
                    .onSubmit(saveNote)
                Button("Save", action: saveNote).disabled(noteText.isEmpty)
            }
        }
    }

    private var toolsSection: some View {
        Section("Probe tools") {
            Button {
                runner.playMarkerChirp()
            } label: {
                Label("Play marker chirp (1 kHz)", systemImage: "waveform")
            }
            if runner.currentStep?.usesCardBurst == true || runner.isBurstRunning {
                if runner.isBurstRunning {
                    Button(role: .destructive) { runner.stopCardBurst() } label: {
                        Label("Stop card burst (\(runner.burstOK)/\(runner.burstSent) sent ok)", systemImage: "stop.circle")
                    }
                } else if case .cardBurst(let interval, let duration)? = runner.currentStep?.tool {
                    Button { runner.runCardBurst(interval: interval, duration: duration) } label: {
                        Label("Start card burst (every \(Int(interval)) s, \(Int(duration / 60)) min)", systemImage: "rectangle.stack")
                    }
                    .disabled(runner.runId == nil)
                } else {
                    Button { runner.runCardBurst() } label: {
                        Label("Start card burst (every 3 s, 30 s)", systemImage: "rectangle.stack")
                    }
                    .disabled(runner.runId == nil)
                }
            }
            if let tool = runner.currentStep?.tool {
                HardwareProbeToolsView(hardware: runner.hardware, tool: tool, enabled: runner.runId != nil)
            }
        }
    }

    private var eventsSection: some View {
        Section {
            ForEach(tail.suffix(60).reversed()) { record in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(record.seq) \(record.step ?? "-") \(record.ev)")
                        .font(.caption.monospaced().bold())
                    if !record.data.isEmpty {
                        Text(JSONValue.object(record.data).encodedString())
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
            }
        } header: {
            HStack {
                Text("Events")
                Spacer()
                Toggle("Show levels", isOn: $showNoisy).font(.caption).fixedSize()
            }
        }
    }

    private var filesSection: some View {
        Section("Log files") {
            ForEach(files.prefix(10), id: \.self) { url in
                ShareLink(item: url) {
                    Text(url.lastPathComponent).font(.caption.monospaced()).lineLimit(1)
                }
            }
            Button("Refresh list") { files = log.allLogFiles() }
        }
    }

    // MARK: Helpers

    private func verdictRow(_ verdict: ProbeVerdict) -> some View {
        let value = runner.stepVerdicts[verdict]
        return HStack {
            Text(verdict.title)
            Spacer()
            Button("Y") { runner.record(verdict, true) }
                .buttonStyle(.borderedProminent)
                .tint(value == true ? .green : .gray)
            Button("N") { runner.record(verdict, false) }
                .buttonStyle(.borderedProminent)
                .tint(value == false ? .red : .gray)
        }
        .controlSize(.large)
    }

    private func saveNote() {
        runner.note(noteText)
        noteText = ""
    }
}
