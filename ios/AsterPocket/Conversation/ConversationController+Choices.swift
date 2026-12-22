// ConversationController: choice buttons (Build A A21, docs/BUILD_A_PLAN.md D9 and §5 L item 6). Owner: L.
//
// A `choices` card (show_card kind choices) shows options 1 and 2 as the rail buttons `choiceA` /
// `choiceB` (options 3-4 are chosen by voice: the model hears "3" itself). A pinch is fed back to
// the model as the wearer's answer: one framed user-role note, then `response.create` through the
// tool router's create gate (the floor rules: deferred while a response is active or the turn is
// held). The card leaves the lens once picked. Logs `conv_choice` (index, option count, handled),
// never the option text. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    /// The note the model gets for a pinched option (framed like the other app notes).
    static func choiceNote(number: Int, text: String) -> String {
        let clean = String(text.replacingOccurrences(of: "\"", with: "'").prefix(LensChoices.optionLimit * 2))
        return "[Note from the Aster phone app: The wearer picked option \(number): \"\(clean)\". Carry on with that option.]"
    }

    /// The wearer pinched option `index` (0 = choiceA, 1 = choiceB) of the card `frameId`.
    func choicePicked(_ index: Int, frameId: String, source: ActionSource) {
        var data: [String: JSONValue] = ["index": .int(index), "frame_id": .string(frameId), "source": .string(source.rawValue)]
        guard experience.flagChoiceButtons, let lc = lensController, let pick = lc.choicePick(frameId: frameId, index: index) else {
            // The card already left the lens (or the switch is off): never act on what is shown now.
            data["handled"] = false
            data["reason"] = "stale"
            log.log("conv_choice", data: data)
            return
        }
        guard phase == .live, channelOpen else {
            data["handled"] = false
            data["reason"] = "no_channel"
            log.log("conv_choice", data: data)
            return
        }
        tools.inject(Self.choiceNote(number: pick.number, text: pick.text))
        tools.respond(reason: "choice")
        lc.clearCard(id: frameId, reason: "choice_picked")
        data["handled"] = true
        data["number"] = .int(pick.number)
        log.log("conv_choice", data: data)
    }
}
