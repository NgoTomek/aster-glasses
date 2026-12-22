// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.2; crits B8, B9, B10; wave-2 build plan step P8b): the machine
// tools' bodies in the router. No stored properties (an extension cannot have them): the job queue and the jobs live in
// HandsCoordinator, and ToolRouter.swift keeps the few internal wrappers its private state needs.
// - do_task and stop_everything answer at once (B9); task_reply may hold its output for his words, never for the network.
// - B8 (the Rule of Two in code): do_task and task_reply in a response the phone made for a machine delivery, a hands line
//   or a web result, or in a side-talk turn, are refused (HandsOriginGuard). The response's DeliveryBook entry is read
//   when its batch begins (`carried`), because resultResponseDone drops it before the batch's calls run; a create that
//   merged a job delivery into a "tools" create keeps the latest reason, and the entry still names the `.job` delivery.
// - B10: an unsure web result's note that offered the machine (auto-live on, the result unsure) lets do_task through.
// Without a coordinator (the machine off or not wired) the tools answer "unavailable"; with `flagHands` off the server
// never pins them.

import Foundation

extension ToolRouter {
    /// do_task (B9): the output is decided now; the create POST runs in the background.
    func handsDoTask(_ call: RealtimeFunctionCall, carried: [ResultDelivery], responseHadAudio: Bool) -> HandsToolAnswer {
        guard let hands else {
            return HandsToolAnswer(output: HandsToolOutput.refused(.unavailable, kind: nil), needsAnswer: true)
        }
        return hands.doTask(call, refusal: handsRefusal(.doTask, call: call, carried: carried, host: hands),
                            responseHadAudio: responseHadAudio)
    }

    /// task_reply (B8): his answer to the machine's question, or a steer.
    func handsTaskReply(_ call: RealtimeFunctionCall, carried: [ResultDelivery]) async -> HandsToolAnswer {
        guard let hands else {
            return HandsToolAnswer(output: HandsTaskReplyRefusal.notAJob.output, needsAnswer: true)
        }
        return await hands.taskReply(call, refusal: handsRefusal(.taskReply, call: call, carried: carried, host: hands),
                                     origin: origins.origin(of: call.responseId))
    }

    /// stop_everything: never refused (stopping is the safe side). The model says nothing more; the phone says its line.
    func handsStopEverything(_ call: RealtimeFunctionCall) -> HandsToolAnswer {
        guard let hands else { return HandsToolAnswer(output: HandsToolOutput.stopped(jobs: 0), needsAnswer: false) }
        return hands.stopEverything(source: .voiceTool)
    }

    /// B8 for the response a machine tool came in. `carried`: the deliveries its create carried (read at batch start).
    func handsRefusal(_ tool: HandsOriginGuard.Tool, call: RealtimeFunctionCall, carried: [ResultDelivery],
                      host: HandsToolHost) -> HandsOriginGuard.Refusal? {
        let web = carried.filter { $0.kind == .quick || $0.kind == .research }
        let unsureWeb = web.contains { delivery in
            if case .answer(_, let result)? = taskResults.get(delivery.callId, now: now) { return result.unsure }
            return false
        }
        return HandsOriginGuard.refusal(tool, origin: origins.origin(of: call.responseId),
                                        carriesJobDelivery: carried.contains { $0.kind == .job },
                                        carriesWebResult: !web.isEmpty, machineEscalation: unsureWeb && host.autoLiveActive,
                                        sideTalkTurn: host.isSideTalkResponse(call.responseId))
    }
}
