// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.3; crit B7; wave-2 build plan step P8b): how a machine job shows on
// the task board and in the model's context, from the job the phone holds.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The coordinator applies it through the router's board
// wrappers (TaskBoard.noted) and context hooks (pendingLine, taskSignature).
// - jobNote: a running job's Tasks-line state in app-built words only (TaskJobNote): never the machine's step, found
//   lines, question, options or target (crit B7). It names the place the coordinator sends the item to: an OK goes on
//   the lens only when its card there offers Approve, and with the lens off a private or paying question goes to the
//   phone, never aloud (HandsCoordinator.deliveryItem, HandsDeliveryPolicy).
// - machineLine: the context's machine line while the machine is on ("Machine: online.", "Machine: offline since
//   09:20.", "Machine: stopped by the user.").
// - signature: what changes the model's context besides the board (the machine's state and the halt).
// - lensShows: the words the context's "Lens shows" line names a machine result or failure card with (crit B7).
// - HandsHistoryCopy (P8c, design §5.10): the words of a job's History cards. A result names the job's label, the hero,
//   the label line, the source and the check time; never the 300-character summary or a row (B8: they stay on the
//   phone). A private result keeps only the label. A decision says what he chose and to whom, never the preview; an
//   option or a target the card text guard refuses, or one holding a sealed span (MemorySealer), stays out.
// Nothing here has run against aster-api, the bridge or the glasses.

import Foundation

enum HandsProjection {
    /// A running job's note. `machineOnline`: the last machine record says online (a job queued on an online machine is
    /// about to start, not waiting for it). `lensAvailable`: the lens is up, so a question or an OK can go on it.
    static func jobNote(_ job: HandsJob, machineOnline: Bool, lensAvailable: Bool) -> TaskJobNote {
        switch job.state {
        case .queued:
            if job.waitingForSlot { return .waitingForSlot }
            return machineOnline ? .running : .queuedOffline
        case .running:
            return job.waitingForSlot ? .waitingForSlot : .running
        case .stalled:
            return .machineOffline
        case .needsYou:
            guard let pending = job.pending, !pending.decided else { return .running }
            switch pending.item {
            case .question(let question):
                guard lensAvailable else {
                    let phone = HandsDeliveryPolicy.isPrivate(question) || HandsPaymentGuard.names(question: question)
                    return phone ? .needsChoiceOnPhone : .needsSpokenAnswer
                }
                return HandsLensCopy.questionCard(question) == nil ? .needsChoiceOnPhone : .needsChoiceOnLens
            case .confirm(let confirm):
                // A delete, a preview the card cannot show whole, a cut field, recipients its target line does not name, a
                // send asked as a question or a payment: Decline only on the lens, so the phone approves it.
                let card = HandsLensCopy.confirmCard(confirm, heard: job.heard, clock: HandsLensClock())
                guard lensAvailable, card?.secondary == .approve else { return .needsOKOnPhone }
                return .needsOKOnLens
            }
        case .cancelling:
            return .cancelling
        case .stopping:
            return .stopping
        case .done, .failed, .cancelled, .stopped:
            return .running   // never shown: the board line is no longer running
        }
    }

    /// The machine line that heads the Tasks lines while the machine is on; nil before any record or with no machine
    /// paired.
    static func machineLine(machine: HandsMachine?, halted: Bool, clock: HandsLensClock) -> String? {
        if halted { return "Machine: stopped by the user." }
        guard let machine else { return nil }
        switch machine.state {
        case .online: return "Machine: online."
        case .offline: return machine.lastSeen.map { "Machine: offline since \(clock.text($0))." } ?? "Machine: offline."
        case .never: return nil
        }
    }

    /// Changes when the machine goes online, offline or away, and when he stops or resumes it.
    static func signature(machine: HandsMachine?, halted: Bool) -> String {
        "machine:" + (machine?.state.rawValue ?? "none") + (halted ? ";halted" : "")
    }

    /// Crit B7: what the context's "Lens shows" line says of a machine card the coordinator put up, instead of its words
    /// (which reach the model only in quoted notes and tool outputs): a result (L5) or a failure (L6, with the bridge's
    /// own text) by its board number. nil for a card in the app's own words (L7 stopped, L8 offline); a decision card is
    /// named by LensController.presentDecisionCard.
    static func lensShows(_ kind: HandsCard.Kind, task: Int?) -> String? {
        let number = task.map { " (task \($0))" } ?? ""
        switch kind {
        case .result: return "a result from your machine" + number
        case .failed: return "a job your machine couldn't finish" + number
        case .question, .confirm, .undo: return "a question from your machine" + number
        case .stopped, .offline: return nil
        }
    }
}

/// Design §5.10 (P8c): what History keeps of a machine job (kind "job"; the journal mirrors it). The coordinator writes
/// these only in the conversation the job was asked in, never off the record.
enum HandsHistoryCopy {
    static let kind = "job"

    /// "Machine: Flights WAW → £84 · Ryanair 07:10 STN (Google Flights 09:14)".
    static func result(label: String, result: HandsResult, clock: HandsLensClock) -> String {
        let head = "Machine: " + name(label)
        let parts = [shown(result.hero), shown(result.label)].compactMap { $0 }
        guard !parts.isEmpty else { return head + " (result on the phone)" }
        let tail = [result.sources.first.flatMap(HandsLensCopy.sourceName), result.checkedAt.map(clock.text)].compactMap { $0 }
        return head + " \u{2192} " + parts.joined(separator: " \u{00B7} ") + (tail.isEmpty ? "" : " (" + tail.joined(separator: " ") + ")")
    }

    /// The card's fact visual (`HistoryFact`): the hero, the label line and "<source> · HH:mm"; nil without a hero.
    static func fact(_ result: HandsResult, clock: HandsLensClock) -> (value: String, label: String, source: String?)? {
        guard let hero = shown(result.hero) else { return nil }
        let source = [result.sources.first.flatMap(HandsLensCopy.sourceName), result.checkedAt.map(clock.text)].compactMap { $0 }
        return (hero, shown(result.label) ?? "", source.isEmpty ? nil : source.joined(separator: " \u{00B7} "))
    }

    /// A private result (design §9 case 18): the job's label only.
    static func privateResult(label: String) -> String { "Machine: " + name(label) + " (private result)" }

    static func failed(label: String, code: String) -> String {
        "Machine: " + name(label) + " couldn't finish (" + LensText.clean(code) + ")"
    }

    /// `Machine: answered "Heathrow only"`; a free-text answer, an unknown choice or a sealed option: "a question".
    static func answered(_ question: HandsQuestion, choice: Int?) -> String {
        guard let choice, question.options.indices.contains(choice - 1),
              let option = shown(question.options[choice - 1]) else { return "Machine: answered a question" }
        return "Machine: answered \"" + option + "\""
    }

    /// "Machine: approved a send to Sam Patel" (the target's name, before its " · " disambiguator); a delete or an allow
    /// names no target (its target may be private, or a command).
    static func confirm(_ confirm: HandsConfirm, approved: Bool) -> String {
        let verb = approved ? "approved" : "declined"
        switch confirm.verb {
        case .delete: return "Machine: \(verb) a delete"
        case .allow: return "Machine: \(verb) a command"
        case .send, .post:
            let what = confirm.verb == .send ? "a send" : "a post"
            let target = shown(confirm.target).map { $0.components(separatedBy: " \u{00B7} ").first ?? $0 }
                .map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
            return "Machine: \(verb) \(what)" + (target.map { " to " + $0 } ?? "")
        }
    }

    /// The model's own label (TaskLabel's rule), else "Machine job".
    private static func name(_ label: String) -> String { TaskLabel.clean(label) ?? HandsDoTaskCall.fallbackLabel }

    /// Machine text as History may keep it: through the card text guard, cleaned, not empty and with no sealed span.
    private static func shown(_ raw: String) -> String? {
        guard let text = HandsCardText.guarded(raw).map(LensText.clean), !text.isEmpty,
              MemorySealer.seal(text, askedPrivate: false).isEmpty else { return nil }
        return text
    }
}
