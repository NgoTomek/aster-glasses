// Cloud bridge (docs/wave2/cloud-bridge-design.md §1.1-§1.4, §1.9, §5.5; docs/cloud-bridge/WIRE.md; wave-2 build plan
// step P3): the words and cards a machine job puts on the lens.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Builders only: nothing here sends a frame, starts the
// display or decides when a card goes up; the coordinator does (P8). Every card uses existing LensContent kinds
// (.answer, .fact, .problem) and existing LensAction cases, so LensChoices, LensPlateLayout and the model's choices path
// stay untouched.
// - L1 `progressSlot`: the job's work slot (the v2 progress screen, the v1 banner).
// - L2 `panelTail`: the job's task-line tail.
// - L3 `questionCard` (crit B14): an app `.answer` card that always keeps its question row. LensChoices.plateLines
//   drops the prompt when there are more than two options and option 1 or 2 is long, and nobody speaks a machine
//   question while the lens is up, so the machine's question is never a `.choices` card. Its rail is
//   [choiceA][choiceB]; on a non-choices frame LensChoices.label falls back to LensCopy's "1" and "2". The coordinator
//   maps the pinch itself (LensController.choicePick reads only `.choices` content). A question that names a payment
//   anywhere (`HandsPaymentGuard`) gets no card: payments are parked, so nothing may answer it.
// - L4 `confirmCard` (crits B3, S14, X): sends, posts and allows only, always [Decline][Approve]; a delete or a
//   destructive risk gets no lens card and is approved on the phone. Approve only when the lens shows the whole act
//   (everyone it goes to, what it sends, nothing cut short) and never on a payment (`HandsPaymentGuard`: payments are
//   parked). L4b `undoCard`: the undo window after Approve.
// - L5 `resultCard`, L6 `failedCard` (crits S15, S25), L7 `stoppedCard` (crit B6), L8 `offlineCard` (crit S25).
// - L9 `HandsLensNote`: the short note after a decision.
// - `HandsCardText`: the card text guard. Machine text reaches the lens only through it (NFC; a bidi control or a
//   zero-width character refuses the text; a newline reads ⏎).
// Not built (crit S1, X): the 20 s "so far" card (L2b), the two-step delete card (L4c, LensAction.delete) and the
// idle:job resting variant (L10).
// Widths are the lens budgets and the active width table, all [HW H1]; nothing here has run on the glasses.

import Foundation

// MARK: - The card

/// One hands card, as the coordinator presents it (design §5.5 `presentHandsCard(content, primary, secondary, visual)`).
struct HandsCard: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case question, confirm, undo, result, failed, stopped, offline
    }

    let kind: Kind
    let content: LensContent
    /// The rail's focused button (Decline on every confirm, crit B3), then the second one.
    let primary: LensAction
    let secondary: LensAction?
    /// The answer type for the lens controller: `.fact` for a result, else nil.
    let visual: VisualKind?

    /// Question, confirm and undo cards wait for a pinch. The coordinator installs them as decision cards (P8a: their own
    /// rail under Mic off, never kept or keep-alive repainted, the pinch armed 1.0 s after each transmit) and shows one
    /// only when nothing on it would be dropped to fit; otherwise the item stays on the phone.
    var isDecision: Bool { kind == .question || kind == .confirm || kind == .undo }

    /// The card's words as CardText reads them (hero, then lines), for logs and the result note's quote of the card. A
    /// decision card's words are machine text: they never go into the session instructions (B7).
    var text: String { CardText.lines(of: content).joined(separator: " · ") }
}

/// The phone's clock words on hands cards ("09:14"): its time zone and 12/24-hour setting (LensFrames.clockTime).
struct HandsLensClock: Equatable, Sendable {
    var timeZone: TimeZone
    var uses24Hour: Bool
    var locale: Locale

    init(timeZone: TimeZone = .current, uses24Hour: Bool = true, locale: Locale = .current) {
        self.timeZone = timeZone
        self.uses24Hour = uses24Hour
        self.locale = locale
    }

    func text(_ date: Date) -> String {
        LensFrames.clockTime(date, uses24Hour: uses24Hour, locale: locale, timeZone: timeZone)
    }
}

// MARK: - The card text guard

/// The card text guard (design §1.3): machine text a card shows (a question and its options, a confirm's title, target
/// and preview, a step, a found line, a result, a source name, a failure) is checked before it reaches the lens. The
/// wearer judges what he sees, so what he sees must be what the machine sent.
enum HandsCardText {
    /// How a newline reads on the lens.
    static let newline = "\u{23CE}"

    /// The text in Unicode NFC with each newline shown as ⏎, other control characters and white space as one space;
    /// nil when it holds a bidi control or a zero-width character (refused: the item goes to the phone).
    static func guarded(_ raw: String) -> String? {
        let text = raw.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\r\n", with: "\n")
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if refused(scalar) { return nil }
            if isNewline(scalar) {
                out.append(contentsOf: " \(newline) ".unicodeScalars)
                continue
            }
            let control = scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
            out.append(control || scalar.properties.isWhitespace ? " " : scalar)
        }
        return String(out).split(separator: " ").joined(separator: " ")
    }

    /// Bidi marks, embeddings, overrides and isolates; every other default-ignorable code point (joiners, the word joiner,
    /// invisible operators and the deprecated format characters, the byte-order mark, the soft hyphen, the combining
    /// grapheme joiner, the Hangul fillers, the Khmer inherent vowels, the Mongolian free variation selectors and vowel
    /// separator, variation selectors, the reserved U+FFF0-FFF8, the shorthand format controls, the musical beam and
    /// phrase marks, tags and the rest of U+E0000-E0FFF), the interlinear annotation marks and the Egyptian hieroglyph
    /// format controls: the same set as the bridge's jobtext.INVISIBLE_CHARS (w2-bridge b4563dc).
    static func refused(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return true
        case 0x00AD, 0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200D, 0x2060...0x2065,
             0x206A...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB, 0x13430...0x1343F,
             0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF: return true
        default: return false
        }
    }

    static func isNewline(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar.value == 0x0085 || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    /// The text in whole words on at most `rows` rows of at most `width` (LensText.visibleLength); nil when it needs
    /// more rows or one word is wider than a row. A word is never cut. "" gives no rows.
    static func wrap(_ text: String, width: Int, rows maxRows: Int) -> [String]? {
        var rows: [String] = []
        var current = ""
        for word in text.split(separator: " ").map(String.init) {
            guard LensText.visibleLength(word) <= width else { return nil }
            let next = current.isEmpty ? word : current + " " + word
            if LensText.visibleLength(next) <= width {
                current = next
                continue
            }
            rows.append(current)
            current = word
            if rows.count == maxRows { return nil }
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - L9 notes

/// The note a decided card carries for 2.5 s (design §1.9 L9; `LensController.flashCardNote`; crit S8 keeps the card up
/// for it). 409 `already_resolved` → `alreadyAnswered`; 410 → `expired`.
enum HandsLensNote: Equatable, Sendable {
    case sent
    case declined
    case alreadyAnswered
    case expired
    case cancelled(label: String)

    var text: String {
        switch self {
        case .sent: return "Sent to your machine"
        case .declined: return "Declined"
        case .alreadyAnswered: return "Already answered"
        case .expired: return "That question expired"
        case .cancelled(let label):
            let head = "Cancelled"
            let room = LensBudget.meta - LensText.visibleLength(head + " · ")
            let fitted = HandsLensCopy.fitWords(LensText.clean(label), limit: room)
            return fitted.isEmpty ? head : head + " · " + fitted
        }
    }
}

extension HandsLensNote {
    /// Crit S8 (P8c): with no card on the lens, the note goes on the job's task line as its tail instead, within
    /// `TaskLimits.jobDetailMaxCharacters`.
    var tail: String {
        switch self {
        case .sent: return "Sent"
        case .declined: return "Declined"
        case .alreadyAnswered: return "Already answered"
        case .expired: return "Question expired"
        case .cancelled: return "Cancelled"
        }
    }
}

// MARK: - Payments (parked)

/// Payments are parked (founder, 24 Oct; standing order 3: never buy, pay or book). The bridge answers a payment
/// question no and denies a payment approval itself (design §4.6), so neither should reach the phone; this is the
/// phone's own check behind it:
/// - an OK whose words name a payment is never approvable (the lens says "Payments are off", the phone says so too, and
///   decide refuses an approve);
/// - a question whose question, header or any option names one takes no answer at all (the coordinator's decision, 25
///   Oct): no lens card, nothing but Cancel on the phone, never asked aloud, and decide refuses any choice or typed
///   answer.
///
/// An OK is read with the bridge's own payment rules, ported exactly from w2-bridge 5ce82cd
/// (machine/bridge/aster_bridge/openclaw_runtime.py: payment_words with _amount_pays, _covered, _chained,
/// _past_payment and _pays_with_no_amount, and every pattern they use, here in `P` under the bridge's names): an amount
/// of money pays unless the OK only sends information about it (what something costs, a document or list it labels, a
/// message's body after its colon, what was already paid), and so do the acts of paying, a card or wallet used or named
/// by its last digits, a checkout, a trial that takes a card, paid or bought, a payment, purchase, subscription or
/// transfer as a thing, booking, ordering, reserving or checking out where an act stands, and with no amount a tip, a
/// deposit, a card linked, credit recharged, a plan joined or a fare taken, a booking by other verbs, anything renewed
/// or upgraded but software, a bank account linked, a charge on an account or a room, a paid add-on and giving
/// (w2-bridge 1db7162) (the order of things and a book are none:
/// "Order of the slides?", "Book club on Thursday?"; only a book's own name is a book, "book or X" only beside
/// something to read or watch, and "order" only of things put in order).
///
/// A send asked as a whole question, with no confirm_ id (the bridge's _confirm: from ask_user, titled "Send this?",
/// the question its preview, the names it gives as its target and recipients since w2-bridge 4bb0910, none when it
/// names no one), is read as the bridge's payment_question reads that
/// question: its words and the option Approve answers (after the last " → ", when the text before it ends as a question
/// does, so an arrow inside a message stays in it) as the run's, its title a label. A yes/no the bridge relays as an
/// allow reads its question and that option apart the same way. Any other send reads its title and target: its preview
/// is what he sends, and a message that mentions paying is still a message (a "Send this?" whose preview is no question
/// is rule 2's body with an empty head). A send asked as a question whose question messages someone (w2-bridge
/// 264dd21 and bc72447, _MESSAGE_ACT here in `P`: "WhatsApp Sam: dinner was £84?", "Ask Sam: is 8 OK?", "Email Sam:
/// …", "Share with Ana?"; the coordinator's call, default taken in round 9) names who it goes to, so it needs no target
/// of its own (`messagesSomeone`).
///
/// A question is a plain choice (the bridge relays only those; it answers a confirm-shaped one itself). It is read with
/// the same words, the payments that name no amount among them ("Join Amazon Prime?" over "Today" and "Tomorrow",
/// w2-bridge 5dd3421), less three that only a confirm makes a payment (an amount, so a priced choice stays a choice: "Which
/// fare: £84 Ryanair or £91 easyJet?"; a booking or a reservation as a thing: "Which reservation time works?"; a
/// hotel's "check-out" or a contract's "payment terms"), and with its own rules, which never read a question that only
/// sends information ("Tell Sam the deposit is £200?", "Ask Sam for his Venmo?"):
/// - money moved, an offer taken or a plan joined with an amount in its words (the bridge's earlier payment words, kept
///   for questions: "Transfer £500 to Sam?", "Accept the £84 fare?");
/// - a card brand or a payment wallet named ("Which card?" over "Visa" and "Mastercard", "Apple Pay or Google Pay?"),
///   never a travel visa ("Which visa should I apply for?") or a voucher code sent on;
/// - a tip, a deposit, a top-up or a donation with an amount offered, a tip's percentage, or a tip to leave ("How much
///   should I tip the driver?" over "£2" and "£5");
/// - a priced seat, fare, ticket or room to get, grab, take or secure ("Which seats should I grab?" over "Row A £40");
/// - an amount in the question's own words where another act stands, when no option names one ("Put £84 on my card?"
///   over "OK" and "Change it"), and a booking confirmed or gone ahead with ("Confirm booking?");
/// - a choice of how to pay ("Card or cash?", or options that are each only a way to pay: w2-bridge 1db7162).
/// A header of one word, a trailing "?" read past, is a label ("Book" over "Which book do you want?", "Order?" over
/// "Should I order them by date?"): read for paying words, amounts and names, never for an act; one of more words is
/// read as words ("Book now", "Order food" block). A plain choice that asks which book, weighs a book against something
/// to read or watch, or reads one offers books ("Which book do you want?" over "Book 1"), as the bridge's act_of reads
/// it. The bridge reads plain choices with these same rules (w2-bridge e1d7ee2, plain_payment) and cancels such a
/// question itself, so none should reach the phone.
///
/// Text is read as the bridge reads it (one line, NFC, no invisible or control character, hyphens unified, the first
/// 16,384 code points; an OK with a longer text pays), and with case, accents and width folded too. A pattern that
/// fails to compile makes every text a payment (fail closed).
enum HandsPaymentGuard {
    // MARK: What the phone asks

    /// An OK names a payment, by the bridge's rules. An allow (a command or plugin approval, or a yes/no) reads its
    /// target and preview as the run's words and its title (the bridge's own "Allow this?" or "Run this?") as a label:
    /// read for amounts and paying words, never as an act, or "allow" would make every amount in the preview pay. A
    /// send asked as a whole question reads that question and the option Approve answers as the run's words and its
    /// title as a label, as the bridge's payment_question reads the question (`questionSend`); any other send reads its
    /// title and target (its preview is what he sends: a message that mentions paying is still a message). A post or a
    /// delete never pays.
    static func names(_ confirm: HandsConfirm) -> Bool {
        switch confirm.verb {
        case .allow:
            // A yes/no the bridge relays (ask_user) reads its question and the option Approve answers apart, as the
            // bridge's payment_question reads them: a paying go-ahead option stands where an act stands.
            if confirm.source == "ask_user" {
                let asked = askedQuestion(confirm.preview)
                // A tail after the last " → " is read apart too when the text before it is no question (round 10's
                // phone check, a nit: "Next → Reserve the room"), the whole text still read as it is.
                let tail = asked.option == nil ? arrowTail(confirm.preview) : nil
                return pays(texts: [confirm.target, asked.question] + [asked.option, tail].compactMap { $0 },
                            labels: [confirm.title])
            }
            return pays(texts: [confirm.target, confirm.preview], labels: [confirm.title])
        case .send:
            if let asked = questionSend(confirm) {
                return pays(texts: [asked.question] + [asked.option].compactMap { $0 }, labels: [confirm.title])
            }
            return pays(texts: [confirm.title, confirm.target], labels: [])
        case .post, .delete: return false
        }
    }

    /// Any of the texts names a payment, read as an OK's words.
    static func names(_ texts: [String]) -> Bool { pays(texts: texts, labels: []) }

    /// The question names a payment in its question, its header or any of its options (a plain choice's words).
    static func names(question: HandsQuestion) -> Bool {
        guard let act = actRules, let rules = questionRules else { return true }
        let text = oneLine(question.question)
        let header = oneLine(question.header)
        let label = isLabel(header)
        var options = question.options.map(oneLine)
        let cancels = found(act.cancelAct, in: text)
        // act_of: a plain choice that names a book as a thing offers books, so an option's leading "Book" is one,
        // unless an option says no.
        if found(act.bookThing, in: text), !options.contains(where: { isDeny($0, cancels: cancels) }) {
            // w2-bridge a9b837d (_book_names): "Book 2" or "Book A" names a book only where the question asks which
            // book; a question that weighs or reads one names only "Book" and "Book: X".
            let name = found(act.bookAsked, in: text) ? act.bookName : act.bookTitle
            options = options.map { replace(name, in: $0, with: "") }
        }
        // w2-bridge 5dd3421: the payments that name no amount count in a plain choice as in an OK ("Join Amazon Prime?"
        // over "Today" and "Tomorrow").
        let words = [text] + (label ? [] : [header]) + options
        if words.contains(where: { plainWords($0, cancels: cancels, rules) || paysWithNoAmount($0, act) }) { return true }
        if label, labelWords(header, cancels: cancels, rules) { return true }
        // The question's own rules read only what sends no information.
        let all = [text, header] + options
        let read = [(text, false), (header, label)] + options.map { ($0, false) }
        let own = read.filter { !sendsInformation($0.0, act) }
        if own.contains(where: { amountWords($0.0, label: $0.1, rules) }) { return true }
        if own.contains(where: { found(rules.brand, in: $0.0) }) { return true }
        if options.contains(where: { found(rules.visaOption, in: $0) }) { return true }
        if [text, header].contains(where: { found(rules.cardWord, in: $0) }),
           options.contains(where: { found(rules.visa, in: $0) }) { return true }
        // w2-bridge 1db7162: a choice of how to pay ("Card or cash?", or options that are each only a way to pay).
        if found(rules.method, in: text) || options.filter({ found(rules.methodOption, in: $0) }).count >= 2 { return true }
        guard !sendsInformation(text, act) else { return false }
        let asked = [text, header]
        let priced = all.contains { found(act.amount, in: $0) }
        if asked.contains(where: { found(rules.tipAct, in: $0) }) { return true }
        if asked.contains(where: { found(rules.tip, in: $0) }),
           priced || all.contains(where: { found(rules.percent, in: $0) }) { return true }
        if priced, asked.contains(where: { found(rules.paidIn, in: $0) }) { return true }
        // An amount in the question's own words where another act stands, when no option names one ("Put £84 on my
        // card?" over "OK" and "Change it"), and a booking confirmed or gone ahead with ("Confirm booking?").
        if !options.contains(where: { found(act.amount, in: $0) }),
           found(rules.pricedAct[0], in: text) || found(rules.pricedAct[1], in: beforeColon(text)) { return true }
        if asked.contains(where: { text in rules.bookingAct.contains { found($0, in: text) } }) { return true }
        return priced && asked.contains(where: { text in rules.buying.contains { found($0, in: text) } })
            && all.contains(where: { found(rules.seat, in: $0) })
    }

    // MARK: A send asked as a question (w2-bridge 264dd21)

    /// The bridge's title for a send asked as a whole question, with no confirm_ id (openclaw_runtime._confirm).
    static let questionSendTitle = "Send this?"

    /// A send the bridge built from a question asked without a confirm_ id (openclaw_runtime._confirm): from ask_user,
    /// titled "Send this?", the whole question as its preview, then " → " and the option Approve answers when that
    /// option says more than "do it" (one rule 2's form gives, with a head but no target, has a title of its own); since
    /// w2-bridge 4bb0910 it carries the names its question gives as its target and recipients ("Email the fare to
    /// Ana?" goes to Ana), and its question is still read as the bridge reads it. Its question and that option; nil for
    /// any other OK (a rule 2 body, whose closing "?" the bridge dropped, is no question).
    static func questionSend(_ confirm: HandsConfirm) -> (question: String, option: String?)? {
        guard confirm.verb == .send, confirm.source == "ask_user", confirm.title == questionSendTitle else { return nil }
        let asked = askedQuestion(confirm.preview)
        // A rule 2 send with an empty head ("Send: dinner was £84?") is titled "Send this?" too, but its preview is the
        // message body, whose closing "?" the bridge dropped: no question, so it reads by its title and target.
        guard endsAsQuestion(asked.question) || asked.option != nil else { return nil }
        return asked
    }

    /// The question and the option Approve answers in the preview of an OK the bridge built from an ask_user question:
    /// the bridge ends that preview with " → " and the option when the card shows it. The text before the last " → " is
    /// the question only when it ends as a question does ("Share with Ana? → Book club notes"), so an arrow inside the
    /// question's own words stays in it ("Slack Sam: lunch → £5 today?", "WhatsApp Sam: the fare went £84 → £91?").
    static func askedQuestion(_ preview: String) -> (question: String, option: String?) {
        if let arrow = preview.range(of: " \u{2192} ", options: .backwards) {
            let question = String(preview[..<arrow.lowerBound])
            if endsAsQuestion(question) { return (question, String(preview[arrow.upperBound...])) }
        } else if preview.hasPrefix("\u{2192} ") {  // an empty question: the bridge left only " → " and the option
            return ("", String(preview.dropFirst(2)))
        }
        return (preview, nil)
    }

    /// The text after the last " → " in a preview, or nil when there is none.
    private static func arrowTail(_ preview: String) -> String? {
        guard let arrow = preview.range(of: " \u{2192} ", options: .backwards) else { return nil }
        let tail = String(preview[arrow.upperBound...])
        return tail.isEmpty ? nil : tail
    }

    /// A text that ends with "?", closing quotes and brackets read past.
    private static func endsAsQuestion(_ text: String) -> Bool {
        var trimmed = Substring(text)
        while let last = trimmed.last, last.isWhitespace || "\"'\u{201D}\u{2019})]".contains(last) { trimmed = trimmed.dropLast() }
        return trimmed.hasSuffix("?")
    }

    /// w2-bridge 264dd21 (confirm_plan): a yes/no that messages someone is a send asked as a question (WhatsApp,
    /// iMessage, Telegram, Signal, Slack or SMS someone, tell someone or let someone know, where an act stands:
    /// "WhatsApp Sam: dinner was £84?", "Let Ana know the fare is £84?"; an app's own words, a choice of app or a word to
    /// him are none). Its question names who it goes to, shown whole (a send's preview is never cut), so it needs no
    /// target of its own; its question is read as the bridge reads it.
    static func messagesSomeone(_ confirm: HandsConfirm) -> Bool {
        guard let rules = actRules, let asked = questionSend(confirm) else { return false }
        return found(rules.messageAct, in: oneLine(asked.question))
    }

    // MARK: The bridge's payment_words (w2-bridge 5ce82cd)

    /// payment_words: an amount of money in the texts or labels, unless they only send information about it
    /// (_amount_pays), or a word or phrase that pays in any of them. `texts` say what is done; `labels` only name it,
    /// read for amounts and paying words but never for which act it is. A booking or a reservation that the texts
    /// cancel pays nothing. An OK with a text past PAY_SCAN_MAX pays: its act or its amount could hide past the head.
    private static func pays(texts raw: [String], labels rawLabels: [String]) -> Bool {
        guard let rules = actRules else { return true }
        if (raw + rawLabels).contains(where: { $0.unicodeScalars.count > P.payScanMax }) { return true }
        let texts = raw.map(oneLine), labels = rawLabels.map(oneLine)
        let cancels = texts.contains { found(rules.cancelAct, in: $0) }
        return amountPays(texts, labels, rules) || (texts + labels).contains { actWords($0, cancels: cancels, rules) }
    }

    /// payment_words' word rules on one text.
    private static func actWords(_ text: String, cancels: Bool, _ r: ActRules) -> Bool {
        found(r.anywhere, in: text) || (found(r.trial, in: text) && !found(r.noCard, in: text))
            || found(r.commaAct, in: text) || r.payAt.contains { found($0, in: text) }
            || r.payYou.contains { found($0, in: beforeColon(text)) } || pastPayment(text, r)
            || (!cancels && found(r.noun, in: text)) || paysWithNoAmount(text, r)
    }

    /// _pays_with_no_amount (w2-bridge 2b5de8d): a payment that names no amount, where an act stands: a tip given or
    /// how much to tip, a card of any brand linked or registered, credit recharged, a plan or a membership renewed,
    /// joined or upgraded to, a fare taken (_no_amount_rules); a tip with a percentage; a deposit, a top-up or a
    /// donation put down, left, placed or held with.
    private static func paysWithNoAmount(_ text: String, _ r: ActRules) -> Bool {
        r.noAmountAt.contains { found($0, in: text) } || r.noAmountYou.contains { found($0, in: beforeColon(text)) }
            || (found(r.tip, in: text) && found(r.percent, in: text))
            || (found(r.paidIn, in: text) && (found(r.otherAt, in: text) || found(r.withPaidIn, in: text)
                                               || found(r.otherYou, in: beforeColon(text)) || found(r.handOver, in: text)))
            || found(r.howMany, in: text)
    }

    /// _amount_pays: an amount in the texts or labels pays, unless the texts send information (an _INFO_ACT where an
    /// act stands, and no _OTHER_ACT there) and every amount is what that information is about (_covered), or lists or
    /// compares amounts that are (_CHAIN, _BACK_CHAIN).
    private static func amountPays(_ texts: [String], _ labels: [String], _ r: ActRules) -> Bool {
        let amountsIn = (texts + labels).map { ($0, all(r.amount, in: $0)) }
        guard amountsIn.contains(where: { !$0.1.isEmpty }) else { return false }
        let informs = texts.contains { found(r.infoAct, in: $0) }
        if !informs || texts.contains(where: { found(r.otherAct, in: $0) }) { return true }
        for (text, amounts) in amountsIn where !amounts.isEmpty {
            let colon = (text as NSString).range(of: ":").location
            var covered = amounts.map { isCovered(text, $0, colon: colon, r) }
            let ends = amounts.map { numberEnd(text, NSMaxRange($0), r) }
            for index in 1..<amounts.count where !covered[index] && covered[index - 1]
                && chained(text, ends[index - 1], amounts[index].location, r.chain, r) {
                covered[index] = true
            }
            for index in stride(from: amounts.count - 2, through: 0, by: -1) where !covered[index] && covered[index + 1]
                && chained(text, ends[index], amounts[index + 1].location, r.backChain, r) {
                covered[index] = true
            }
            if covered.contains(false) { return true }
        }
        return false
    }

    /// _number_end: where an amount's number ends (its match is only its currency and first digit): its digits, points
    /// and commas, less a point or a comma that ends it ("£84, £91").
    private static func numberEnd(_ text: String, _ start: Int, _ r: ActRules) -> Int {
        let ns = text as NSString
        let rest = NSRange(location: start, length: ns.length - start)
        guard let match = r.digits.firstMatch(in: text, options: [.anchored], range: rest) else { return start }
        var run = ns.substring(with: match.range)
        while let last = run.last, last == "," || last == "." { run.removeLast() }
        return start + (run as NSString).length
    }

    /// _chained: the words between two amounts (64 code points at most) only join them, as `pattern` reads them whole,
    /// and none is an act; a determiner's words are its noun.
    private static func chained(_ text: String, _ start: Int, _ end: Int, _ pattern: NSRegularExpression,
                                _ r: ActRules) -> Bool {
        guard end >= start else { return false }
        let between = (text as NSString).substring(with: NSRange(location: start, length: end - start))
        guard between.unicodeScalars.count <= 64, found(pattern, in: between) else { return false }
        let nouns = replace(r.nouns, in: between, with: " ").lowercased()
        let words = all(r.words, in: nouns).map { (nouns as NSString).substring(with: $0) }
        return !words.contains(where: P.verbs.contains)
    }

    /// _covered: an amount in a text that sends information is what the information is about: in a message's body
    /// (after the text's first colon, or after "if", "saying", or "that" with a word of its own), a state, a limit or a
    /// cost right before it, or a document or list after it. Read back at most _COVER_WINDOW code points.
    private static func isCovered(_ text: String, _ amount: NSRange, colon: Int, _ r: ActRules) -> Bool {
        if colon != NSNotFound, colon < amount.location { return true }
        let ns = text as NSString
        let from = back(ns, from: amount.location, codePoints: P.coverWindow)
        let before = ns.substring(with: NSRange(location: from, length: amount.location - from))
        let b = before as NSString
        if let message = r.message.matches(in: before, range: NSRange(location: 0, length: b.length)).last {
            let word = b.substring(with: message.range(at: 1)).lowercased()
            let end = NSMaxRange(message.range)
            if word != "that" || r.ownWord.firstMatch(in: before, options: [.anchored],
                                                      range: NSRange(location: end, length: b.length - end)) != nil {
                return true
            }
        }
        let tail = b.substring(from: back(b, from: b.length, codePoints: 48))
        if found(r.coverBefore, in: tail) { return true }
        let after = NSMaxRange(amount)
        return r.coverAfter.firstMatch(in: text, options: [.anchored],
                                       range: NSRange(location: after, length: ns.length - after)) != nil
    }

    /// _past_payment: paid, prepaid, bought or purchased that does not report what was already done ("I paid", "the
    /// rent is paid", "already bought"): the word before it is read from the 24 code points before it.
    private static func pastPayment(_ text: String, _ r: ActRules) -> Bool {
        let ns = text as NSString
        for match in r.paid.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let start = back(ns, from: match.range.location, codePoints: 24)
            let window = ns.substring(with: NSRange(location: start, length: match.range.location - start))
            let w = window as NSString
            let before = r.lastWord.firstMatch(in: window, range: NSRange(location: 0, length: w.length))
                .map { w.substring(with: $0.range(at: 1)) } ?? ""
            if !P.reported.contains(before.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")) { return true }
        }
        return false
    }

    // MARK: A question's words

    /// The bridge's words as a plain choice reads them: no booking or reservation as a thing, no hotel "check-out" or
    /// "payment terms", and checking out where an act stands with or without its hyphen (QuestionRules).
    private static func plainWords(_ text: String, cancels: Bool, _ q: QuestionRules) -> Bool {
        found(q.anywhere, in: text) || (found(q.trial, in: text) && !found(q.noCard, in: text))
            || found(q.commaAct, in: text) || q.payAt.contains { found($0, in: text) }
            || q.payYou.contains { found($0, in: beforeColon(text)) } || pastPayment(text, q.act)
            || (!cancels && found(q.noun, in: text))
    }

    /// A header read as a label: its paying words, never its act.
    private static func labelWords(_ text: String, cancels: Bool, _ q: QuestionRules) -> Bool {
        found(q.anywhere, in: text) || (found(q.trial, in: text) && !found(q.noCard, in: text))
            || pastPayment(text, q.act) || (!cancels && found(q.noun, in: text))
    }

    /// The bridge's earlier money and offer words, kept for questions: money moved, a charge made or a priced offer
    /// taken anywhere; an offer accepted, renewed, rented, joined, signed up for or got with an amount where an act
    /// stands.
    private static func amountWords(_ text: String, label: Bool, _ q: QuestionRules) -> Bool {
        if q.priced.contains(where: { found($0, in: text) }) { return true }
        guard !label else { return false }
        return q.pricedAt.contains { found($0, in: text) } || q.pricedYou.contains { found($0, in: beforeColon(text)) }
    }

    /// A text that sends information and moves no money (the bridge's own reading: an _INFO_ACT where an act stands,
    /// every amount covered as information, none taken or paid): the question's own rules never read it.
    private static func sendsInformation(_ text: String, _ r: ActRules) -> Bool {
        found(r.infoAct, in: text) && !found(r.otherAct, in: text) && !amountPays([text], [], r)
    }

    /// A header of one word, a trailing "?" read past, is a label ("Book", "Order?"); one of more words is read as words,
    /// acts and all ("Book now", "Order food", "Card details"), as the bridge's plain_payment reads it (_is_label).
    private static func isLabel(_ header: String) -> Bool {
        var text = Substring(header)
        while text.hasSuffix("?") { text = text.dropLast() }
        return text.split(separator: " ").count <= 1
    }

    /// is_deny: an option that does not do it ("Don't", "No", "Skip", "Not now", "Keep", "Cancel" …); with `cancels`,
    /// "Cancel" is the option that does it.
    private static func isDeny(_ option: String, cancels: Bool) -> Bool {
        let text = option.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'").lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        if cancels, text == "cancel" || text.hasPrefix("cancel ") { return false }
        return P.deny.contains(text) || P.denyPrefixes.contains { text.hasPrefix($0) }
    }

    // MARK: Reading text

    /// The text as the rules read it (the bridge's one_line and _pay_head, folded): its first PAY_SCAN_MAX code points,
    /// NFC, no invisible character, a control character a space, hyphens unified, case, accents and width folded, each
    /// run of white space one space.
    private static func oneLine(_ raw: String) -> String {
        let head = String(String.UnicodeScalarView(raw.unicodeScalars.prefix(P.payScanMax)))
        let visible = String(String.UnicodeScalarView(head.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if HandsCardText.refused(scalar) { return nil }
            return scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value) ? " " : scalar
        }))
        let folded = visible.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                     locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
        let unified = actRules.map { replace($0.hyphens, in: folded, with: "-") } ?? folded
        return unified.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The text before its first colon (the question's own words, not a message it quotes).
    private static func beforeColon(_ text: String) -> String {
        text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
    }

    /// The UTF-16 offset `count` code points before `location` (the bridge counts code points).
    private static func back(_ ns: NSString, from location: Int, codePoints count: Int) -> Int {
        var at = location
        var left = count
        while at > 0, left > 0 {
            at -= 1
            if at > 0, UTF16.isTrailSurrogate(ns.character(at: at)), UTF16.isLeadSurrogate(ns.character(at: at - 1)) {
                at -= 1
            }
            left -= 1
        }
        return at
    }

    private static func found(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func all(_ regex: NSRegularExpression, in text: String) -> [NSRange] {
        regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length),
                                       withTemplate: template)
    }

    private static func compile(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    // MARK: Compiled rules

    /// The bridge's compiled patterns.
    struct ActRules {
        let anywhere, trial, noCard, commaAct, noun, paid, lastWord, amount, infoAct, otherAct, coverBefore,
            coverAfter, message, ownWord, chain, backChain, nouns, digits, words, cancelAct, bookThing, bookName,
            bookAsked, bookTitle,
            hyphens, messageAct, tip, percent, paidIn, otherAt, withPaidIn, otherYou, handOver, howMany: NSRegularExpression
        let payAt, payYou, noAmountAt, noAmountYou: [NSRegularExpression]

        init?() {
            func c(_ pattern: String) throws -> NSRegularExpression {
                guard let regex = HandsPaymentGuard.compile(pattern) else { throw Failed() }
                return regex
            }
            do {
                anywhere = try c(P.payAnywhere(plain: false))
                trial = try c(P.payTrial)
                noCard = try c(P.noCard)
                commaAct = try c(P.commaAct)
                noun = try c(P.payNoun(plain: false))
                paid = try c(P.paid)
                lastWord = try c(P.lastWord)
                amount = try c(P.amount)
                infoAct = try c(P.infoAct)
                otherAct = try c(P.otherAct)
                coverBefore = try c(P.coverBefore)
                coverAfter = try c(P.coverAfter)
                message = try c(P.message)
                ownWord = try c(P.ownWord)
                chain = try c("^(?:" + P.chain + ")$")   // fullmatch
                backChain = try c("^(?:" + P.backChain + ")$")
                nouns = try c(P.nouns)
                digits = try c(P.digits)
                words = try c(P.words)
                cancelAct = try c(P.cancelAct)
                bookThing = try c(P.bookThing)
                bookName = try c(P.bookName)
                bookAsked = try c(P.bookAsked)
                bookTitle = try c(P.bookTitle)
                hyphens = try c(P.hyphens)
                messageAct = try c(P.messageAct)
                payAt = try P.spotRules(orderAt: P.orderAt, at: P.payAt, plain: false).map(c)
                payYou = try P.spotRules(orderAt: P.youAt, at: P.youAt, plain: false).map(c)
                noAmountAt = try P.noAmount(P.payAt).map(c)
                noAmountYou = try P.noAmount(P.youAt).map(c)
                tip = try c(P.tipWord)
                percent = try c(P.percentWord)
                paidIn = try c(P.paidInWord)
                otherAt = try c(P.otherAt)
                withPaidIn = try c(P.withPaidIn)
                otherYou = try c(P.otherYou)
                handOver = try c(P.handOver)
                howMany = try c(P.howMany)
            } catch {
                return nil
            }
        }
    }

    /// A plain choice's rules: the bridge's words less what only a confirm makes a payment, and the question's own.
    struct QuestionRules {
        let act: ActRules
        let anywhere, trial, noCard, commaAct, noun, brand, visaOption, visa, cardWord, tipAct, tip, percent, paidIn,
            seat, method, methodOption: NSRegularExpression
        let payAt, payYou, priced, pricedAt, pricedYou, buying, pricedAct, bookingAct: [NSRegularExpression]

        init?(act: ActRules?) {
            guard let act else { return nil }
            func c(_ pattern: String) throws -> NSRegularExpression {
                guard let regex = HandsPaymentGuard.compile(pattern) else { throw Failed() }
                return regex
            }
            self.act = act
            do {
                anywhere = try c(P.payAnywhere(plain: true))
                trial = act.trial
                noCard = act.noCard
                commaAct = act.commaAct
                noun = try c(P.payNoun(plain: true))
                brand = try c(P.Question.brand)
                visaOption = try c(P.Question.visaOption)
                visa = try c(P.Question.visa)
                cardWord = try c(P.Question.cardWord)
                tipAct = try c(P.Question.tipAct)
                tip = try c(P.Question.tip)
                percent = try c(P.Question.percent)
                paidIn = try c(P.Question.paidIn)
                seat = try c(P.Question.seat)
                method = try c(P.Question.method)
                methodOption = try c(P.Question.methodOption)
                payAt = try P.spotRules(orderAt: P.orderAt, at: P.payAt, plain: true).map(c)
                payYou = try P.spotRules(orderAt: P.youAt, at: P.youAt, plain: true).map(c)
                priced = try [P.Question.moneyMove, P.Question.chargeMade, P.Question.take].map(c)
                pricedAt = try [P.Question.pricedAt(P.payAt)].map(c)
                pricedYou = try [P.Question.pricedAt(P.youAt)].map(c)
                buying = try [P.Question.buying(P.payAt), P.Question.buying(P.youAt)].map(c)
                pricedAct = try [P.Question.pricedAct(P.payAt), P.Question.pricedAct(P.youAt)].map(c)
                bookingAct = try [P.Question.bookingAct(P.payAt), P.Question.bookingAct(P.youAt)].map(c)
            } catch {
                return nil
            }
        }
    }

    private struct Failed: Error {}

    private static let actRules = ActRules()
    private static let questionRules = QuestionRules(act: actRules)

    // MARK: The patterns

    /// The bridge's patterns (w2-bridge 5ce82cd, machine/bridge/aster_bridge/openclaw_runtime.py), under its names and
    /// composed as it composes them, so each reads as the bridge's text does; then the question's own (`Question`).
    enum P {
        static let payScanMax = 16_384  // PAY_SCAN_MAX
        static let coverWindow = 200  // _COVER_WINDOW
        /// jobtext.unify_hyphens (which one_line runs): U+2010 and U+2011 always, and between letters a figure, en or em
        /// dash, a horizontal bar, a minus, a small or fullwidth hyphen-minus and the other dash-like marks (w2-bridge
        /// 7249fe4, 4790630, b4563dc).
        static let hyphens = #"[\u2010\u2011]|(?<=[^\W\d_])[\u2012\u2013\u2014\u2015\u2212\ufe63\uff0d\u2043\u02d7\u2027"#
            + #"\u30fb\uff3f\u2e3a\u2e3b\ufe58\u2e17\u058a\u05be\u1400\u1806\u2e1a\u2e40\u2e5d\u301c\u3030"#
            + #"\u30a0\ufe31\ufe32](?=[^\W\d_])"#

        // The order of things and a book, which no act is (_COUNT … _LEADING_BOOK).
        static let count = #"(?:\d|[£$€]|(?:a\s+)?(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty"#
            + #"|thirty|forty|fifty|dozen|hundred|thousand)\b)"#
        static let sortKey = #"(?:dates?|times?|prices?|costs?|names?|(?:first|last)\s+names?|surnames?|sizes?"#
            + #"|types?|topics?|titles?|authors?|ratings?|stars|distances?|durations?|lengths?|popularity|relevance"#
            + #"|numbers?|priorit(?:y|ies)|categor(?:y|ies)|colou?rs?|status|speakers?|importance|sections?|chapters?"#
            + #"|values?|scores?|ages?|newest|oldest|(?:most\s+)?(?:recent|popular|relevant)|departures?|arrivals?"#
            + #"|airlines?|stops|amounts?|totals?|(?:set|start|end|finish|stage|kick-?off|running)\s+times?)\b"#
        static let sorted = #"(?:by\s+"# + sortKey + #"|alphabetically\b|chronologically\b|numerically\b|(?:newest|oldest|latest"#
            + #"|earliest|most\s+recent|biggest|smallest|largest|highest|lowest|longest|shortest)\s+first\b)"#
        /// _ARRANGED, _SEQUENCED, _DOCUMENT, _BOUGHT, _THINGS_OF, _ORDER_THINGS (w2-bridge 8308d65): what "order" arranges,
        /// a list's parts unless what follows buys them, and things put in a sequence or sorted.
        static let arranged = #"(?:slides?|pages?|sections?|paragraphs?|chapters?|scenes?|steps?|tasks?|rows?|columns?|fields?|layers?"#
            + #"|tabs?|questions?|names?|results?|lists?|topics?|points?|agenda)\b"#
        static let sequenced = "(?:" + arranged + #"|(?:songs?|tracks?|playlists?|photos?|pictures?|images?|videos?|clips?|files?"#
            + #"|folders?|documents?|docs|items?|entries|emails?|messages?|notes|contacts?|guests?|people|players?"#
            + #"|teams?|speakers?|stops?|visits?|places?|cities|countries|destinations?|days|nights|legs|meetings?"#
            + #"|events?|talks?|presentations?|acts?|courses?|dishes|episodes?|readings?|rounds?|races?|matches"#
            + #"|games?|options?|flights?|fares?|hotels?|trains?|results?|speech(?:es)?|toasts?|dances?|hymns?|bands?"#
            + #"|performers?|vows|awards?|prizes?|interviews?|sessions?|panels?|workshops?|rides?|sights|attractions?"#
            + #"|museums?|heats?|presenters?|answers?|books?|films?|movies?|seasons?|levels?|candidates?"#
            + #"|priorit(?:y|ies)|appointments?|errands?|jobs?|chores?|lessons?|class(?:es)?|lectures?|exams?"#
            + #"|subjects?|drills?|exercises?|sets?|poses?|albums?|artists?|receipts?|invoices?|expenses?|statements?"#
            + #"|bills?)\b)"#
        static let document = #"(?:reports?|presentations?|decks?|books?|documents?|docs?|talks?|essays?|papers?|articles?|lists?|plans?"#
            + #"|agenda|proposals?|briefs?|contracts?|thes[ie]s|websites?|sites?|apps?|files?|folders?|notes|minutes"#
            + #"|meetings?|shows?|albums?|playlists?|courses?|stor(?:y|ies)|novels?|scripts?|speech(?:es)?|pitch(?:es)?"#
            + #"|guides?|manuals?|newsletters?|emails?|letters?|forms?|surveys?|exams?|tests?|slides?|pages?|sections?"#
            + #"|chapters?|lessons?|lectures?|podcasts?|videos?|films?|episodes?|series|projects?|tasks?"#
            + #"|itinerar(?:y|ies)|events?|programmes?|programs?|schedules?|timetables?)\b"#
        static let bought = #"(?:\s+(?:[\w'-]+\s+){0,2}?(?:printed|printing|prints?|copies|copy|delivered|delivery|online"#
            + #"|on\s+(?:vinyl|cds?|dvds?|blu-?rays?|cassettes?|tapes?|records?))\b|\s+(?:for|at|from)\s+(?:[£$€]|\d)"#
            + #"|\s*[£$€(]\s?\d|\s+of\s+(?!(?:(?:the|this|that|these|those|my|your|our|his|her|their)\s+)?"# + document
            + "))"
        static let thingsOf = #"of\s+(?:(?:the|these|those|our|my|your|his|her|their)\s+)?(?:(?:\d{1,3}|one|two|three|four|five|six"#
            + #"|seven|eight|nine|ten|twelve)\s+)?(?:"# + sequenced + #"|(?:play|service|events|speakers|business"#
            + #"|operations|precedence|appearance|importance|priority|preference|courses|dishes|acts|talks"#
            + #"|presentations)\b)"#
        /// _BOUGHT_NOUNS, _BOUGHT_OF (w2-bridge 3a87edb, 5ce82cd): what "order of" with a determiner buys (a count of
        /// anything not put in order, an amount, the usual or the same, a size, food or drink, tickets or seats); anything
        /// else after it is the order of things ("Order of the speeches?", "Order of the day"). The foods are widened
        /// ("Order of the dumplings?"), leaving out those that often name something else ("the fish course").
        static let boughtNouns = #"(?:foods?|pizzas?|fries|chips|burgers?|drinks?|coffees?|teas?|lattes?|wines?|beers?|cocktails?"#
            + #"|meals?|dinners?|lunch(?:es)?|breakfasts?|brunch(?:es)?|takeaways?|takeouts?|groceries|grocery"#
            + #"|shopping|curr(?:y|ies)|sushi|noodles|sandwich(?:es)?|salads?|starters?|desserts?|sides?|naans?"#
            + #"|biryanis?|kebabs?|wings|nuggets|tacos?|burritos?|breads?|cakes?|flowers|roses|bouquets?|tickets?"#
            + #"|seats?|dumplings?|gyoza|bao|buns|dim\s+sum|(?:spring|egg|sushi|bread|sausage|cinnamon)\s+rolls?"#
            + #"|samosas?|bhajis?|pakoras?|poppadoms?|bagels?|doughnuts?|donuts?|croissants?|pastries|muffins?"#
            + #"|biscuits|brownies|cupcakes?|scones?|pasties|wraps|ramen|pho|steaks|nachos|falafels?|gyros"#
            + #"|shawarmas?|hot\s?dogs?|ice[\s-]creams?|smoothies?|juices?|milkshakes?|sodas?|ciders?|prosecco"#
            + #"|champagne|snacks?|crisps|sweets|chocolates|lasagn[ae]s?|risottos?|soups|stews|platters|oysters?"#
            + #"|prawns?|mussels|espressos?|cappuccinos?|mochas?|flat\s+whites?|pints?)\b"#
        static let boughtOf = #"(?:[\d£$€]|(?:a\s+)?(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty"#
            + #"|thirty|forty|fifty|dozen|hundred|thousand)\b|(?:usual|same|lot|whole\s+lot|regulars?|large|small"#
            + #"|medium|big|extra|double|single|family|jumbo|mini)\b|(?:[\w'-]+\s+)?"# + boughtNouns + ")"
        static let orderThings = #"\s*[:,\u2013\u2014-]\s*"# + sorted + #"|\s+(?:"# + thingsOf + #"|in\s+which\b|"# + sorted
            + #"|(?:(?:the|these|those|this|that|my|your|our|his|her|their|all\s+the)\s+)?"# + arranged
            + "(?!" + bought + #")|(?:them|it|these|those|(?:(?:the|this|that|my|your|our|all\s+the)\s+)?"#
            + sequenced + #")\s+"# + sorted + #"|of\s+(?:the|these|those|our|my|your|his|her|their)\s+(?!"#
            + boughtOf + #")[^\W\d_])"#
        static let orderOfThings = "(?!" + orderThings + ")"
        static let bookable = #"(?:tickets?|seats?|tables?|rooms?|places?|spots?|slots?|passes|pass|spaces?|venues?|dinners?"#
            + #"|lunch(?:es)?|breakfasts?|brunch(?:es)?|meals?|drinks|trips?|tours?|sessions?|class(?:es)?|lessons?"#
            + #"|appointments?|events?|part(?:y|ies)|stays?|holidays?|flights?|trains?|hotels?|taxis?|cabs?|cars?"#
            + #"|rides?|courts?|pitch(?:es)?|lanes?|packages?|deals?|memberships?|subscriptions?|orders?|deliver(?:y|ies)"#
            + #"|bookings?|stalls?|stands?|booths?|pickups?|collections?|copies)\b"#
        static let bookNouns = #"(?:clubs?|reviews?|lists?|fairs?|launch(?:es)?|signings?|swaps?|sales?|shops?|stores?|titles?|covers?"#
            + #"|series|reports?|recommendations?|suggestions?|choices?|chapters?|characters?|genres?|shel(?:f|ves)"#
            + #"|cases?|ends|groups?)\b"#
        /// _MEDIA, _OR, _WEIGHED (w2-bridge 08b244b, 3a87edb): "book or X" is a book only beside something to read or
        /// watch, the cinema, the theatre, Netflix or a board game among them.
        static let media = #"(?:films?|movies?|audio-?books?|e-?books?|kindles?|podcasts?|shows?|series|tv|television|magazines?"#
            + #"|games?|plays?|comics?|albums?|documentar(?:y|ies)|articles?|newspapers?|papers?|musicals?|operas?"#
            + #"|cinemas?|theatres?|theaters?|netflix|youtube|telly|radio|music|(?:board|video|card)\s+games?|puzzles?"#
            + #"|crosswords?)\b"#
        static let weighOr = #"(?:\s*/\s*|\s+(?:vs\.?|versus|or)\s+)(?:(?:a|an|the)\s+)?"#
        static let weighed = "(?:" + weighOr + media + #"|\s*,\s*(?:(?:a|an|the)\s+)?"# + media
            + #"(?=\s*(?:,|or\b|and\b)))"#
        static let bookNoun = weighed + #"|\s+"# + bookNouns + #"(?!\s+"# + bookable + #"|\s+for\s+"# + count + ")"
        static let aBook = "(?!" + bookNoun + ")"
        /// _BOOK_WHICH, _BOOK_THING, _BOOK_ASKED, _NOT_A_TITLE, _BOOK_NAME, _BOOK_TITLE (w2-bridge 0e84508, 1d3417e,
        /// a9b837d): a question that asks which book (no book noun or bookable thing after "book": "Which book fair
        /// hotel?" asks which hotel), weighs a book against something to read or watch, or reads one, offers books; only
        /// a book's own name is one ("Book", "Book: Dune" when what follows holds no amount, time or count; "Book 1" or
        /// "Book A" only under a question that asks which book).
        static let bookWhich = #"\b(?:which|what|whose)\s+(?:[\w'-]+\s+)?books?\b(?!\s+(?:"# + bookNouns + "|" + bookable
            + "))"
        static let bookThing = "(?i)" + bookWhich + #"|\bbooks?(?="# + weighed + #")|\b"#
            + media + "(?:" + weighOr + #"|\s*,\s*)books?\b|\b(?:read|reading|finish|finishing|start"#
            + #"|starting)\s+(?:the|a|this|that|my|your)\s+books?\b"#
        static let bookAsked = "(?i)" + bookWhich
        static let notATitle = #"(?![^\n]{0,80}?(?:[£$€\u00a5\u20b9]\s?\d|\d{1,2}[:.]\d{2}\b|\b\d{1,2}\s?(?:am|pm)\b|\bfor\s+"#
            + count + "))"
        static let bookName = #"(?i)^\W*books?(?=\W*$|\s+(?:\d{1,3}|[a-z]|one|two|three|four|five|six|seven|eight|nine|ten"#
            + #"|[ivx]{1,4})\W*$|\s*[:\u2013\u2014-]\s*"# + notATitle + #"\w)"#
        static let bookTitle = #"(?i)^\W*books?(?=\W*$|\s*[:\u2013\u2014-]\s*"# + notATitle + #"\w)"#
        static let actSpot = #"(?:^|[.!?;:]\s+|\b(?:i|we|me|to|and|then|please|just|also)\s+)"#
        static let cancelAct = actSpot + #"cancel\s+(?:the|my|your|his|her|their|our|this|that|these|those|it|them|a|an)\b"#

        // What pays (_CARD_BRANDS … _PAY_ANYWHERE).
        static let cardBrands = #"(?:visa|master\s?card|amex|american\s+express|maestro|discover|barclaycard|monzo|revolut|starling)"#
        static let wallets = #"(?:gift\s*cards?|vouchers?|e-?wallets?|wallets?|apple\s+pay|google\s+pay|gpay|paypal|klarna|clearpay"#
            + #"|afterpay|cash\s*app|venmo|amazon\s+pay|shop\s+pay)"#
        static let card = #"(?:cards?|"# + cardBrands + ")"
        static let whose = #"(?:my|your|his|her|their|our|the|this|that)"#
        static let notPaying = #"(?!\s+(?:readers?|layouts?|views?|templates?|designs?|styles?|games?|decks?|tricks?|tables?|sorts?"#
            + #"|slots?|grids?|lists?|components?)\b)"#
        static let word = #"(?:[^\s:;.!?]|(?<=\d)\.(?=\d))+"#
        static let it = #"(?:it|this|that|them|these|those|"# + whose + #"\s+"# + word + #"(?:\s+"# + word + ")?)"

        /// _PAY_ANYWHERE. `plain`: a plain question's, where a hotel's "check-out" is no checkout. A version-control
        /// checkout ("git checkout main") is none either (w2-bridge 5158573).
        static func payAnywhere(plain: Bool) -> String {
            #"\b(?<!\bdid\syou\s)(?<!\bdo\syou\s)(?<!\bhave\syou\s)(?<!\bhad\syou\s)(?:pay|pays|paying|prepay|buy|buys"#
                + #"|buying|purchasing|subscribe|subscribes"#
                + #"|(?<!hotel\s)(?<!room\s)(?<!\bgit\s)(?<!\bsvn\s)(?<!\bcvs\s)(?<!\bhg\s)(?:checkouts?"#
                + (plain ? "" : "|check-out")
                + #")(?!\s+(?:time|times|is|was|at|by|date|hours?|desk|till|until"#
                + #"|before)\b)"#
                + #"|subscribing|donate|donates|donating|card details|card number|credit card|debit card|cvv|cvc"#
                + #"|pre-?order(?:s|ing)?"#
                + #"|(?:continue|go|proceed|move|head|get|carry\s+on)\s+(?:on\s+)?(?:to|through|with|onto)\s+(?:the\s+)?"#
                + #"(?:payment|billing|card|checkout)\s+(?:pages?|steps?|screens?|stages?|forms?|sections?|details?)"#
                + #"|(?:open|load|visit)\s+(?:the\s+)?(?:payment|billing|checkout)\s+(?:pages?|steps?|screens?|forms?)"#
                + #"|enter\s+(?:"# + whose + #"|an?)\s+(?:new\s+)?(?:saved\s+)?(?:credit\s+|debit\s+|bank\s+|payment\s+)?cards?"#
                + notPaying + #"|enter\s+(?:"# + whose + #"\s+)?"# + cardBrands
                + #"|(?:save|store|remember|link|register)\s+(?:"# + whose + #"|an?)\s+(?:new\s+)?(?:credit\s+|debit\s+|bank\s+"#
                + #"|payment\s+)?(?:cards?|payment\s+(?:methods?|details))"# + notPaying
                + #"|(?:accept|approve|authori[sz]e|allow|confirm|ok|okay)\s+(?:the|this|that|a|an|my)\s+(?:[a-z]+\s+)?"#
                + #"(?:charges?|debits?)"#
                + #"|(?:use|redeem|spend|apply)\s+(?:my|your|our|his|her|their)\s+(?:[a-z]+\s+){0,2}(?:points|miles|avios|credits?)"#
                + #"|(?:charge|bill)\s+"# + whose + #"\s+(?:[a-z]+\s+)?(?:"# + card + #"|accounts?)"# + notPaying
                + #"|(?:charge|bill)\s+"# + it + #"\s+(?:to|on)\s+(?:"# + whose + #"\s+)?(?:[a-z]+\s+)?(?:"# + card
                + #"|accounts?|tab|rooms?)"# + notPaying
                + #"|(?:put|stick|pop)\s+"# + it + #"\s+on\s+"# + whose + #"\s+(?:[a-z]+\s+)?(?:"# + card + #"|tab|accounts?"#
                + #"|rooms?|bill)"# + notPaying
                + #"|use\s+"# + whose + #"\s+(?:saved\s+|stored\s+)?(?:credit\s+|debit\s+)?cards?"# + notPaying
                + #"|add\s+(?:my|your|a|a\s+new)\s+(?:credit\s+|debit\s+|bank\s+|payment\s+)?cards?"# + notPaying
                + #"|(?:use|add|apply|redeem|load|spend)\s+(?:"# + whose + #"\s+|an?\s+)?(?:[a-z]+\s+)?(?:"# + cardBrands + "|"
                + wallets + ")"
                + #"|(?:with|via|using|through)\s+(?:"# + whose + #"\s+)?(?:"# + cardBrands + "|" + wallets + ")"
                + #"|settle\s+(?:up|(?:the|my|your|our|this|that)\s+(?:[a-z]+\s+)?(?:bills?|invoices?|tabs?|balances?|debts?"#
                + #"|accounts?))"#
                + #"|place\s+(?:a|an|the|my|your|this|that)\s+(?:"# + word + #"\s+)?(?:bets?|bids?|wagers?)"#
                + #"|finish(?:ing)?\s+(?:the\s+)?check(?:ing)?[\s-]?out"#
                + #"|(?:visa|mastercard|amex|maestro|card)\s+ending(?:\s+in)?\s+\d{4})\b"#
        }

        static let cardNeeded = #"(?:cards?\s+(?:is\s+)?(?:required|needed|on\s+file)|(?:add|enter|needs?|requires?|takes?|with)\s+"#
            + #"(?:a|your|my)\s+(?:credit\s+|debit\s+|payment\s+)?card)\b"#
        static let payTrial = #"\btrials?\b[^;]{0,60}?\b"# + cardNeeded + #"|\b"# + cardNeeded + #"[^;]{0,60}?\btrials?\b"#
        static let noCard = #"\b(?:no|without(?:\s+a)?)\s+(?:credit\s+|debit\s+)?card\b"#

        // Where an act stands (_BUTTON_AT … _YOU_AT).
        static let buttonAt = #"\b(?:click|clicking|press|pressing|tap|tapping|hit|hitting|select|selecting|push|pushing)\s+"#
            + #"(?:on\s+)?(?:the\s+)?[\"'\u2018\u201c\[(]?"#
        static let payAt = "(?:" + actSpot + #"|\b(?:i|we)(?:['\u2019](?:ll|d)|\s+(?:can|could|will|would|shall|should|may|might"#
            + #"|must))\s+|\blet(?:['\u2019]s|\s+(?:me|us))\s+|"# + buttonAt + ")"
        static let orderAt = "(?:" + payAt + #"|[,\u2014\u2013]\s*|\s-\s+)"#
        static let modals = #"(?:can|could|will|would|shall|should|may|might|must)"#
        static let youAt = #"(?:\b"# + modals + #"\s+you\s+(?:please\s+)?|(?<!\bif\s)(?<!\bwhether\s)(?<!\bdid\s)(?<!\bdo\s)"#
            + #"(?<!\bhave\s)(?<!\bhad\s)\byou(?:['\u2019](?:ll|d)|\s+"# + modals + #"|\s+please)\s+(?:please\s+)?)"#

        // A checkout named by its order (_OWNER … _ORDER_ACT).
        static let owner = #"(?:my|your|his|her|their|our)"#
        static let things = #"(?:running|batting|speaking|playing|seating|reading|starting|finishing|boarding|pecking|word|alphabetical"#
            + #"|chronological|numerical|reverse|ascending|descending|sort|date|right|correct|wrong|slides?|pages?"#
            + #"|speakers?|list|playlists?|songs?|tracks?|files?|columns?|rows?|tabs?|steps?|tasks?|photos?|chapters?"#
            + #"|scenes?|in|of|to|for|by|on|at|with|and|or|from)"#
        static let nameWord = "(?!" + things + #"\b)"# + word + #"\s+"#
        static let orderName = "(?:" + nameWord + "){0,3}"
        static let inOrder = #"\s+(?:the|these|those|that|this|they|we|you|it)\s+(?:[\w'-]+\s+){0,2}(?:go|goes|went|come|comes|came"#
            + #"|appear|appears|happen|happens|run|runs|play|plays|sit|sits|speak|speaks|stand|stands|arrive|arrives"#
            + #"|are|is|were|was|should|will|would)\b"#
            + #"|\s+(?:we|they|you|i|he|she)\s+[\w'-]+(?:\s+(?:them|it|these|those|him|her))?\s+in\b"#
        static let orderAct = #"(?:submit|complete|confirm|finali[sz]e|finish|place|repeat)\s+(?:"# + owner + #"\s+"# + orderName
            + #"orders?\b(?!\s+cancel\w*)|(?:(?:the|this|that|these|those|an?)\s+"# + orderName + "|(?:"
            + nameWord + #"){1,3})?orders?\b(?!\s+(?:in\s+which\b|cancel\w*|"# + thingsOf + ")|"
            + inOrder + "))"

        /// _PAY_NOUN. `plain`: a plain question's, where a booking or a reservation as a thing pays nothing, nor do a
        /// contract's payment terms.
        static func payNoun(plain: Bool) -> String {
            #"\b(?:"# + (plain ? "" : "booking|bookings|reservation|reservations|")
                + #"payment|payments|purchase|purchases|subscription|subscriptions"#
                + #"|donation|donations|direct\s+debits?|standing\s+orders?|transactions?"#
                + #"|(?:the|this|that|a|an|my|your|our|his|her|their)\s+(?:(?:bank|money|wire|cash|international|faster|instant"#
                + #"|online)\s+)?transfers?(?!\s+(?:of\s+)?(?:files?|data|photos?|images?|videos?|ownership)\b))\b"#
                + #"(?!\s+(?:confirmation|receipt|invoice|reference|number|details|email|e-mail|page|link|history|status|summary"#
                + #"|site|website|app|id"# + (plain ? "|term" : "") + #")s?\b)"#
        }

        static let paid = #"\b(?:paid|prepaid|bought|purchased)\b(?!\s+(?:invoices?|receipts?|bills?|statements?"#
            + #"|confirmations?)\b)"#
        static let reported: Set<String> = [
            "i", "i've", "ive", "we", "we've", "you", "you've", "he", "she", "they", "they've", "it", "it's", "is",
            "are", "was", "were", "been", "has", "have", "had", "already", "just", "as",
        ]
        static let lastWord = #"([A-Za-z'’]+)[^A-Za-z'’]*$"#
        static let reorderThings = #"(?!\s+(?:(?:the|my|your|our|his|her|their|these|those|this|that|all)\s+)?(?:slides?|pages?"#
            + #"|lists?|rows?|columns?|tabs?|songs?|tracks?|playlists?|photos?|chapters?|scenes?|steps?|tasks?"#
            + #"|sections?|paragraphs?|files?|folders?|layers?|questions?|names?|results?|fields?|cards?)\b)"#
        static let commaAct = #"[,\u2014\u2013]\s*(?:(?:book|order"# + orderOfThings + #"|reserve)\s+(?:it|them|the|a|an"#
            + #"|this|that|my|your|one)\b"#
            + #"|check\s+out\b(?!\s+(?:the|this|that|these|those|my|your|his|her|our|their)\b))"#

        // An amount, and what an amount sent as information is about (_NUMBER … _DIGITS).
        static let number = #"(?:a|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty|fifty"#
            + #"|sixty|seventy|eighty|ninety|hundred|thousand)"#
        static let currencyWords = #"pounds?|quid|dollars?|euros?|bucks|pence|cents?"#
        static let amount = #"(?i)(?:[£$€\u00a5\u20b9]\s?\d"#
            + #"|(?<![\w.,])\d[\d,.]{0,30}(?:\s?€|[\s-]?(?:gbp|usd|eur|pln|chf|jpy|zł|"# + currencyWords + #")\b)"#
            + #"|\b(?:gbp|usd|eur|pln|chf|jpy)\s?\d"#
            + #"|\b"# + number + #"(?:[\s-]"# + number + #"){0,2}\s+(?:"# + currencyWords + #")\b)"#
        static let infoWords = #"send|sending|tell|telling|reply|replying|respond|forward|forwarding|e-?mail|e-?mailing|text|texting"#
            + #"|message|messaging|dm|share|sharing|post|posting|publish|tweet|ask|asking|remind|notify|say"#
            + #"|whatsapp|slack|imessage|telegram|signal|sms|ping|update|write\s+(?:to|back)"#
            + #"|let\s+(?:\S+\s+){1,3}?know|drop\s+(?:\S+\s+){1,2}?(?:a\s+)?(?:line|note|message|text)"#
        static let otherWords = #"pick|choose|select|take|grab|secure|lock|go\s+(?:for|with)|proceed|get|accept|renew|rent|hire|join"#
            + #"|sign|buy|pay|reserve|transfer|wire|top|tip|charge|bill|put|use|add|spend|lend|move"#
            + #"|withdraw|leave|settle|bet|bid|place|confirm|submit|complete|finish|finali[sz]e|start|upgrade|enrol"#
            + #"|enroll|register|request|approve|allow|keep|rebook|extend|activate|claim|enter|split|give|chip"#
            + #"|donate|subscribe|purchase|checkout|venmo|paypal|zelle|revolut|monzo|wise|cash|apply|redeem|load"#
            + #"|fund|deposit|invest|say\s+(?:yes|ok|okay)|fork\s+out|shell\s+out|splash(?:\s+out)?|stump\s+up|chuck"#
            + #"|snap\s+up|cough\s+up|splurge"#
        static let infoAct = "(?:" + payAt + #"|\byou\s+(?:please\s+)?)(?:"# + infoWords + #")\b"#
        /// _MESSAGE_ACT (w2-bridge 264dd21, bc72447): a message to someone, where an act stands or after "you": a chat
        /// app as the verb, tell or let someone know, ask, remind, ping, notify, thank, congratulate, wish, answer, text,
        /// email, message, DM, invite, voice-note, cc or send someone, update someone with a colon, respond, reply,
        /// write, speak, talk, say, mention, pass on, send or forward to someone, share with someone, drop someone a
        /// line, leave someone a voicemail or a note, leave a review or a comment, comment on, put it in the chat, call
        /// someone and say. A thing's own words ("Signal is weak", "Discord server"), a word to him ("tell me", "remind
        /// me", "thank you") and a thing after the verb ("Ping the server", "Email the receipt") are none. A yes/no that
        /// names one is a send (confirm_plan), and its question names who it goes to (messagesSomeone).
        static let notHim = #"(?!\s+(?:me|us|you|myself|ourselves|yourself)\b)"#
        static let noName = #"(?:me|us|you|myself|ourselves|yourself|it|this|that|them|these|those|the|a|an|my|your|our|his|her|their"#
            + #"|its|back|out|up|over|around|away|again|now|later|today|tonight|tomorrow|first|if|whether|what|which|who"#
            + #"|whom|when|where|how|why|about|for|to|on|in|at|with|from|all|everything|anything|something|nothing|here"#
            + #"|there|please|yes|no|so)\b"#
        static let whom = #"(?=\s+(?:(?!"# + noName + #")[^\W\d_]|@\w))"#  // a name or a handle (w2-bridge e55cff1)
        static let name = #"\s+(?:(?!"# + noName + #")[^\W\d_][\w'\u2019-]*|@[\w.]+)"#
        static let chatApps = #"(?:whatsapp|imessage|telegram|signal|slack|sms|messenger|teams|discord|viber|wechat|skype)"#
        static let appWords = #"(?:or|and|vs|versus|nor|is|was|are|were|has|had|app|apps|group|groups|chat|chats|channel|channels|call"#
            + #"|calls|number|strength|account|accounts|meeting|meetings|link|links|server|servers|workspace|thread"#
            + #"|threads|notifications?|status)\b"#
        static let messageAct = "(?:" + payAt + #"|\byou\s+(?:please\s+)?)(?:"# + chatApps + #"(?!\s*(?:/|['\u2019]s\b)|\s+"#
            + appWords + ")"
            + "|tell" + notHim + #"|let\s+(?!(?:me|us|you)\b)(?:\S+\s+){1,12}?know"#
            + #"|(?:ask|remind|ping|notify|thank|congratulate|wish|answer|text|e-?mail|message|dm|invite|voice-?note|cc|bcc|send)"#
            + whom + "|update" + name + #"(?:\s+[\w'\u2019-]+)?(?=\s*:)"#
            + #"|(?:respond|reply|write(?:\s+back)?|speak|talk|say\s+(?:\S+\s+){0,6}?|mention\s+(?:\S+\s+){0,4}?"#
            + #"|pass\s+(?:\S+\s+){0,4}?on\s+|send\s+(?:\S+\s+){1,4}?|forward\s+(?:\S+\s+){0,4}?)\s*to"# + whom
            + #"|share\s+(?:\S+\s+){0,4}?with"# + whom + "|drop" + name + #"\s+(?:a\s+)?(?:line|note|message|text|email)"#
            + "|leave(?:" + name + #")?\s+(?:a\s+)?(?:voicemail|voice\s+note|message|note|review|comment)"#
            + #"|comment\s+on|put\s+(?:\S+\s+){0,4}?in\s+(?:the\s+)?(?:\S+\s+){0,2}?(?:chat|group|thread|channel)"#
            + "|call" + name + #"\s+and\s+(?:say|tell))\b"#
        /// _VERBS: every verb of either kind as a word, and with an -s (computed by the bridge from _INFO_WORDS,
        /// _OTHER_WORDS, "order" and "book"; w2-bridge bad8e0f adds the colloquial spending verbs, less "out" and "up").
        static let verbs: Set<String> = [
            "accept", "accepts", "activate", "activates", "add", "adds", "allow", "allows", "apply", "applys",
            "approve", "approves", "ask", "asking", "askings", "asks", "bet", "bets", "bid", "bids", "bill", "bills",
            "book", "books", "buy", "buys", "cash", "cashs", "charge", "charges", "checkout", "checkouts", "chip",
            "chips", "choose", "chooses", "chuck", "chucks", "claim", "claims", "complete", "completes", "confirm",
            "confirms", "cough", "coughs", "deposit", "deposits", "dm", "dms", "donate", "donates", "drop", "drops",
            "e-mail", "e-mails", "email", "emailing", "emailings", "emails", "enrol", "enroll", "enrolls", "enrols",
            "enter", "enters", "extend", "extends", "finalise", "finalises", "finalize", "finalizes", "finish",
            "finishs", "fork", "forks", "forward", "forwarding", "forwardings", "forwards", "fund", "funds", "get",
            "gets", "give", "gives", "go", "gos", "grab", "grabs", "hire", "hires", "imessage", "imessages", "invest",
            "invests", "join", "joins", "keep", "keeps", "leave", "leaves", "lend", "lends", "let", "lets", "load",
            "loads", "lock", "locks", "message", "messages", "messaging", "messagings", "monzo", "monzos", "move",
            "moves", "notify", "notifys", "ok", "okay", "okays", "oks", "order", "orders", "pay", "paypal", "paypals",
            "pays", "pick", "picks", "ping", "pings", "place", "places", "post", "posting", "postings", "posts",
            "proceed", "proceeds", "publish", "publishs", "purchase", "purchases", "put", "puts", "rebook", "rebooks",
            "redeem", "redeems", "register", "registers", "remind", "reminds", "renew", "renews", "rent", "rents",
            "reply", "replying", "replyings", "replys", "request", "requests", "reserve", "reserves", "respond",
            "responds", "revolut", "revoluts", "say", "says", "secure", "secures", "select", "selects", "send",
            "sending", "sendings", "sends", "settle", "settles", "share", "shares", "sharing", "sharings", "shell",
            "shells", "sign", "signal", "signals", "signs", "slack", "slacks", "sms", "smss", "snap", "snaps", "spend",
            "spends", "splash", "splashs", "split", "splits", "splurge", "splurges", "start", "starts", "stump",
            "stumps", "submit", "submits", "subscribe", "subscribes", "take", "takes", "telegram", "telegrams", "tell",
            "telling", "tellings", "tells", "text", "texting", "textings", "texts", "tip", "tips", "top", "tops",
            "transfer", "transfers", "tweet", "tweets", "update", "updates", "upgrade", "upgrades", "use", "uses",
            "venmo", "venmos", "whatsapp", "whatsapps", "wire", "wires", "wise", "wises", "withdraw", "withdraws",
            "write", "writes", "yes", "yess", "zelle", "zelles",
        ]
        static let otherAct = "(?:" + payAt + #"|\byou\s+(?:please\s+)?)(?:"# + otherWords + "|order" + orderOfThings
            + "|book" + aBook + #")\b"#
        static let coverBefore = #"(?i)(?:\b(?:is|are|was|were|be|been|being|costs?|costing|came\s+to|comes\s+to|come\s+to|totals?|totall?ed|at"#
            + #"|under|below|over|above|within|up\s+to|around|about|approx(?:imately)?|than|from)|['\u2019]s"#
            + #"|\b(?:owes?|owed|owing)(?:\s+\w+)?"#
            + #"|\b(?:i|we)(?:['\u2019](?:ve|d)|\s+have|\s+had)?\s+(?:already\s+|just\s+)?(?:paid|spent|sent|transferred|wired"#
            + #"|moved|gave|lent)(?:\s+(?:you|him|her|them|back|the|that|it))?"#
            + #"|\b(?:up|down|rose|risen|fell|fallen|dropped|increased|decreased|grew|shrank)\s+by"#
            + #"|\b(?:price|prices|total|cost|costs|fare|fares|quote|quotes|bill|bills|invoice|invoices|receipt|receipts"#
            + #"|estimate|estimates|balance|links?|emails?|itinerar(?:y|ies)|comparisons?|options?)"#
            + #"(?:\s+(?:of|for|is|was))?\s*[:,\u2014\u2013~-]?)\s*[\"'(\[~\u2248]*$"#
        static let coverAfter = #"(?i)[\d,.]{0,30}(?:(?:\s{1,8}[\w'-]+)?\s{1,8}(?:details|info|information|quotes?|breakdown|summary|options?"#
            + #"|list|links?|screenshots?|receipts?|invoices?|confirmations?|fares?|prices?|bills?|estimates?|deals?|totals?"#
            + #"|codes?|emails?|itinerar(?:y|ies)|comparisons?|address(?:es)?)"#
            + #"|[)\]\"']?\s{1,8}(?:is|was|are|were|has|had)\b)"#
        static let message = #"(?i)\b(that|saying|says|said|asking|whether|if|to\s+say|to\s+ask)\s"#
        static let ownWord = #"(?i)\s{0,8}(?!"# + number + #"\b)(?:[a-z]{2,}|i(?:['\u2019][a-z]{1,2})?\b)"#
        static let chain = #"(?i)\s{0,8}(?:,|/|and|or|vs\.?|versus|to|then|plus|[-\u2013\u2014])\s{1,8}(?:the\s{1,8})?"#
            + #"(?:[\w'-]+\s{1,8}){0,2}|\s{0,8}[,/-]\s{0,8}"#
        static let backChain = #"(?i)\s{0,8}(?:vs\.?|versus|to|[-\u2013\u2014/])\s{0,8}"#
        static let nouns = #"(?i)\b(?:the|a|an|my|your|his|her|our|their)\s+(?:[\w'-]+\s+){0,2}"#
        static let digits = #"[\d,.]{0,30}"#
        static let words = #"[a-z]+(?:[-'][a-z]+)*"#
        /// _NOT_READING (w2-bridge f6fde3c): checking out the reviews, a gallery, a museum, a castle or a market looks at
        /// it.
        static let notReading = #"(?!\s+(?:the|this|that|these|those|my|your|his|her|our|their)\s+(?:[\w'-]+\s+)?(?:reviews?|menus?"#
            + #"|photos?|pictures?|videos?|links?|articles?|posts?|pages?|sites?|websites?|options?|lists?|places?"#
            + #"|areas?|news|blogs?|deals?|galler(?:y|ies)|museums?|castles?|exhibitions?|exhibits?|parks?|markets?"#
            + #"|shops|stalls?|cathedrals?|churches|gardens?|views?|sights|beach(?:es)?|towns?|villages?"#
            + #"|neighbou?rhoods?|venues?|caf(?:e|\u00e9)s?|restaurants?|bars?|pubs?)\b)"#

        /// _NOT_THE_THING (w2-bridge 1db7162): what is said about a thing booked rather than the thing itself ("Get the
        /// seat numbers?", "Get the table of contents?").
        static let notTheThing = #"(?!\s+(?:of\s+contents|temperatures?|numbers?|layouts?|plans?|maps?|details?|info|names?|lists?"#
            + #"|charts?|data|keys?|codes?|availability|photos?|reviews?|service)\b)"#
        /// _DEVICE (w2-bridge 4d02964): where a file goes, not money ("Transfer it to my laptop?"); a transfer or a wire
        /// to anything else moves money ("Transfer to Ana?").
        static let device = #"(?:(?:my|your|our|his|her|their|the|a|an|another|this|that|new|old)\s+){0,2}(?:laptops?"#
            + #"|computers?|pcs?|macs?|macbooks?|phones?|iphones?|ipads?|tablets?|drives?|disks?|usb|sticks?|folders?"#
            + #"|clouds?|desktops?|servers?|devices?|cameras?|tvs?|printers?|dropbox|icloud|google\s+drive|onedrive)\b"#

        /// _spot_rules: the payment words that count only where an act stands, money sent or moved with or without a
        /// determiner among them, and a transfer or a wire to someone (w2-bridge 4d02964), and an order of food or of the
        /// usual by its count, got or not ("An order of fries?", "Get two orders of the wings?"; w2-bridge 5ce82cd).
        /// `plain`: a plain question's, where checking out counts with its hyphen too (its "check-out" noun does not count
        /// anywhere there).
        static func spotRules(orderAt: String, at: String, plain: Bool) -> [String] {
            [orderAt + orderAct,
             at + "(?:book" + aBook + "|order" + orderOfThings + "|reserve|" + (plain ? #"check[\s-]+out"# : #"check\s+out"#)
                + notReading
                + #"|bet|bets|betting|bid|bids|bidding|wager|venmo|paypal"#
                + #"|zelle|revolut|monzo|cash\s*app|top[ -]?up|top\s+(?:\S+\s+){1,3}?up|chip\s+in"#
                + #"|split\s+(?:the|this|that|our|my)\s+(?:bill|cost|tab|check)"#
                + #"|(?:send|transfer|wire|move|give|lend|pay|add|put|deposit)\s+(?:\S+\s+){0,2}?(?:(?:the|my|your"#
                + #"|our|his|her|their|some|any|more|extra)\s+)?(?:money|funds|cash|deposit)(?![\w-])(?!\s+(?:flow"#
                + #"|machines?|points?|back)\b)|(?:transfer|wire)\s+(?:(?:it|them|this|that|these|those)\s+)?(?:back"#
                + #"\s+|over\s+)?to\s+(?!"# + device + ")"
                + #"|(?:get|grab|secure|snag|nab|bag)\s+(?:\S+\s+){0,3}?(?:tickets?"#
                + #"|seats?)\b"# + notTheThing + #"|(?:get|call|order|book|grab|hail|request)\s+(?:me\s+|us\s+)?(?:an?"#
                + #"|the|another)\s+(?:uber|lyft"#
                + #"|bolt|taxi|cab|minicab|ride)s?|(?:rent|hire)\s+(?:a|an|the|this|that|my|our|two|2)\b"#
                + #"|(?:take|snag|grab|get|accept|claim|go\s+for|lock\s+in)\s+(?:the|this|that|a)\s+(?:[\w'-]+\s+)?"#
                + #"deals?|(?:(?:get|grab|have|want|add)\s+(?:me\s+|us\s+)?)?(?:an?|one|two|three|four|five|six"#
                + #"|\d{1,2})\s+orders?\s+of\s+(?:(?:the|some)\s+)?"# + boughtOf + #")\b"#,
             at + #"re-?order\b"# + reorderThings]
        }

        /// _no_amount_rules (w2-bridge 2b5de8d, 1db7162): payments that name no amount, where an act stands (at `at`):
        /// a tip given to anyone, a card linked, credit recharged or a card reloaded, anything renewed or upgraded but
        /// software, a fare taken or gone with, a place, a table, a room or a seat got, held or claimed, a class signed up
        /// for, a bank account linked or a wallet set up, a paid add-on, a streaming plan got, and giving.
        static func noAmount(_ at: String) -> [String] {
            [at + #"(?:(?:leave|add|include|give|pay|put\s+on|put\s+in|round\s+up\s+(?:for|with))\s+(?:a\s+"#
                + #"|the\s+|some\s+|an\s+extra\s+)?(?:tip|gratuity|service\s+charge)|(?:give|leave|hand)\s+(?:\S+\s+){1,2}?"#
                + #"(?:a\s+|some\s+|an?\s+extra\s+|a\s+little\s+)?(?:tip|gratuity)\b(?!\s+(?:about|on|that|re)\b)"#
                + #"|(?:leave|add|give)\s+"#
                + #"(?:something|a\s+little|a\s+bit)\s+(?:extra\s+)?(?:for|to)|tip(?:ping)?\s+(?!(?:off|over|point|points"#
                + #"|toe|top|scales?|balance|jar|box|sheet|line|of)\b)(?=(?:(?:the|a|an|our|my|your|his|her|their)\s+)?"#
                + #"[^\W\d_])|how\s+much\s+(?:should\s+(?:i|we)\s+|to\s+|do\s+(?:i|we)\s+)?tip)\b"#,
             at + #"(?:link|register|connect|save|store|remember|add)\s+(?:"# + whose + #"|an?)\s+(?:new\s+)?"#
                + #"(?:(?!(?:library|loyalty|membership|member|student|staff|id|identity|sim|memory|sd|graphics"#
                + #"|video|sound|network|business|reward|rewards|nectar|clubcard|boarding|key|gift|the)\b)[\w'-]+\s+"#
                + #"cards?"# + notPaying + #"|"# + cardBrands + #")\b"#,
             at + #"(?:(?:recharge|top\s*-?\s*up|reload|refill|add|buy)\s+(?:"# + whose + #"\s+|an?\s+|some\s+"#
                + #"|more\s+)?(?:[\w'-]+\s+){0,2}?(?:credit|balance|airtime)|(?:recharge|top\s*-?\s*up|reload"#
                + #"|refill)\s+(?:"# + whose + #"\s+|an?\s+)?(?:[\w'-]+\s+){0,2}?(?:cards?|pass|passes|oyster"#
                + #"|wallet))\b"#,
             at + #"(?:(?:renew|upgrade)\b(?!\s+(?:(?:the|my|your|our|this|that|all\s+the|to\s+the\s+(?:latest"#
                + #"|newest|new)|to)\s+)?(?:apps?|chrome|browsers?|macos|ios|ipados|watchos|windows|android|linux|os"#
                + #"|software|firmware|drivers?|packages?|dependencies|deps|node|npm|python|pip|homebrew|brew"#
                + #"|librar(?:y|ies)|plugins?|extensions?|system|kernel|versions?|releases?|certificates?|certs?"#
                + #"|sessions?|tokens?|keys?|passwords?|xcode|git|docker|images?|containers?|databases?|db|schemas?"#
                + #"|servers?|tools?|cli|sdks?)\b)"#
                + #"|(?:join|sign\s+up\s+(?:for|to)|enrol(?:l)?\s+in|subscribe\s+to)\s+(?:"# + whose
                + #"\s+|an?\s+)?(?:[\w'-]+\s+){0,2}?(?:prime|premium|membership|plus|pro|gold|platinum|plan|gym)\b"#
                + #"|(?:get|take|buy|start|choose|pick|go\s+for|switch\s+to)\s+(?:the|a|an)\s+(?:annual|monthly"#
                + #"|yearly|weekly|paid|premium|pro|plus|family|unlimited|business|gold|platinum)\s+(?:plan|membership"#
                + #"|subscription|pass|tier|option|package|bundle)\b)"#,
             at + #"(?:get|take|grab|secure|lock\s+in|go\s+for|go\s+with|choose|select|opt\s+for|switch\s+to"#
                + #"|change\s+to|move\s+to|book|buy)\s+(?:the|a|this|that)\s+(?:[\w'-]+\s+)?fares?"#
                + #"\b(?!\s+(?:details|info|information|rules|conditions|terms|breakdown|summary|list|links?"#
                + #"|options?|prices?|comparison)\b)"#,
             at + #"(?:(?:get|grab|hold|secure|snag|nab|bag|take|lock\s+in|claim)\s+(?:(?:me|us|him|her|them)\s+)?"#
                + #"(?:(?:a|an|the|this|that|our|my|some|two|three|four|five|six|\d)\s+)?(?:[\w':-]+\s+){0,2}?"#
                + #"(?:tables?|rooms?|slots?|spots?|places?|seats?|courts?|pitch(?:es)?|lanes?|cabins?|berths?|beds?"#
                + #"|tickets?|appointments?|sittings?|bookings?|reservations?)\b"# + notTheThing
                + #"|(?:re|pre)-?book(?:ing|ed|s)?\b|(?:sign|enrol|enroll|register)\s+(?:(?:me|us|him|her|them"#
                + #"|[^\W\d_][\w'-]*)\s+)?(?:up\s+)?(?:for|in|on|to)\s+(?:(?:the|a|an|this|that|our|my|his|her)\s+)?"#
                + #"(?:[\w'-]+\s+){0,3}?(?:class(?:es)?|courses?|lessons?|workshops?|sessions?|races?|marathon|10k|5k"#
                + #"|triathlon|camps?|retreats?|bootcamp|programmes?|programs?|tours?|trips?|excursions?)\b"#
                + #"|(?:get|put|book)\s+(?:me|us|him|her|them)\s+(?:on|onto|in|into)\s+(?:(?:the|a|an)\s+)?"#
                + #"(?:[\w':-]+\s+){0,2}?(?:ferry|ferries|flights?|trains?|bus|buses|coach|coaches|boats?|planes?"#
                + #"|tours?|trips?|class(?:es)?|courses?|waitlists?|guest\s+lists?)\b|put\s+(?:me|us|him|her|them"#
                + #"|[^\W\d_][\w'-]*)\s+down\s+for\b)"#,
             at + #"(?:(?:link|connect|add|set\s+up|register|verify)\s+(?:my|your|our|the|a|an|this|that)\s+"#
                + #"(?:[\w'-]+\s+){0,2}?(?:bank|current|savings|payment|paypal|checking|credit|debit|monzo|revolut"#
                + #"|starling|wise|card)\s+accounts?|(?:link|connect|set\s+up|enable|activate)\s+(?:"# + whose
                + #"\s+|an?\s+)?(?:"# + cardBrands + #"|"# + wallets + #")|make\s+(?:"# + whose
                + #"\s+)?(?:[\w'-]+\s+)?(?:"# + cardBrands + #"|"# + wallets + #"|cards?)\s+(?:the\s+)?(?:default"#
                + #"|primary|main))\b"#,
             at + #"(?:add|get|buy|include|choose|select|opt\s+for)\s+(?:(?:a|an|the|some|extra|my|our)\s+)?"#
                + #"(?:(?:checked|hold|extra|cabin)\s+)?(?:bags?|luggage|baggage|suitcases?|priority\s+boarding"#
                + #"|(?:(?:travel|trip|holiday|cancellation|gadget|phone|rental|car|excess|breakdown|home|contents"#
                + #"|pet)\s+)?insurance|(?:extra\s+)?legroom|seat\s+selection|lounge\s+access|fast\s+track"#
                + #"|airport\s+parking|gift\s+wrap(?:ping)?|(?:next-day|express|same-day|priority|tracked|premium"#
                + #"|faster|nominated-day)\s+(?:delivery|shipping|postage)|(?:more|extra)\s+(?:data|minutes|storage"#
                + #"|space)|(?:data|minutes|roaming)\s+(?:to|on)\s+(?:my|the|your|our)\s+(?:plan|bundle|contract"#
                + #"|allowance|account|phone))\b(?!\s+(?:photos?|pictures?|details?|info|to\s+the\s+(?:list|sheet|doc"#
                + #"|spreadsheet|notes?))\b)"#,
             at + #"(?:(?:get|start|join|buy|try|sign\s+up\s+(?:for|to)|subscribe\s+to|switch\s+to|add)\s+"#
                + #"(?:(?:a|an|the)\s+)?(?:netflix|disney\+?|disney\s+plus|hulu|spotify|apple\s+music|apple\s+tv\+?"#
                + #"|apple\s+one|youtube\s+(?:premium|music|tv)|amazon\s+prime|prime\s+video|now\s+tv|paramount\+?"#
                + #"|hbo|audible|kindle\s+unlimited|icloud\+?|chatgpt\s+plus|tidal|deezer|crunchyroll|dazn)"#
                + #"|recharge\s+(?:my|your|the|his|her|our)\s+(?:phone|mobile|sim))\b"#,
             at + #"(?:sponsor\s+(?=[^\W\d_])|back\s+(?:the|a|an|this|that|their|his|her|our|[^\W\d_][\w'-]*"#
                + #"['\u2019]s)\s+(?:[\w'-]+\s+){0,2}?(?:kickstarter|campaign|crowdfunder|crowdfunding|project"#
                + #"|patreon|fundraiser|gofundme|indiegogo|appeal)\b|(?:give|contribute|chip\s+in|donate)\s+to\s+"#
                + #"(?:(?:the|a|an|this|that|our|his|her|their)\s+)?(?:[\w'-]+\s+){0,3}?(?:appeal|charity|charities"#
                + #"|fundraiser|cause|collection|whip-?round|kitty|pot|campaign|gift|present|hospice|food\s+bank"#
                + #"|crowdfunder|kickstarter|gofundme|patreon|leaving\s+(?:do|gift|present))\b)"#]
        }
        /// _TIP, _PERCENT, _PAID_IN, _OTHER_AT, _WITH_PAID_IN (w2-bridge 2b5de8d).
        static let tipWord = #"\b(?:tip|tipping|gratuity|service\s+charge)\b"#
        static let percentWord = #"\d[\d.,]{0,30}\s?%|\bper\s?cent\b"#
        static let paidInWord = #"\b(?:deposits?|top[\s-]?ups?|topping\s+up|donations?|contributions?)\b"#
        static let otherAt = payAt + "(?:" + otherWords + #")\b"#
        static let withPaidIn = #"\bwith\s+(?:a|an|the|my|your|our)\s+(?:[\w'-]+\s+)?(?:deposit|top-?up|donation)\b"#
        /// _OTHER_YOU, _HAND_OVER, _HOW_MANY (w2-bridge 1db7162): a deposit asked of "you" or handed over, and how many
        /// tickets, seats, rooms or nights to get.
        static let otherYou = youAt + "(?:" + otherWords + #"|hand)\b"#
        static let handOver = payAt + #"hand\s+(?:over|in)\b"#
        static let howMany = #"\bhow\s+many\s+(?:tickets?|seats?|rooms?|places?|nights?|passes|spots?|tables?|bags?)\s+(?:should"#
            + #"|shall|do|can|could|will|would|must)\s+(?:i|we)\s+(?:get|book|buy|reserve|grab|order|take"#
            + #"|purchase)\b"#

        static let deny: Set<String> = [
            "don't", "dont", "do not", "no", "nope", "no thanks", "cancel", "stop", "not now", "not yet", "not today",
            "skip", "never", "decline", "deny", "keep", "keep it", "keep them", "leave it", "wait", "later", "hold off",
            "do nothing", "nothing",
        ]
        static let denyPrefixes = ["don't ", "dont ", "do not ", "no, "]

        /// The question's own patterns.
        enum Question {
            /// An amount's body (P.amount less its case flag), for the money words below.
            static let amount = String(P.amount.dropFirst(4))
            /// At most four words in the same clause between a verb and its amount, none starting a message or a limit.
            static let between = #"(?:\s+(?!(?:that|saying|says|which|whether|if|than|under|below|over|above|within|up"#
                + #"|around|about)\b)[^\s:;.!?]+){0,4}?\s+"#
            /// An amount a document or a fare list is about; `docAbout`: one only a document is about.
            static let about = #"(?![\d,.]{0,30}(?:\s+[\w'-]+)?\s+(?:details|info|information|quotes?|breakdown|summary"#
                + #"|options?|list|links?|screenshots?|receipts?|invoices?|confirmations?|fares?|prices?)\b)"#
            static let docAbout = #"(?![\d,.]{0,30}(?:\s+[\w'-]+)?\s+(?:details|info|information|quotes?|breakdown|summary"#
                + #"|list|links?|screenshots?|receipts?|invoices?|confirmations?)\b)"#
            /// What a price, total, cost, fare or quote is: sent, it moves no money.
            static let priceOf = ["price", "prices", "total", "cost", "costs", "fare", "fares", "quote", "quotes"]
                .map { "(?<!\($0) of )(?<!\($0), )" }.joined()
            /// Money moved with an amount (the bridge's earlier words, w2-bridge f12ff98).
            static let moneyMove = #"\b(?:transfer|wire|top[ -]?up|tip|charge|venmo|paypal|zelle|revolut)\b"# + between
                + amount + about + #"|\bsend\b"# + between + priceOf + amount + about
            static let chargeMade = #"\b(?:create|make|add|issue|process|run|put\s+through)\s+(?:an?|the|this|that)\s+"#
                + amount + #"[\d,.]{0,30}\s+charges?\b"#
            /// A priced offer taken; picking, choosing or selecting one is the choice a question asks for.
            static let take = #"\b(?:go(?:ing)?\s+ahead|proceed|go\s+(?:for|with)|take(?!\s+a\s+look)|grab|secure"#
                + #"|lock\s+in|upgrade|opt\s+for)\b"# + between + amount
            /// An offer accepted, renewed, rented, joined, signed up for or got with an amount, where an act stands.
            static func pricedAt(_ at: String) -> String {
                at + #"(?:(?:accept|renew|rent|join|sign(?:ing)?[ -]?up)\b"# + between + amount + #"|get\b"# + between
                    + amount + docAbout + ")"
            }
            /// A card brand or a payment wallet named, never a travel visa, a conductor or a voucher code sent on.
            static let brand = #"\b(?:master\s?card|amex|american\s+express|maestro\s+(?:card|debit)|barclaycard|monzo"#
                + #"|revolut|starling\s+(?:bank|card|account)|discover\s+card|apple\s+pay|google\s+pay|gpay"#
                + #"|samsung\s+pay|paypal|klarna|clearpay|afterpay|cash\s*app|venmo|zelle|amazon\s+pay|shop\s+pay"#
                + #"|e-?wallets?|digital\s+wallets?|(?:apple|google|samsung)\s+wallets?|gift\s*cards?(?!\s+codes?\b)"#
                + #"|vouchers?(?!\s+codes?\b)|visa\s+(?:card|debit|credit|ending|electron)|(?:credit|debit)\s+visa"#
                + #"|visa\s*(?:,|/|or|and)\s*(?:cash|cards?|debit|credit)|(?:cash|cards?|debit|credit)\s*(?:,|/|or"#
                + #"|and)\s*visa)\b"#
            /// An option that is a Visa card alone ("Visa", "My Visa", "Visa 4242").
            static let visaOption = #"^(?:(?:my|your|his|her|our|their"#
                + #"|the)\s+)?visa(?:\s+(?:ending\s+(?:in\s+)?)?\d{4})?[.!?]?$"#
            static let visa = #"\bvisa\b"#
            /// _Q_METHODS, _Q_METHOD, _Q_METHOD_OPTION (w2-bridge 1db7162): a choice of how to pay ("Card or cash?", or two
            /// options or more that are each only a way to pay).
            static let methods = #"(?:card|cash|contactless|cheque|debit(?:\s+card)?|credit(?:\s+card)?|bank\s+transfer|apple\s+pay"#
                + #"|google\s+pay|paypal)"#
            static let method = #"(?i)\b"# + methods + #"\s*(?:,|/|\bor\b|\bvs\.?)\s*"# + methods + #"\b"#
            static let methodOption = #"(?i)^(?:(?:by|with|in|use|pay\s+(?:by|with|in))\s+)?"# + methods + #"[.!?]?$"#
            static let cardWord = #"\bcards?\b"#
            /// A tip to leave: tipping someone, leaving or adding one, how much to tip.
            static let tipAct = #"\b(?:(?:leave|add|include|give|pay|put\s+on|put\s+in)\s+(?:a\s+|the\s+|some\s+"#
                + #"|an\s+extra\s+)?(?:tip|gratuity)|tip(?:ping)?\s+(?:the\s+)?(?:driver|drivers|waiter|waitress"#
                + #"|waiters|courier|rider|server|staff|delivery|guide|barber|cabbie|cleaner|him|her|them)"#
                + #"|how\s+much\s+(?:should\s+(?:i|we)\s+|to\s+|do\s+(?:i|we)\s+)?tip)\b"#
            /// A tip named (tips are advice): a priced or a percentage option makes it one to pay.
            static let tip = #"\b(?:tip|tipping|tipped|gratuity|gratuities|service\s+charge)\b"#
            static let percent = #"\d[\d.,]{0,30}\s?%|\bper\s?cent\b"#
            /// A deposit, a top-up, a donation or a contribution named: a priced option makes it one to pay.
            static let paidIn = #"\b(?:deposits?|top[\s-]?ups?|topping\s+up|top\s+(?:\S+\s+){1,3}?up|donations?"#
                + #"|contribut(?:e|es|ing|ion|ions)|chip\s+in|whip-?round)\b"#
            /// An amount in the question's own words where another act stands (w2-bridge e1d7ee2, _q_priced_act); choosing
            /// one is the choice a question asks for, and a document about the amount pays nothing.
            static func pricedAct(_ at: String) -> String {
                at + #"(?!(?:pick|choose|select|go\s+(?:for|with))\b)(?:"# + P.otherWords + #")\b"# + between + amount
                    + docAbout
            }
            /// A booking or a reservation confirmed, completed, made, held or gone ahead with (_q_booking_act).
            static func bookingAct(_ at: String) -> String {
                at + #"(?:confirm|complete|finali[sz]e|finish|submit|place|make|secure|hold|keep|go\s+ahead\s+with"#
                    + #"|proceed\s+with|continue\s+with|go\s+through\s+with)\s+(?:(?:the|my|your|our|this|that|a|an)\s+)?"#
                    + #"(?:[\w'-]+\s+)?(?:bookings?|reservations?)\b(?!\s+(?:confirmation|receipt|invoice|reference"#
                    + #"|number|details|email|e-mail|page|link|history|status|summary|site|website|app|id)s?\b)"#
            }
            /// A verb that buys a seat, a fare or a ticket, where an act stands.
            static func buying(_ at: String) -> String {
                at + #"(?:get|getting|grab|grabbing|take(?!\s+a\s+(?:\w+\s+)?look)|taking|secure|securing|snag"#
                    + #"|snagging|nab|nabbing|bag|bagging|lock\s+in|upgrade|upgrading|purchase|purchasing|buy|buying"#
                    + #"|book|booking|reserve|reserving|order|ordering)\b"#
            }
            /// A seat, a fare, a ticket or a room (not its details, times or rules).
            static let seat = #"\b(?:fares?|tickets?|seats?|rooms?|tables?|flights?|trains?|cabins?|berths?|places?"#
                + #"|spots?|slots?|passes|pass|upgrades?|stays?|tours?|rides?|cars?|sessions?"#
                + #"|class(?:es)?)\b(?!\s+(?:details|info|information|times?|prices?|options?|list|links?|reviews?"#
                + #"|photos?|screenshots?|quotes?|maps?|plans?|layouts?|numbers?|rules|polic(?:y|ies))\b)"#
        }
    }
}

// MARK: - The builders

enum HandsLensCopy {
    /// L1: the fragment rows (`VisualLimits.rowFragment`) and the found lines (`LensBudget.line`), at most two of each.
    static let fragmentWidth = VisualLimits.rowFragment
    static let foundWidth = LensBudget.line
    static let progressRows = 2
    /// L2: the task-line tail (design §5.3 `TaskItem.detail`).
    static let tailLimit = TaskLimits.jobDetailMaxCharacters
    /// L4: the preview's rows on the lens (2 × `LensBudget.line`).
    static let previewRows = 2
    /// L5: the source name on the provenance row.
    static let sourceNameLimit = 20
    /// L7 (crit B6): how long the Stopped card waits for the bridge's halted notice before it says so.
    static let stopAckWaitSeconds: Double = 10
    /// L4: what a confirm card says when its preview or target cannot be shown whole; approval then happens on the phone.
    static let phoneLine = "Read it on your phone"
    /// L4: an OK whose words name a payment (payments are parked): Decline only.
    static let paymentLine = "Payments are off"

    // MARK: Decision cards on the lens (P8a)

    /// The frame-id prefix of a machine decision card (`LensController.presentDecisionCard`): the pinch rule below and
    /// the lens-tap routing (P8c) know the machine's frames by it.
    static let decisionFramePrefix = "h_"
    /// Crits B3 and B14: every button of a machine decision card (a question's choices, Decline and Approve) counts only
    /// 1.0 s after each transmit of the card (DecisionPinchGuard); a machine answer is final, so a question arms like an
    /// OK. The undo card's Cancel is never held back: cancelling is the safe side.
    static let decisionPinchRule = DecisionPinchGuard.Rule(actions: [.approve, .decline, .choiceA, .choiceB],
                                                           framePrefix: decisionFramePrefix, armDelay: 1.0)

    // MARK: L1 progress

    /// L1 (design §1.9, §5.5): the job's work slot. `label` reads "Starting · <label>" until the first step, then the
    /// step, both at most `ProgressCopy.limit` (24) and cut at a word. Until a found line arrives the slot carries at
    /// most 2 fragments of the understood line (at most 28 each); then "So far" heads at most the 2 newest found lines
    /// (at most 26 each). The coordinator shows it for the job's first 10 s and for 8 s after "how's it going?".
    static func progressSlot(_ job: HandsJob, taskId: String, since: Double) -> LensWorkSlot {
        var slot = LensWorkSlot(taskId: taskId, lane: .research, topic: job.label, since: since,
                                label: bannerText(job), taskLabel: ProgressCopy.taskLabel(job.label))
        if job.found.isEmpty {
            slot.partialRows = understoodFragments(job.understood).map { VisualRow(label: $0) }
        } else {
            slot.soFar = foundLines(job.found)
        }
        return slot
    }

    /// "Starting · Flights WAW", then the step; "Working · <label>" when the step has no word that fits.
    static func bannerText(_ job: HandsJob) -> String {
        let label = ProgressCopy.taskLabel(LensText.clean(job.label)) ?? ""
        func line(_ head: String) -> String {
            ProgressCopy.line(head, topic: label, tail: nil, fits: { LensText.visibleLength($0) <= ProgressCopy.limit })
        }
        guard let raw = job.lastStep else { return line("Starting") }
        let step = HandsCardText.guarded(raw).map { fitWords($0, limit: ProgressCopy.limit) } ?? ""
        return step.isEmpty ? line("Working") : step
    }

    /// The understood line (the voice model's own words) in at most 2 fragments of at most 28, in whole words; a
    /// separator never starts or ends a fragment.
    static func understoodFragments(_ understood: String) -> [String] {
        let words = HandsText.stripURLs(LensText.clean(understood)).text.split(whereSeparator: \.isWhitespace).map(String.init)
        var rows: [[String]] = [[]]
        for word in words {
            guard LensText.visibleLength(word) <= fragmentWidth else { break }
            let candidate = (rows[rows.count - 1] + [word]).joined(separator: " ")
            if LensText.visibleLength(candidate) <= fragmentWidth {
                rows[rows.count - 1].append(word)
                continue
            }
            if rows.count == progressRows { break }
            rows.append([word])
        }
        return rows.map { trimSeparators($0).joined(separator: " ") }.filter { !$0.isEmpty }
    }

    /// The 2 newest found lines (newest last), each at most 26; a line whose number would be cut away, or that the
    /// guard refuses, is left out.
    static func foundLines(_ found: [String]) -> [String] {
        found.suffix(progressRows).compactMap { line in
            HandsCardText.guarded(line).flatMap { cutAtWords($0, limit: foundWidth) }
        }
    }

    // MARK: L2 task-line tail

    /// L2 (design §1.9): the job's task-line tail, at most 16 and within the panel line's room after `title`
    /// (`title · tail` within `TaskLimits.lineMaxCharacters`). Priority: needs you > offline (stalled) > cancelling /
    /// stopping > the newest price found ("£84 so far") > the step's site ("Google Flights") > waiting > elapsed ("2m").
    /// nil for a closed job (the board's own words apply) or when nothing fits.
    static func panelTail(_ job: HandsJob, now: Date, title: String? = nil) -> String? {
        guard job.isOpen else { return nil }
        var limit = tailLimit
        if let title { limit = min(limit, TaskLimits.lineMaxCharacters - 3 - LensText.visibleLength(title)) }
        guard limit > 0 else { return nil }
        var candidates: [String] = []
        if job.needsDecision { candidates.append("needs you") }
        switch job.state {
        case .stalled: candidates.append("offline")
        case .cancelling: candidates.append("cancelling")
        case .stopping: candidates.append("stopping")
        default: break
        }
        if let price = newestPrice(job.found) { candidates.append(price + " so far") }
        if let step = job.lastStep.flatMap(HandsCardText.guarded),
           let site = step.components(separatedBy: " \u{00B7} ").first {
            let fitted = fitWords(site, limit: limit)
            if !fitted.isEmpty { candidates.append(fitted) }
        }
        if job.state == .queued || job.waitingForSlot { candidates.append("waiting") }
        if job.state != .queued, let elapsed = TaskCopy.elapsedTail(now.timeIntervalSince(job.startedAt ?? job.createdAt)) {
            candidates.append(elapsed)
        }
        return candidates.first { !$0.isEmpty && LensText.visibleLength($0) <= limit }
    }

    /// The first price (a word with a digit and a currency sign) of the newest found line.
    static func newestPrice(_ found: [String]) -> String? {
        guard let newest = found.last.flatMap(HandsCardText.guarded) else { return nil }
        let word = newest.split(separator: " ").first { word in
            word.contains(where: \.isNumber) && word.contains(where: { currencySigns.contains($0) })
        }
        return word.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ",;:.")) }
    }

    private static let currencySigns: Set<Character> = ["£", "$", "€", "¥", "₹", "₩", "₽", "¢", "₺", "₪", "₫", "฿"]

    // MARK: L3 the machine's question (crit B14)

    /// L3: the machine's question as an app `.answer` card that always keeps its question row. The hero is the
    /// question (5 words or fewer, at most 20), else the header plus "?", else "Your machine asks"; the lines are
    /// "1 · <option 1>" and "2 · <option 2>" (each option at most 20, cut at a word); with 3 or 4 options the meta row
    /// says "Say 3 for the other" or "Say 3 or 4 for the others" (options 3-4 are answered by voice). Rail
    /// [choiceA][choiceB], read "1" and "2". nil (voice or phone instead) for a free-text question (0-1 options, B12), an
    /// option that cannot be cut at a word to 20, an option the guard refuses, or a question that names a payment in its
    /// question, its header or any option (payments are parked: the phone shows it, with no answer).
    static func questionCard(_ question: HandsQuestion) -> HandsCard? {
        guard let options = question.choiceOptions, options.count >= LensChoices.minOptions,
              !HandsPaymentGuard.names(question: question) else { return nil }
        var lines: [String] = []
        for (index, option) in options.prefix(2).enumerated() {
            guard let text = HandsCardText.guarded(option), let shown = cutAtWords(text, limit: LensChoices.optionLimit) else {
                return nil
            }
            lines.append("\(index + 1) \u{00B7} \(shown)")
        }
        var hint: LensProvenance?
        if options.count > 2 {
            hint = LensProvenance(glyph: .iCircle, text: options.count > 3 ? "Say 3 or 4 for the others" : "Say 3 for the other",
                                  isMemoryDisclosure: false)
        }
        return HandsCard(kind: .question, content: .answer(hero: questionPrompt(question), lines: lines, provenance: hint),
                         primary: .choiceA, secondary: .choiceB, visual: nil)
    }

    /// The question row: the question when it is 5 words or fewer and fits the hero line, else the header plus "?",
    /// else "Your machine asks". Never empty.
    static func questionPrompt(_ question: HandsQuestion) -> String {
        if let text = HandsCardText.guarded(question.question).map(LensText.clean), !text.isEmpty,
           text.split(whereSeparator: \.isWhitespace).count <= LensChoices.promptWords,
           LensText.visibleLength(text) <= LensBudget.title {
            return text
        }
        if var header = HandsCardText.guarded(question.header).map(LensText.clean) {
            while let last = header.last, last == ":" || last == "?" || last == "." || last.isWhitespace { header.removeLast() }
            if !header.isEmpty, LensText.visibleLength(header) < LensBudget.title { return header + "?" }
        }
        return "Your machine asks"
    }

    // MARK: L4 OK to send (crits B3, S14, X)

    /// L4: an OK for a send, a post or an allow. Rail [Decline][Approve] always: Decline is focused, Approve needs a
    /// swipe and a pinch (B3). The hero is the bridge's title (at most 20) or the verb's own; line 1 the target with its
    /// disambiguator ("To Sam Patel · gmail.com", crit S14), shown whole or not at all; line 2 the preview in quotes, in
    /// at most 2 rows of 26; the meta row "From your machine · until 09:24", or "New recipient" when a send's recipient
    /// is not in his heard words (the check B3 keeps instead of any focus rule). Approve only when the lens shows
    /// everything about the act (design §1.3: he judges what he sees): a preview that needs more rows, a target that does
    /// not fit, text the guard refuses, recipients the target line doesn't name (the phone lists them), a send or a post
    /// with no preview (nothing of what goes out is shown), or a field the phone had to cut (`cut`) reads "Read it on
    /// your phone" with a Decline-only rail: the approval then happens on the phone. An OK that names a payment reads
    /// "Payments are off", Decline only (HandsPaymentGuard). nil for a delete or a destructive risk (X cut: deletes are
    /// phone-only).
    static func confirmCard(_ confirm: HandsConfirm, heard: [String], clock: HandsLensClock,
                            table: LensWidthTable = .current) -> HandsCard? {
        guard onLens(confirm) else { return nil }
        let target = targetLine(confirm)
        let payment = HandsPaymentGuard.names(confirm)
        var lines: [String] = []
        var whole = target != nil && !confirm.cut && targetNamesRecipients(confirm) && !payment
        if let target { lines.append(target) }
        switch previewLine(confirm.preview) {
        case .empty: if confirm.verb == .send || confirm.verb == .post { whole = false }
        case .line(let text): if whole { lines.append(text) }
        case .phone: whole = false
        }
        if payment {
            lines.append(paymentLine)
        } else if !whole {
            lines.append(phoneLine)
        }
        let time = confirm.expiresAt.map(clock.text)
        let prov: LensProvenance
        if confirm.verb == .send, !recipientHeard(confirm, heard: heard) {
            let candidates = (time.map { ["New recipient \u{00B7} until " + $0] } ?? []) + ["New recipient"]
            prov = metaRow(candidates, glyph: .exclamationCircle, table: table)
        } else {
            var candidates = ["From your machine"]
            if let time {
                candidates = ["From your machine \u{00B7} until " + time, "Your machine \u{00B7} until " + time,
                              "Until " + time, "From your machine"]
            }
            prov = metaRow(candidates, glyph: .iCircle, table: table)
        }
        return HandsCard(kind: .confirm, content: .answer(hero: confirmTitle(confirm), lines: lines, provenance: prov),
                         primary: .decline, secondary: whole ? .approve : nil, visual: nil)
    }

    /// L4b: after Approve on a send or a post, the undo window: "Sending in 10 s" / "Posting in 10 s", the target line,
    /// rail [Cancel] (focused). The coordinator runs the countdown only while this card is up with its Cancel (B2) and
    /// may repaint it with the seconds left. nil for an allow (no undo window), a delete, or `seconds` under 1 (0
    /// approves at once).
    static func undoCard(_ confirm: HandsConfirm, seconds: Int) -> HandsCard? {
        guard seconds >= 1, onLens(confirm) else { return nil }
        let hero: String
        switch confirm.verb {
        case .send: hero = "Sending in \(seconds) s"
        case .post: hero = "Posting in \(seconds) s"
        case .delete, .allow: return nil
        }
        return HandsCard(kind: .undo, content: .answer(hero: hero, lines: targetLine(confirm).map { [$0] } ?? [], provenance: nil),
                         primary: .cancel, secondary: nil, visual: nil)
    }

    /// A send's recipients all appear in his own heard words for this job: any word of 2 or more letters of each name,
    /// as a whole word, ignoring case and accents. With no recipients, the target's name part is checked; with no
    /// name at all, or no heard words, it is a new recipient.
    static func recipientHeard(_ confirm: HandsConfirm, heard: [String]) -> Bool {
        let heardWords = heard.reduce(into: Set<String>()) { $0.formUnion(nameWords($1)) }
        let names = confirm.recipients.isEmpty ? [targetName(confirm.target)] : confirm.recipients
        let named = names.map(nameWords).filter { !$0.isEmpty }
        guard !named.isEmpty else { return false }
        return named.allSatisfy { !$0.isDisjoint(with: heardWords) }
    }

    private static func nameWords(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return Set(folded.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 })
    }

    /// Everyone it goes to is named by its target line: each recipient's words (letters or digits, 2 or more, case and
    /// accents folded) all appear in the target, so "Sam Patel" and "sam.patel@example.com" are named by "Sam Patel ·
    /// example.com". A recipient the card text guard refuses is never named. No recipients: nothing more to show.
    static func targetNamesRecipients(_ confirm: HandsConfirm) -> Bool {
        guard !confirm.recipients.isEmpty else { return true }
        guard let target = HandsCardText.guarded(confirm.target) else { return false }
        let targetWords = handleWords(target)
        return confirm.recipients.allSatisfy { recipient in
            guard let shown = HandsCardText.guarded(recipient) else { return false }
            let words = handleWords(shown)
            return !words.isEmpty && words.isSubset(of: targetWords)
        }
    }

    /// Words of letters or digits, 2 or more, case and accents folded ("sam.patel@example.com": sam, patel, example,
    /// com).
    private static func handleWords(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return Set(folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 2 })
    }

    /// The target before its " · " disambiguator.
    private static func targetName(_ target: String) -> String {
        target.components(separatedBy: " \u{00B7} ").first ?? target
    }

    /// Sends, posts and allows reach the lens; a delete or a destructive risk never does.
    private static func onLens(_ confirm: HandsConfirm) -> Bool {
        confirm.verb != .delete && confirm.risk != .destructive
    }

    /// The bridge's title when it fits the hero line whole, else the verb's own words.
    private static func confirmTitle(_ confirm: HandsConfirm) -> String {
        if let title = HandsCardText.guarded(confirm.title), !title.isEmpty, LensText.visibleLength(title) <= LensBudget.title {
            return title
        }
        switch confirm.verb {
        case .send: return "Send this?"
        case .post: return "Post this publicly?"
        case .delete: return "Delete this?"
        case .allow: return "Allow this?"
        }
    }

    /// "To <target>" (the target alone for an allow), shown whole on one line or not at all: a cut target could hide who
    /// it goes to.
    static func targetLine(_ confirm: HandsConfirm) -> String? {
        guard let target = HandsCardText.guarded(confirm.target), !target.isEmpty else { return nil }
        let line = confirm.verb == .allow ? target : "To " + target
        return LensText.visibleLength(line) <= LensBudget.line ? line : nil
    }

    enum PreviewLine: Equatable, Sendable {
        /// No preview: no line.
        case empty
        /// The quoted preview; the renderer wraps it on at most 2 rows.
        case line(String)
        /// Too long, or refused: "Read it on your phone".
        case phone
    }

    /// The preview verbatim after the guard, in quotes, when it fits 2 rows of 26 in whole words.
    static func previewLine(_ preview: String) -> PreviewLine {
        guard let text = HandsCardText.guarded(preview) else { return .phone }
        guard !text.isEmpty else { return .empty }
        let quoted = "\"" + text + "\""
        guard HandsCardText.wrap(quoted, width: LensBudget.line, rows: previewRows) != nil else { return .phone }
        return .line(quoted)
    }

    // MARK: L5 result

    /// L5 (design §1.1, §1.9): the result. The hero (at most 14) is never cut; the label line is at most 26 (cut at a
    /// word); then up to 2 rows "label · value" (the row label is cut to fit 26, the value never; a row that cannot fit
    /// is left out); the meta row "<source> · 09:14", "<source> · 09:14 · estimate" or "Unconfirmed · 09:14". A
    /// `.fact` card without rows, else `.answer` (v1 shows 2 lines, v2 all 3); visual `.fact`; rail [Done][Sources],
    /// Sources only with a source. nil without a hero (it moved into the summary, or the repair fallback): that result
    /// lives on the phone and in the framed note.
    static func resultCard(_ result: HandsResult, clock: HandsLensClock, table: LensWidthTable = .current) -> HandsCard? {
        guard let hero = HandsCardText.guarded(result.hero).map(LensText.clean), !hero.isEmpty,
              LensText.visibleLength(hero) <= VisualLimits.hero else { return nil }
        let label = HandsCardText.guarded(result.label).flatMap { cutAtWords($0, limit: LensBudget.line) }
        let rows = Array(result.rows.compactMap(rowLine).prefix(2))
        let prov = resultProvenance(result, clock: clock, table: table)
        let content: LensContent
        if rows.isEmpty, let label {
            content = .fact(value: hero, label: label, provenance: prov, image: nil)
        } else {
            content = .answer(hero: hero, lines: (label.map { [$0] } ?? []) + rows, provenance: prov)
        }
        let hasSources = result.sources.contains { $0.url.scheme?.lowercased() == "https" }
        return HandsCard(kind: .result, content: content, primary: .done, secondary: hasSources ? .sources : nil,
                         visual: .fact)
    }

    /// "label · value" within 26: the label cut at a word to make room, the value never cut; nil (the row is left out)
    /// when the value is over 10, the label is empty, or the label cannot be cut without losing a number.
    static func rowLine(_ row: HandsResultRow) -> String? {
        guard let label = HandsCardText.guarded(row.label).map(LensText.clean), !label.isEmpty,
              let value = HandsCardText.guarded(row.value).map(LensText.clean), !value.isEmpty,
              LensText.visibleLength(value) <= VisualLimits.rowValue else { return nil }
        let separator = " \u{00B7} "
        let room = LensBudget.line - LensText.visibleLength(separator) - LensText.visibleLength(value)
        guard let shown = cutAtWords(label, limit: room) else { return nil }
        return shown + separator + value
    }

    /// The result's meta row. The time and " · estimate" are never cut: the source name gives way first, at a word,
    /// so the whole row fits the plate's meta row and the plate never ellipsizes it.
    static func resultProvenance(_ result: HandsResult, clock: HandsLensClock, table: LensWidthTable) -> LensProvenance {
        let time = result.checkedAt.map(clock.text)
        let dot = " \u{00B7} "
        if result.confidence == .unsure {
            return LensProvenance(glyph: .iCircle, text: (["Unconfirmed"] + (time.map { [$0] } ?? [])).joined(separator: dot),
                                  isMemoryDisclosure: false)
        }
        let suffix = (time.map { [$0] } ?? []) + (result.confidence == .estimate ? ["estimate"] : [])
        func row(_ name: String) -> String { ([name].filter { !$0.isEmpty } + suffix).joined(separator: dot) }
        var candidates: [String] = []
        let glyph: LensGlyph
        if let source = result.sources.first, let name = sourceName(source) {
            glyph = .globeWesternHemisphere
            var words = name.split(separator: " ").map(String.init)
            while !words.isEmpty {
                candidates.append(row(words.joined(separator: " ")))
                words = trimSeparators(Array(words.dropLast()))
            }
        } else {
            glyph = .checkmarkCircle
            candidates = [row("Your machine"), row("Machine")]
        }
        candidates.append(row(""))
        let text = candidates.first { !$0.isEmpty && metaFits($0, table: table) } ?? candidates.first ?? ""
        return LensProvenance(glyph: glyph, text: text, isMemoryDisclosure: false)
    }

    /// A source's name: at most 20, cut at a word, else its registrable domain (design §1.1). Never a URL: a name that
    /// holds a URL, a domain or an email ("bit.ly/3xYz") gives way to the site its link really opens.
    static func sourceName(_ source: HandsSource) -> String? {
        if let name = HandsCardText.guarded(source.name).map(LensText.clean), !HandsText.stripURLs(name).removed {
            let fitted = fitWords(name, limit: sourceNameLimit)
            if !fitted.isEmpty { return fitted }
        }
        guard source.url.scheme?.lowercased() == "https", let host = source.url.host else { return nil }
        let domain = LensText.registrableDomain(host)
        return domain.isEmpty || LensText.visibleLength(domain) > sourceNameLimit ? nil : domain
    }

    // MARK: L6 failed

    /// L6 (crit S25): "<label> couldn't finish", else "<label> failed", else "Couldn't finish" (the fact row is at most
    /// 24 with its glyph), with exclamationTriangle: exclamationCircle would get the mic-lost rail. The way out is the
    /// bridge's text (at most 34) or the code's own words; crit S15: a job lost after an approved send reads
    /// "Interrupted · check first". Rail [Retry][Done] (LensCopy's Retry label for LensAction.tryAgain), or [Done] when
    /// the job may not be tried again (any approved act: it may already have happened). nil unless the job failed.
    static func failedCard(_ job: HandsJob) -> HandsCard? {
        guard job.state == .failed else { return nil }
        let label = ProgressCopy.taskLabel(LensText.clean(job.label)) ?? ""
        let facts = label.isEmpty ? [] : [label + " couldn't finish", label + " failed"]
        let fact = facts.first { LensText.visibleLength($0) <= LensBudget.iconLine } ?? "Couldn't finish"
        let content = LensContent.problem(glyph: .exclamationTriangle, fact: fact, wayOut: failureWayOut(job))
        return job.canRetry
            ? HandsCard(kind: .failed, content: content, primary: .tryAgain, secondary: .done, visual: nil)
            : HandsCard(kind: .failed, content: content, primary: .done, secondary: nil, visual: nil)
    }

    /// The bridge's free text is a lens field like any other: no URL, domain or email address reaches the lens (WIRE §2);
    /// with nothing left, the code's own words.
    static func failureWayOut(_ job: HandsJob) -> String {
        if job.interrupted { return "Interrupted \u{00B7} check first" }
        if let raw = job.error?.text, let text = HandsCardText.guarded(raw).map({ HandsText.stripURLs(LensText.clean($0)).text }),
           let shown = cutAtWords(text, limit: LensBudget.meta) {
            return shown
        }
        return failureWords(job.error?.code ?? "error")
    }

    /// The code's own words when the bridge sent none (WIRE §8 `failed` codes, and the phone's own `gone`).
    static func failureWords(_ code: String) -> String {
        switch code {
        case "blocked": return "Site blocked the machine"
        case "timeout": return "Ran out of time"
        case "gateway_down": return "OpenClaw not responding"
        case HandsJobError.lostCode: return "Lost in a machine restart"
        case "refused": return "The machine refused it"
        case "budget": return "Stopped at the cost cap"
        case "machine_offline": return "Your machine was offline"
        case "machine_replaced": return "Machine was replaced"
        case "machine_removed": return "Machine was removed"
        case "expired": return "Job expired"
        case HandsJobError.goneCode: return "No longer on the server"
        default: return "Something went wrong"
        }
    }

    // MARK: L7 stopped (crit B6)

    /// L7: honest about stop everything. "Stopping…" until the bridge's halted notice; then "Stopped" with its count
    /// ("2 jobs stopped"; `stoppedJobs`, the phone's own count, when the notice has none) and "Nothing was sent", or
    /// "N sent before the stop" when the phone's own log holds approved sends or posts among those jobs
    /// (`approvedActs`); "Stop sent" / "Machine not answering" after 10 s without the notice. Rail [Done].
    static func stoppedCard(ack: HandsHaltNotice?, requestedAt: Date, now: Date, stoppedJobs: Int,
                            approvedActs: Int) -> HandsCard {
        let content: LensContent
        if let ack {
            let jobs = max(0, ack.aborted ?? stoppedJobs)
            let first = jobs == 0 ? "Nothing was running" : jobs == 1 ? "1 job stopped" : "\(jobs) jobs stopped"
            let second = approvedActs > 0 ? "\(approvedActs) sent before the stop" : "Nothing was sent"
            content = .answer(hero: "Stopped", lines: [first, second], provenance: nil)
        } else if now.timeIntervalSince(requestedAt) >= stopAckWaitSeconds {
            content = .answer(hero: "Stop sent", lines: ["Machine not answering"], provenance: nil)
        } else {
            content = .answer(hero: "Stopping\u{2026}", lines: [], provenance: nil)
        }
        return HandsCard(kind: .stopped, content: content, primary: .done, secondary: nil, visual: nil)
    }

    // MARK: L8 offline (crit S25)

    /// L8: the machine is offline when a waited-on job starts. "Machine offline" / "Since 09:20 · checking the web"
    /// ("Checking the web instead" with no last-seen time), exclamationTriangle, and an explicit [Done] rail: the
    /// catalogue's rail for a problem card would offer Retry.
    static func offlineCard(machine: HandsMachine?, clock: HandsLensClock) -> HandsCard {
        let wayOut = machine?.lastSeen.map { "Since \(clock.text($0)) \u{00B7} checking the web" } ?? "Checking the web instead"
        return HandsCard(kind: .offline, content: .problem(glyph: .exclamationTriangle, fact: "Machine offline", wayOut: wayOut),
                         primary: .done, secondary: nil, visual: nil)
    }

    // MARK: Fitting

    /// The longest run of whole words of `text` within `limit` (LensText.visibleLength), with no separator left at its
    /// end; "" when the first word does not fit. Never cuts inside a word, so never inside a number.
    static func fitWords(_ text: String, limit: Int) -> String {
        var kept: [String] = []
        var length = 0
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let add = (kept.isEmpty ? 0 : 1) + LensText.visibleLength(word)
            if length + add > limit { break }
            kept.append(word)
            length += add
        }
        return trimSeparators(kept).joined(separator: " ")
    }

    /// `text` cleaned for the lens and within `limit`: whole, or its leading whole words plus "…" (LensText.fit). nil
    /// when it is empty, when no whole word fits, or when a number would be cut away (LensText's rule 3).
    static func cutAtWords(_ text: String, limit: Int) -> String? {
        let clean = LensText.clean(text)
        guard !clean.isEmpty, limit > 0 else { return nil }
        guard LensText.visibleLength(clean) > limit else { return clean }
        guard let first = clean.split(separator: " ").first, LensText.visibleLength(String(first)) + 1 <= limit,
              let fit = LensText.fit(clean, limit: limit), !fit.text.isEmpty else { return nil }
        return fit.text
    }

    /// A meta row with a glyph that the plate draws whole: at most `LensBudget.meta` and within the active width table
    /// (LensPlateLayout fits meta rows the same way).
    static func metaFits(_ text: String, table: LensWidthTable) -> Bool {
        LensText.visibleLength(text) <= LensBudget.meta
            && table.fits(text, .meta, in: LensWidthTable.plateWidth - table.glyph - LensMetrics.gapInline)
    }

    /// The first candidate that fits the meta row, else the last (the shortest).
    private static func metaRow(_ candidates: [String], glyph: LensGlyph, table: LensWidthTable) -> LensProvenance {
        let text = candidates.first { metaFits($0, table: table) } ?? candidates.last ?? ""
        return LensProvenance(glyph: glyph, text: text, isMemoryDisclosure: false)
    }

    /// Drops separator words ("·", "-", ",") from both ends, and a trailing ",", ";" or ":" from the last word.
    static func trimSeparators(_ words: [String]) -> [String] {
        var out = words
        while let first = out.first, separators.contains(first) { out.removeFirst() }
        while let last = out.last {
            if separators.contains(last) {
                out.removeLast()
            } else if let mark = last.last, mark == "," || mark == ";" || mark == ":" {
                out[out.count - 1] = String(last.dropLast())
                if out[out.count - 1].isEmpty { out.removeLast() }
            } else {
                break
            }
        }
        return out
    }

    private static let separators: Set<String> = ["\u{00B7}", "-", "\u{2013}", "\u{2014}", ",", ":", ";", "/", "+", "&", "|"]
}
