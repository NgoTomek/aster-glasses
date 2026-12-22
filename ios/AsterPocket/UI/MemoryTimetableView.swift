// Patch M5 Memory page: a timetable (docs/memory-import-m5/SPEC.md rev 2 §2.4, §4.6, §6 item 2, §8; BUILD_PLAN P2,
// owner U). App-only (SwiftUI).
//
// - Week view: a Mon-Fri grid (Sat/Sun when used), 08:00-20:00. With P3's resolver wired (`MemoryImportActions.week`)
//   the stepper moves through dated weeks and applies weeks, cycles, date ranges, overrides and hidden groups; without
//   it the screen shows the stored weekly pattern and says that weeks are not applied (never a dated claim).
// - Hedged entries show a dot and the reason; "Looks right" clears the hedge. A hedge is never a question.
// - Group chips when the set has parallel groups (tap hides a group at once). "This is Week A" when a cycle is not
//   anchored. Set actions: Rename, Set week 1, Valid from/to, Time zone, Re-read, Delete timetable, Restore.
// Edits are computed by `MemoryScheduleEdits` (pure) and written by P5's store through `MemoryImportActions`.
// Nothing here logs titles or rooms. Nothing is hardware-verified.

import SwiftUI

struct MemoryTimetableScreen: View {
    @ObservedObject var page: MemoryImportPage
    let setId: UUID
    var readOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var weekMonday: Date?
    @State private var editing: ScheduleEntry?
    @State private var message: String?
    @State private var busy = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var settingWeek1 = false
    @State private var settingValidity = false
    @State private var confirmDelete = false

    var body: some View {
        Group {
            if let s = page.set(id: setId) {
                content(s)
            } else {
                Text("This timetable is gone.").foregroundStyle(AsterPalette.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Timetable")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ s: ScheduleSet) -> some View {
        let entries = page.entries(of: s.id)
        let monday = weekMonday ?? MemoryScheduleDates.monday(of: Date(), timeZone: s.timezone)
        let resolved = page.actions.week.map { $0(page.schedule, s.id, monday) }
        let items = resolved ?? MemoryTimetablePresentation.patternItems(set: s, entries: entries)
        let groups = MemoryTimetablePresentation.groups(set: s, entries: entries)
        return List {
            Section {
                Text(MemoryImportCopy.setTitle(s, entryCount: entries.count)).font(.headline)
                ForEach(MemoryImportCopy.setNotices(s, entries: entries), id: \.self) { line in
                    Text(line).font(.footnote).foregroundStyle(AsterPalette.degraded)
                }
                if s.status == .replaced {
                    Text(MemoryImportCopy.replacedLine(s)).font(.footnote).foregroundStyle(AsterPalette.muted)
                    if MemoryImportCopy.canRestore(s, now: Date()), !readOnly {
                        Button("Restore") { run { await page.actions.restoreSet(s.id) } }.disabled(busy)
                    }
                }
            }
            if let message {
                Section { AsterBannerView(channel: .degraded, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if let c = s.cycle, c.anchorMonday == nil, resolved != nil, !readOnly {
                Section {
                    ForEach(Array(c.labels.enumerated()), id: \.offset) { slot, label in
                        Button(MemoryImportCopy.thisIsWeek(label)) {
                            let (set, changed) = MemoryScheduleEdits.anchorCycle(s, entries: entries,
                                                                                monday: MemoryScheduleDates.iso(monday, timeZone: s.timezone), slot: slot)
                            saveSetAndEntries(set, changed)
                        }
                        .disabled(busy)
                    }
                } footer: {
                    Text("For the week shown below. Until then both weeks show, with a dot.")
                }
            }
            if !groups.isEmpty {
                Section {
                    MemoryGroupChips(groups: groups, hidden: Set(s.hiddenGroups)) { g in
                        guard !readOnly else { return }
                        run { await page.actions.saveSet(MemoryScheduleEdits.toggleGroup(s, group: g)) }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                } header: {
                    Text("Groups")
                } footer: {
                    Text("Tap a group you\u{2019}re not in to hide it.")
                }
            }
            Section {
                if resolved != nil {
                    HStack {
                        Button { step(-1, from: monday, tz: s.timezone) } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(.borderless).accessibilityLabel("Previous week")
                        Spacer()
                        Text(MemoryScheduleDates.weekTitle(monday: monday, timeZone: s.timezone)).font(.callout.weight(.semibold))
                        Spacer()
                        Button { step(1, from: monday, tz: s.timezone) } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(.borderless).accessibilityLabel("Next week")
                    }
                }
                if items.isEmpty {
                    Text(resolved != nil ? "Nothing this week" : "No weekly entries").foregroundStyle(AsterPalette.muted)
                } else {
                    MemoryWeekGrid(items: items) { item in
                        editing = entries.first { $0.id == item.entryId }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                }
            } header: {
                Text(resolved != nil ? "Week" : "Weekly pattern")
            } footer: {
                if resolved == nil {
                    Text("Every entry by weekday. Week numbers, Week A/B and dates aren\u{2019}t applied on this screen yet.")
                } else if s.timezone != TimeZone.current.identifier {
                    Text("Times are in \(s.timezone).")
                }
            }
            let hedged = items.filter(\.hedged)
            if !hedged.isEmpty {
                Section("Not certain") {
                    ForEach(hedged) { item in
                        Button { editing = entries.first { $0.id == item.entryId } } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Circle().fill(AsterPalette.degraded).frame(width: 7, height: 7).accessibilityHidden(true)
                                    Text("\(MemoryImportCopy.weekdayShortName(item.weekday)) \(MemoryTimetablePresentation.detailLine(item))")
                                }
                                Text(item.title).lineLimit(1)
                                Text(MemoryImportCopy.checkReasonLine(item.checkReason)).font(.footnote).foregroundStyle(AsterPalette.muted)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !readOnly { setActions(s, entries: entries) }
        }
        .sheet(item: $editing) { e in
            MemoryEntryEditor(entry: e, readOnly: readOnly,
                              save: { new in await page.actions.saveEntries(s.id, [new]) },
                              delete: { await page.actions.deleteEntry(s.id, e.id) })
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                var set = s
                set.label = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ScheduleEntry.titleChars))
                guard !set.label.isEmpty else { return }
                run { await page.actions.saveSet(set) }
            }
        }
        .sheet(isPresented: $settingWeek1) {
            MemoryDayPickerSheet(title: "Set week 1", footer: "Pick any day in week 1. Aster uses that week\u{2019}s Monday.",
                                 initial: s.week1Monday.flatMap { MemoryScheduleDates.date(iso: $0, timeZone: s.timezone) } ?? Date(),
                                 timeZone: s.timezone) { day in
                let monday = MemoryScheduleDates.iso(MemoryScheduleDates.monday(of: day, timeZone: s.timezone), timeZone: s.timezone)
                let (set, changed) = MemoryScheduleEdits.setWeek1(s, entries: entries, monday: monday)
                saveSetAndEntries(set, changed)
            }
        }
        .sheet(isPresented: $settingValidity) {
            MemoryValiditySheet(set: s) { from, to in
                run { await page.actions.saveSet(MemoryScheduleEdits.setValidity(s, from: from, to: to)) }
            }
        }
        .confirmationDialog("Delete this timetable?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete timetable", role: .destructive) {
                run { await page.actions.deleteSet(s.id) } done: { dismiss() }
            }
        } message: {
            Text("Its classes are removed from the lens and from answers. The document stays.")
        }
    }

    @ViewBuilder private func setActions(_ s: ScheduleSet, entries: [ScheduleEntry]) -> some View {
        Section {
            Button("Rename") { newName = s.label; renaming = true }
            Button("Set week 1") { settingWeek1 = true }
            Button("Valid from and to") { settingValidity = true }
            NavigationLink {
                MemoryTimeZonePicker(selected: s.timezone) { tz in
                    var set = s
                    set.timezone = tz
                    run { await page.actions.saveSet(set) }
                }
            } label: {
                AsterRowLabel(title: "Time zone", value: s.timezone)
            }
            Button("Re-read") { run { await page.actions.rereadSet(s.id) } }.disabled(busy)
            Button("Delete timetable", role: .destructive) { confirmDelete = true }
                .foregroundStyle(AsterPalette.failed)
        }
    }

    private func step(_ weeks: Int, from monday: Date, tz: String) {
        let cal = MemoryScheduleDates.calendar(tz)
        weekMonday = cal.date(byAdding: .day, value: 7 * weeks, to: monday) ?? monday
    }

    private func saveSetAndEntries(_ set: ScheduleSet, _ changed: [ScheduleEntry]) {
        run {
            guard await page.actions.saveSet(set) else { return false }
            return changed.isEmpty ? true : await page.actions.saveEntries(set.id, changed)
        }
    }

    private func run(_ op: @escaping () async -> Bool, done: @escaping () -> Void = {}) {
        busy = true
        Task {
            let ok = await op()
            busy = false
            message = ok ? nil : "Couldn\u{2019}t change that. Nothing changed."
            if ok { done() }
        }
    }
}

// MARK: - Week grid

struct MemoryWeekGrid: View {
    let items: [MemoryWeekItem]
    var onTap: (MemoryWeekItem) -> Void
    private let hourHeight: CGFloat = 44
    private let gutter: CGFloat = 34

    var body: some View {
        let days = MemoryTimetablePresentation.visibleWeekdays(items)
        let window = MemoryTimetablePresentation.window(items)
        let hours = (window.end - window.start) / 60
        let height = CGFloat(max(hours, 1)) * hourHeight
        VStack(spacing: 4) {
            HStack(spacing: 2) {
                Color.clear.frame(width: gutter, height: 1)
                ForEach(days, id: \.self) { d in
                    Text(MemoryImportCopy.weekdayShortName(d)).font(.caption2.weight(.semibold))
                        .foregroundStyle(AsterPalette.muted).frame(maxWidth: .infinity)
                }
            }
            HStack(alignment: .top, spacing: 2) {
                VStack(spacing: 0) {
                    ForEach(0..<max(hours, 1), id: \.self) { h in
                        Text(MemoryScheduleDates.hhmm(minutes: window.start + h * 60)).font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(AsterPalette.muted)
                            .frame(width: gutter, height: hourHeight, alignment: .topLeading)
                    }
                }
                ForEach(days, id: \.self) { d in
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            ForEach(0..<max(hours, 1), id: \.self) { _ in
                                Rectangle().fill(AsterPalette.muted.opacity(0.08)).frame(height: hourHeight - 1)
                                    .padding(.bottom, 1)
                            }
                        }
                        GeometryReader { geo in
                            ForEach(items.filter { $0.weekday == d }) { item in
                                if let f = MemoryTimetablePresentation.frame(item, window: window) {
                                    block(item)
                                        .frame(width: geo.size.width, height: max(CGFloat(f.height) * height - 2, 18))
                                        .offset(y: CGFloat(f.top) * height)
                                        .onTapGesture { onTap(item) }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                }
            }
        }
    }

    private func block(_ item: MemoryWeekItem) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .top, spacing: 2) {
                Text(MemoryImportCopy.timeLabel(item.start, hedged: item.hedged)).font(.system(size: 9).monospacedDigit())
                Spacer(minLength: 0)
                if item.hedged {
                    Circle().fill(AsterPalette.degraded).frame(width: 6, height: 6)
                }
            }
            Text(item.title).font(.system(size: 10, weight: .medium)).lineLimit(2)
            if let l = item.location, !l.isEmpty {
                Text(l).font(.system(size: 9)).lineLimit(1).foregroundStyle(AsterPalette.muted)
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(AsterPalette.ink.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(item.hedged ? AsterPalette.degraded : Color.clear, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(MemoryImportCopy.weekdayName(item.weekday)), \(MemoryTimetablePresentation.detailLine(item)), \(item.title)"
                            + (item.hedged ? ", not certain: " + MemoryImportCopy.checkReasonLine(item.checkReason) : ""))
        .accessibilityAddTraits(.isButton)
    }
}

struct MemoryGroupChips: View {
    let groups: [String]
    let hidden: Set<String>
    var toggle: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groups, id: \.self) { g in
                    let off = hidden.contains(g)
                    Button { toggle(g) } label: {
                        Text(g).font(.footnote).strikethrough(off)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Capsule().fill(off ? Color.clear : AsterPalette.ink.opacity(0.10)))
                            .overlay(Capsule().strokeBorder(AsterPalette.muted.opacity(0.5)))
                            .foregroundStyle(off ? AsterPalette.muted : AsterPalette.ink)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(off ? "Hidden" : "Shown")
                }
            }
        }
    }
}

// MARK: - Entry editor (SPEC §6 item 2)

struct MemoryEntryEditor: View {
    let entry: ScheduleEntry
    var readOnly = false
    var save: (ScheduleEntry) async -> Bool
    var delete: () async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ScheduleEntry
    @State private var weeksText: String
    @State private var message: String?
    @State private var busy = false
    @State private var confirmDelete = false

    init(entry: ScheduleEntry, readOnly: Bool = false, save: @escaping (ScheduleEntry) async -> Bool, delete: @escaping () async -> Bool) {
        self.entry = entry
        self.readOnly = readOnly
        self.save = save
        self.delete = delete
        _draft = State(initialValue: entry)
        _weeksText = State(initialValue: entry.weeksText ?? MemoryScheduleEdits.weeksText(entry.weeks))
    }

    var body: some View {
        NavigationStack {
            Form {
                if entry.check {
                    Section {
                        Label(MemoryImportCopy.checkReasonLine(entry.checkReason), systemImage: "circle.fill")
                            .labelStyle(.titleAndIcon).foregroundStyle(AsterPalette.degraded)
                        if !readOnly {
                            Button(MemoryImportCopy.looksRight) { commit(MemoryScheduleEdits.looksRight(entry)) }
                                .disabled(busy)
                        }
                    } footer: {
                        Text("Aster already uses it, marked as not certain.")
                    }
                }
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Kind (lecture, lab…)", text: optional(\.kind))
                    if draft.weekday != nil {
                        Picker("Day", selection: Binding(get: { draft.weekday ?? 1 }, set: { draft.weekday = $0 })) {
                            ForEach(1...7, id: \.self) { Text(MemoryImportCopy.weekdayName($0)).tag($0) }
                        }
                    } else if let dates = draft.dates, !dates.isEmpty {
                        AsterRowLabel(title: "Dates", value: dates.prefix(3).joined(separator: ", ") + (dates.count > 3 ? "\u{2026}" : ""))
                    }
                    DatePicker("Starts", selection: time(\.start), displayedComponents: .hourAndMinute)
                    DatePicker("Ends", selection: time(\.end), displayedComponents: .hourAndMinute)
                    TextField("Place", text: optional(\.location))
                    if draft.weekday != nil {
                        TextField("Weeks (empty = every week)", text: $weeksText)
                            .keyboardType(.numbersAndPunctuation)
                    }
                    TextField("Notes", text: optional(\.notes), axis: .vertical).lineLimit(1...4)
                    if let short = entry.shortTitle, !short.isEmpty {
                        AsterRowLabel(title: MemoryImportCopy.derivedShortTitle, value: short)
                    }
                } footer: {
                    Text(message ?? (draft.weekday != nil ? MemoryScheduleEdits.weeksHelp : ""))
                }
                .environment(\.timeZone, TimeZone(identifier: "UTC") ?? .current)
                .disabled(readOnly)
                if !readOnly {
                    Section {
                        Button("Delete", role: .destructive) { confirmDelete = true }
                            .foregroundStyle(AsterPalette.failed)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle("Class")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if !readOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { saveDraft() }.disabled(busy || draft == entry && weeksUnchanged)
                    }
                }
            }
            .confirmationDialog("Delete this class?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    busy = true
                    Task {
                        let ok = await delete()
                        busy = false
                        if ok { dismiss() } else { message = "Couldn\u{2019}t delete it. Nothing changed." }
                    }
                }
            }
        }
    }

    private var weeksUnchanged: Bool { weeksText == (entry.weeksText ?? MemoryScheduleEdits.weeksText(entry.weeks)) }

    private func saveDraft() {
        var e = draft
        e.title = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if e.weekday != nil, !weeksUnchanged {
            switch MemoryScheduleEdits.parseWeeks(weeksText) {
            case .everyWeek: e.weeks = nil; e.weeksText = nil
            case .ranges(let r): e.weeks = r; e.weeksText = weeksText.trimmingCharacters(in: .whitespaces)
            case .invalid: message = MemoryScheduleEdits.weeksHelp; return
            }
        }
        for kp in [\ScheduleEntry.kind, \ScheduleEntry.location, \ScheduleEntry.notes] {
            if let v = e[keyPath: kp]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { e[keyPath: kp] = v } else { e[keyPath: kp] = nil }
        }
        if let why = MemoryScheduleEdits.validate(e) { message = why; return }
        commit(MemoryScheduleEdits.edited(e))
    }

    private func commit(_ e: ScheduleEntry) {
        busy = true
        Task {
            let ok = await save(e)
            busy = false
            if ok { dismiss() } else { message = "Couldn\u{2019}t save the change. Nothing changed." }
        }
    }

    private func optional(_ kp: WritableKeyPath<ScheduleEntry, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: kp] ?? "" }, set: { draft[keyPath: kp] = $0 })
    }

    /// "HH:MM" as a time on a fixed UTC day (the picker runs in UTC, so no zone shift).
    private func time(_ kp: WritableKeyPath<ScheduleEntry, String>) -> Binding<Date> {
        let cal = MemoryScheduleDates.calendar("UTC")
        let base = cal.date(from: DateComponents(year: 2026, month: 1, day: 5)) ?? Date(timeIntervalSince1970: 0)
        return Binding(get: {
            base.addingTimeInterval(TimeInterval((MemoryScheduleDates.minutes(draft[keyPath: kp]) ?? 9 * 60) * 60))
        }, set: { d in
            let c = cal.dateComponents([.hour, .minute], from: d)
            draft[keyPath: kp] = MemoryScheduleDates.hhmm(minutes: (c.hour ?? 0) * 60 + (c.minute ?? 0))
        })
    }
}

// MARK: - Set action sheets

struct MemoryDayPickerSheet: View {
    let title: String
    let footer: String
    let initial: Date
    let timeZone: String
    var done: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var day = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker(title, selection: $day, displayedComponents: .date).datePickerStyle(.graphical)
                } footer: {
                    Text(footer)
                }
            }
            .environment(\.timeZone, TimeZone(identifier: timeZone) ?? .current)
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { done(day); dismiss() } }
            }
            .onAppear { day = initial }
        }
    }
}

struct MemoryValiditySheet: View {
    let set: ScheduleSet
    var done: (String?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hasFrom = false
    @State private var from = Date()
    @State private var hasTo = false
    @State private var to = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Starts on a date", isOn: $hasFrom)
                    if hasFrom { DatePicker("From", selection: $from, displayedComponents: .date) }
                }
                Section {
                    Toggle("Ends on a date", isOn: $hasTo)
                    if hasTo { DatePicker("To", selection: $to, in: (hasFrom ? from : .distantPast)..., displayedComponents: .date) }
                } footer: {
                    Text(hasTo ? "Aster stops using it after this day." : "\(MemoryImportCopy.termEndNotSet). Aster uses it for 16 weeks from when it was added.")
                }
            }
            .environment(\.timeZone, TimeZone(identifier: set.timezone) ?? .current)
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle("Valid from and to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let tz = set.timezone
                        // Clearing the end date returns it to the 16-week cap (P5's store keeps the cap date).
                        let toISO: String? = hasTo ? MemoryScheduleDates.iso(to, timeZone: tz)
                            : (set.validToSource == .cap ? set.validTo : nil)
                        done(hasFrom ? MemoryScheduleDates.iso(from, timeZone: tz) : nil, toISO)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let f = set.validFrom.flatMap({ MemoryScheduleDates.date(iso: $0, timeZone: set.timezone) }) { hasFrom = true; from = f }
                if set.validToSource != .cap, let t = set.validTo.flatMap({ MemoryScheduleDates.date(iso: $0, timeZone: set.timezone) }) {
                    hasTo = true
                    to = t
                }
            }
        }
    }
}

struct MemoryTimeZonePicker: View {
    let selected: String
    var choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let all = TimeZone.knownTimeZoneIdentifiers
        let shown = query.isEmpty ? all : all.filter { $0.localizedCaseInsensitiveContains(query.replacingOccurrences(of: " ", with: "_")) }
        List(shown, id: \.self) { tz in
            Button {
                if tz != selected { choose(tz) }
                dismiss()
            } label: {
                HStack {
                    Text(tz.replacingOccurrences(of: "_", with: " ")).foregroundStyle(AsterPalette.ink)
                    Spacer()
                    if tz == selected { Image(systemName: "checkmark").accessibilityLabel("Selected") }
                }
            }
        }
        .searchable(text: $query, prompt: "Search time zones")
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}
