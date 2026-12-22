// Patch M3 review: one DAT permission request at a time. MWDATCore declares
// `PermissionError.requestInProgress`: a second `Wearables.requestPermission(.camera)` while the first is still
// pending throws at once, and GlassesCamera mapped that to `.unknown` ("not answered") while Meta AI was still
// asking. A caller that arrives while a request is pending now JOINS it and gets its answer. The request runs in
// its own task, so cancelling a caller never abandons it. PURE (Foundation only). [HW: the SDK's behaviour on a
// second request is read from its interface, not measured.]

import Foundation

@MainActor
final class SingleFlightRequest<Value: Sendable> {
    private var pending: Task<Value, Never>?
    /// How many callers joined a pending request (Diagnostics / tests).
    private(set) var joined = 0

    init() {}

    /// A request is pending.
    var inFlight: Bool { pending != nil }

    /// Runs `operation` unless one is pending, in which case it waits for that one's value. `joined` true: this
    /// caller did not start a request.
    func run(_ operation: @escaping @MainActor () async -> Value) async -> (value: Value, joined: Bool) {
        if let pending {
            joined += 1
            return (await pending.value, true)
        }
        let task = Task { @MainActor in await operation() }
        pending = task
        let value = await task.value
        if pending == task { pending = nil }
        return (value, false)
    }
}
