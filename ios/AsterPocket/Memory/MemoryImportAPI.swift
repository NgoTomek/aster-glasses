// Patch M5 read route on the app's API client (moved out of MemoryImporter.swift by the review fixes, so the importer
// compiles into AsterPocketTests). App-only. SPEC §4.1.

import Foundation

extension AsterAPI {
    static let memoryImportRoute = "/api/device/memory/import"
    /// The route's own total is at most 50 s (SPEC §4.2); the phone allows a little more plus the upload.
    static let memoryImportTimeoutSeconds: TimeInterval = 75

    /// `POST /api/device/memory/import` (SPEC §4.1). One attempt; the importer backs off. A server without the route
    /// (the live M4 backend) answers 403 `device_scope`: its device guard refuses every unknown device path before
    /// routing (review fix; older servers answer 404 `not_found`). A busy one answers 503 `import_busy`.
    func memoryImport(_ body: [String: JSONValue]) async throws -> JSONValue {
        try await sendJSON(route: Self.memoryImportRoute, method: "POST", body: body, device: try currentDevice(),
                           timeout: Self.memoryImportTimeoutSeconds)
    }
}

extension AsterAPIError: ImportReadError {}
