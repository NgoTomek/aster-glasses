// Developer > Lens ruler (STABILITY_SPEC §4.6; hardware test H1). Owner: L.
//
// Sends the four ruler pages (Lens/LensRuler.swift) to the glasses; the founder photographs each
// through the lens, then enters what the photos show: the last full digit per text style, whether
// each rail and button pair was shown whole. Save stores `LensCalibration` in the settings (the
// width table then uses it: margin 1.10), sets the device fact H1 and logs `lens_calibration_saved`.
// "Reset calibration" restores the conservative table. Plain copy; no hardware claim is made here:
// the numbers are the founder's reading of the photos. U links this view from Developer settings.

import SwiftUI

struct LensRulerView: View {
    @EnvironmentObject private var model: AppModel
    @State private var headingCpl = 20
    @State private var bodyCpl = 26
    @State private var metaCpl = 34
    @State private var railsWhole: [String: Bool] = [:]
    @State private var buttonRowsWhole: [Int: Bool] = [:]
    @State private var lastSent: Int?
    @State private var sending = false
    @State private var message: String?
    @State private var pictureProgress: String?
    @State private var pictureResult: String?

    var body: some View {
        Form {
            Section {
                ForEach(1...LensRuler.pageCount, id: \.self) { page in
                    Button {
                        send(page)
                    } label: {
                        HStack {
                            Text("Send page \(page) · \(Self.pageTitle(page))")
                            Spacer()
                            if lastSent == page { Image(systemName: "checkmark").accessibilityLabel("Sent") }
                        }
                    }
                    .disabled(sending)
                }
                Button("Clear the lens") { Task { await model.lensController.endRuler() } }
            } header: {
                Text("Pages")
            } footer: {
                Text("Send a page, photograph it through the glasses, then fill in what the photo shows. Pinch Done on the lens to clear it. Sent is not seen: only the photo counts.")
            }
            if model.settings.experience.flagLensV2 {
                Section {
                    ForEach(LensV2Samples.all().map(\.name), id: \.self) { name in
                        HStack {
                            Text(name)
                            Spacer()
                            Button("Still") { sendV2(name, .still) }.buttonStyle(.borderless).disabled(sending)
                            Button("Walking") { sendV2(name, .moving) }.buttonStyle(.borderless).disabled(sending)
                        }
                    }
                } header: {
                    Text("Lens v2 screens")
                } footer: {
                    Text("Sends a sample Lens v2 screen in the still (whole lens) or walking (top kept clear) layout. Photograph it to check what fits; any pinch clears it. Sent is not seen.")
                }
            }
            Section {
                Button("Send picture sizes (16, 32, 64 KB × \(LensPictureSizeProbe.repeats))") { sendPictureSizes() }
                    .disabled(sending)
                if let pictureProgress { Text(pictureProgress).font(.footnote).foregroundStyle(AsterPalette.muted) }
                if let pictureResult { Text(pictureResult).font(.footnote) }
            } header: {
                Text("Picture sizes")
            } footer: {
                Text("Sends a full-screen test picture of 16, 32 and 64 KB, \(LensPictureSizeProbe.repeats) times each, and logs how long each send took (picture_view in the probe log). Export the probe log afterwards. Sent is not seen; any pinch clears the picture.")
            }
            Section {
                Stepper("Heading: last full digit \(headingCpl)", value: $headingCpl, in: 8...40)
                Stepper("Body: last full digit \(bodyCpl)", value: $bodyCpl, in: 8...45)
                Stepper("Meta: last full digit \(metaCpl)", value: $metaCpl, in: 8...55)
            } header: {
                Text("Page 1 · Type")
            } footer: {
                Text("Rows: heading, body, meta digits, then \u{201C}Listening\u{201D} three times. Enter the last digit shown whole on the first line.")
            }
            Section("Pages 2 and 3 · Rails shown whole") {
                ForEach(LensRuler.rails.indices, id: \.self) { i in
                    Toggle(Self.railTitle(LensRuler.rails[i]), isOn: railBinding(LensRuler.rails[i]))
                }
            }
            Section("Page 4 · Buttons shown whole") {
                ForEach(LensRuler.buttonRows.indices, id: \.self) { i in
                    Toggle(LensRuler.buttonRows[i].map { $0.label + ($0.icon == nil ? "" : " (icon)") }.joined(separator: " · "),
                           isOn: Binding(get: { buttonRowsWhole[i] ?? true }, set: { buttonRowsWhole[i] = $0 }))
                }
            }
            Section {
                Button("Save calibration") { save() }
                Button("Reset calibration", role: .destructive) { reset() }
                    .disabled(model.settings.experience.lensCalibration == nil)
                if let message { Text(message).font(.footnote).foregroundStyle(AsterPalette.muted) }
            } footer: {
                Text(current)
            }
        }
        .navigationTitle("Lens ruler")
        .onAppear(perform: load)
    }

    private var current: String {
        if let c = model.settings.experience.lensCalibration {
            return "Calibrated \(c.measuredAt): heading \(c.headingCpl), body \(c.bodyCpl), meta \(c.metaCpl) characters per line."
        }
        return model.settings.experience.useConservativeWidths
            ? "Not calibrated: the conservative width table is in use (25 % margin)."
            : "Not calibrated: the v0 width table is in use."
    }

    private func send(_ page: Int) {
        sending = true
        Task {
            let ok = await model.lensController.showRuler(page: page)
            sending = false
            lastSent = ok ? page : nil
            message = ok ? "Page \(page) sent to the lens." : "The lens didn't take page \(page). Check the glasses are connected."
        }
    }

    private func sendV2(_ name: String, _ mode: LV2Mode) {
        sending = true
        Task {
            let ok = await model.lensController.showV2Sample(name, mode: mode)
            sending = false
            message = ok ? "\(name) (\(mode == .still ? "still" : "walking")) sent to the lens." : "The lens didn't take it. Check the glasses are connected."
        }
    }

    private func sendPictureSizes() {
        sending = true
        pictureResult = nil
        pictureProgress = "Preparing the test pictures…"
        Task {
            let p50 = await model.lensController.runPictureSizeProbe { line in pictureProgress = line }
            sending = false
            pictureProgress = nil
            if p50.isEmpty {
                pictureResult = "No send completed. Check the glasses are connected."
            } else {
                let best = LensPictureSizeProbe.largestWithinBudget(p50).map { "Largest within 1.5 s: \($0) KB." } ?? "None stayed within 1.5 s."
                pictureResult = "Median send: " + LensPictureSizeProbe.summary(p50) + ". " + best
            }
            await model.lensController.endRuler()
        }
    }

    private func load() {
        guard let c = model.settings.experience.lensCalibration else { return }
        headingCpl = c.headingCpl
        bodyCpl = c.bodyCpl
        metaCpl = c.metaCpl
        railsWhole = c.railsWhole
    }

    private func railBinding(_ rail: LensRail) -> Binding<Bool> {
        let key = RailWidthCache.key(rail)
        return Binding(get: { railsWhole[key] ?? true }, set: { railsWhole[key] = $0 })
    }

    private func save() {
        var rails: [String: Bool] = [:]
        for rail in LensRuler.rails { rails[RailWidthCache.key(rail)] = railsWhole[RailWidthCache.key(rail)] ?? true }
        let wholeRows = LensRuler.buttonRows.indices.filter { buttonRowsWhole[$0] ?? true }
        let maxChars = wholeRows.flatMap { LensRuler.buttonRows[$0].map(\.label.count) }.max() ?? 0
        let date = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        let calibration = LensCalibration(headingCpl: headingCpl, bodyCpl: bodyCpl, metaCpl: metaCpl, railsWhole: rails,
                                          buttonMaxChars: maxChars, measuredAt: date)
        model.settings.experience.lensCalibration = calibration
        // H1 asks whether the v0 characters per line hold (heading 20, body 26, meta 34).
        let holds = headingCpl >= LensBudget.title && bodyCpl >= LensBudget.line && metaCpl >= LensBudget.meta
        var ledger = model.deviceFacts
        ledger.set(DeviceFact(test: .h1, status: holds ? .proven : .refuted, firmware: nil, datGlassesApp: nil,
                              date: date, note: "Lens ruler: heading \(headingCpl), body \(bodyCpl), meta \(metaCpl)"))
        model.deviceFacts = ledger
        model.log.log("lens_calibration_saved", data: ["heading_cpl": .int(headingCpl), "body_cpl": .int(bodyCpl),
                                                       "meta_cpl": .int(metaCpl), "rails_cut": .int(rails.values.filter { !$0 }.count),
                                                       "button_max_chars": .int(maxChars), "h1": .string(holds ? "proven" : "refuted")])
        message = "Saved. The lens now uses these widths."
    }

    private func reset() {
        model.settings.experience.lensCalibration = nil
        model.log.log("lens_calibration_reset")
        message = "Reset. The conservative width table is back."
    }

    static func pageTitle(_ page: Int) -> String {
        switch page {
        case 1: return "Type"
        case 2: return "Rails A"
        case 3: return "Rails B"
        default: return "Buttons"
        }
    }

    static func railTitle(_ rail: LensRail) -> String {
        var parts = [rail.word.text + (rail.quiet ? " (quiet icon)" : ""), rail.primary.label]
        if let s = rail.secondary { parts.append(s.label) }
        return parts.joined(separator: " · ")
    }
}
