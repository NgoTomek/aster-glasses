// Phone-side tools for the lens-experience probe steps (H0-H15, G1-G10). Owner: P6.
//
// Large targets: the operator wears the glasses and may be walking. Every button only
// sends, plays or logs; whether anything happened on the glasses is decided later
// from the verdicts plus the JSONL (tools/analyze_probe.py). Nothing here is proof.

import SwiftUI

struct HardwareProbeToolsView: View {
    @ObservedObject var hardware: HardwareProbe
    let tool: HardwareProbeTool
    let enabled: Bool

    var body: some View {
        Group {
            switch tool {
            case .cardBurst:
                EmptyView() // ProbeView shows the burst button.
            case .frames(let set):
                framesTool(set)
            case .frameSequence(let set, let interval):
                Button { hardware.sendAll(set, interval: interval) } label: {
                    Label("Send all \(set.frames.count) (every \(Int(interval)) s)", systemImage: "rectangle.stack")
                }
            case .dimTimer:
                Button { hardware.startDim(keepAlive: false) } label: { Label("Send once, then watch", systemImage: "timer") }
                Button { hardware.startDim(keepAlive: true) } label: {
                    Label("Keep-alive: resend every 15 s for 2 min", systemImage: "arrow.clockwise")
                }
                if let started = hardware.dimStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("\(Int(context.date.timeIntervalSince(started))) s since send")
                            .font(.title3.monospacedDigit())
                            .accessibilityLabel("Seconds since send")
                    }
                }
            case .earcons:
                Button { hardware.playAll() } label: { Label("Play all sounds", systemImage: "speaker.wave.2") }
                ForEach(Earcon.allCases, id: \.self) { earcon in
                    Button("Play \(earcon.rawValue)") { hardware.play(earcon) }
                }
            case .idleDisplay:
                if hardware.idleDisplayOn {
                    Button(role: .destructive) { hardware.stopIdleDisplay() } label: {
                        Label("Stop idle display", systemImage: "stop.circle")
                    }
                } else {
                    Button { hardware.startIdleDisplay() } label: {
                        Label("Start idle display (send nothing)", systemImage: "display")
                    }
                }
            case .marks(let labels):
                ForEach(labels, id: \.self) { label in
                    Button {
                        hardware.mark(label)
                    } label: {
                        HStack {
                            Label("Mark: \(label.replacingOccurrences(of: "_", with: " "))", systemImage: "flag")
                            Spacer()
                            Text("\(hardware.marks[label] ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            case .battery:
                Button { hardware.recordBattery() } label: { Label("Record glasses battery now", systemImage: "battery.75") }
            case .selfTest:
                Button { hardware.runSelfTest() } label: { Label("Run self-test (8 cards)", systemImage: "checkmark.seal") }
                if !hardware.selfTestCodes.isEmpty {
                    Text("Codes sent: " + hardware.selfTestCodes.joined(separator: " "))
                        .font(.caption.monospaced())
                }
            case .glance:
                glanceTool
            }
            if let status = hardware.status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(!enabled)
        .controlSize(.large)
    }

    @ViewBuilder
    private func framesTool(_ set: HardwareFrameSet) -> some View {
        let current = hardware.currentFrame(set)
        Button { hardware.sendNext(set) } label: {
            Label(hardware.frameIndex[set] == nil ? "Send first of \(set.frames.count)" : "Send next", systemImage: "arrow.right.circle")
        }
        if hardware.frameIndex[set] != nil, let current {
            Button { hardware.resend(set) } label: { Label("Resend \(current.name)", systemImage: "arrow.clockwise") }
            Text("On the lens (sent, not confirmed): \(current.name)").font(.caption.monospaced())
        }
    }

    private var glanceTool: some View {
        ForEach(HardwareFrameSet.g8Glance.frames, id: \.name) { named in
            let tally = hardware.glance[named.name]
            HStack {
                Button(named.name.replacingOccurrences(of: "g8_", with: "")) { hardware.showGlance(named) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Show \(named.name) for one second")
                Spacer()
                Text(tally.map { "\($0.correct)/\($0.asked)" } ?? "0/0").monospacedDigit()
                Button("Right") { hardware.recordGlance(kind: named.name, correct: true) }
                    .buttonStyle(.borderedProminent).tint(.green)
                Button("Wrong") { hardware.recordGlance(kind: named.name, correct: false) }
                    .buttonStyle(.borderedProminent).tint(.red)
            }
        }
    }
}
