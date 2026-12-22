// ConversationController: Build B task board hooks (docs/BUILD_B_PLAN.md §3.2-§3.4). Owner: T.
//
// The board lives in the ToolRouter (`tools.board`) and is published as `tasks` through
// `toolRouterTasksChanged` (ConversationController+ToolDelegate). These are the wearer's actions on it:
// the lens `Open` on the Activity panel rail (called by Controls for `.open`) and the phone Now list's
// per-row Cancel / Open / Try again. Nothing here speaks: an opened result goes on the lens as its card.

import Foundation

extension ConversationController {
    /// Lens `Open` on the Activity panel rail: the newest done, unopened task's result card goes up (the
    /// same app card the delivery sends) and the task is marked opened (TASKS spec §2.3).
    func openNewestTask(frameId: String, source: ActionSource) {
        let opened = tools.openNewestTask()
        log.log("task_open_lens", data: ["frame_id": .string(frameId), "source": .string(source.rawValue), "opened": .bool(opened)])
    }

    /// Phone Now row: Cancel a running quick check / longer look (a look stops through its own Cancel).
    func cancelTask(id: String) {
        if tools.cancelTask(id: id, source: "phone") { return }
        if let item = tools.board.task(id: id), item.kind == .look, item.isRunning { cancelLook(source: "phone") }
    }

    /// Phone Now row: Open a done task (its card on the lens).
    func openTask(id: String) {
        tools.openTask(id: id, source: "phone")
    }

    /// Phone Now row: Try again on a retryable failure (the model is asked to search again). Wave 2 cloud bridge (P8c):
    /// on a machine job it runs the same request as a new job, with or without a live conversation. Cancel and Open
    /// reach a job through the router's hooks (cancelTask, openTask).
    func retryTask(id: String) {
        if tools.hands?.ownsBoardItem(id) == true {
            tools.retryTask(id: id)
            return
        }
        guard phase == .live, channelOpen else { return }
        tools.retryTask(id: id)
    }
}
