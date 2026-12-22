// Memory v2 client routes (MEMORY_SPEC §3.3-§3.5, §12; wire contract: docs/memory/BUILD_PLAN.md §3.4).
// Signatures: coordinator (frozen). Bodies and parsing: M1. Server side: M3 (backend/server.py).
//
// - Every body is ciphertext or ids: the server never receives note text, kind, subject or keys.
// - Routes are POST/GET only (the stdlib server routes no PUT/DELETE; deliberate deviation from
//   the spec's PUT/DELETE table, BUILD_PLAN §3.4).
// - One attempt per call, never retried here (the vault's sync queue retries, never on the turn path).
// - A 404 `not_found` from a server without the route (00009 and older) is reported as
//   `AsterAPIError.code == "not_found"`; the vault treats it as "backup not available yet".
// Nothing here is deployed or hardware-verified.

import Foundation

// Wire types (MemoryBackupDoc, MemoryBackupPage, MemoryBackupPutResult) live in Shared/MemoryTypes.swift
// so the pure vault can use them.

extension AsterAPI {
    static let memoryItemsRoute = "/api/device/memory/items"
    static let memoryPutRoute = "/api/device/memory/put"
    static let memoryDeleteRoute = "/api/device/memory/delete"
    static let memoryWipeRoute = "/api/device/memory/wipe"
    static let migrateOutRoute = "/api/device/assistant/migrate-out"
    static let clipsRoute = "/api/device/clips"
    static let clipsDeleteRoute = "/api/device/clips/delete"

    /// `GET /api/device/memory/items?since=<RFC3339>&cursor=<opaque>`: up to 200 docs per page.
    /// Errors: 404 `memory_backup_off` (no collection yet), 404 `not_found` (old server).
    func memoryBackupPage(since: Date?, cursor: String?) async throws -> MemoryBackupPage {
        var query: [String] = []
        if let since { query.append("since=" + Self.rfc3339(since)) }
        if let cursor, let escaped = cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("cursor=" + escaped)
        }
        let route = Self.memoryItemsRoute + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        let json = try await sendJSON(route: route, method: "GET", body: nil, device: try currentDevice(), timeout: 15)
        guard let rows = json["items"]?.arrayValue, rows.count <= 200 else { throw AsterAPIError.invalidResponse }
        let items: [MemoryBackupDoc] = try rows.map { row in
            guard let doc = row["doc"]?.stringValue else { throw AsterAPIError.invalidResponse }
            return MemoryBackupDoc(doc: doc, blob: row["blob"]?.stringValue, version: row["v"]?.intValue,
                                   updatedAt: row["updatedAt"]?.stringValue.flatMap(Self.parseRFC3339),
                                   deletedAt: row["deletedAt"]?.stringValue.flatMap(Self.parseRFC3339))
        }
        return MemoryBackupPage(items: items, next: json["next"]?.stringValue,
                                wipedAt: json["wipedAt"]?.stringValue.flatMap(Self.parseRFC3339),
                                migratedAt: json["migratedAt"]?.stringValue.flatMap(Self.parseRFC3339))
    }

    /// `POST /api/device/memory/put {doc, blob, v[, ifVersion]}` -> `{doc, v, updatedAt}`.
    /// Errors: 409 `stale_version`, 413 `blob_too_large` (> 8 KB), 409 `memory_full` (> 2,500 docs).
    func memoryBackupPut(doc: String, blob: String, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult {
        var body: [String: JSONValue] = ["doc": .string(doc), "blob": .string(blob), "v": .int(version)]
        if let ifVersion { body["ifVersion"] = .int(ifVersion) }
        let json = try await sendJSON(route: Self.memoryPutRoute, method: "POST", body: body, device: try currentDevice(), timeout: 15)
        guard let saved = json["doc"]?.stringValue, let v = json["v"]?.intValue else { throw AsterAPIError.invalidResponse }
        return MemoryBackupPutResult(doc: saved, version: v, updatedAt: json["updatedAt"]?.stringValue.flatMap(Self.parseRFC3339))
    }

    /// `POST /api/device/memory/delete {doc}` -> `{doc, deletedAt}` (writes a tombstone).
    func memoryBackupDelete(doc: String) async throws {
        _ = try await sendJSON(route: Self.memoryDeleteRoute, method: "POST", body: ["doc": .string(doc)],
                               device: try currentDevice(), timeout: 15)
    }

    /// `POST /api/device/memory/wipe {confirm:"wipe"}` -> `{wipedAt}` (deletes every doc first).
    func memoryBackupWipe() async throws -> Date? {
        let json = try await sendJSON(route: Self.memoryWipeRoute, method: "POST", body: ["confirm": "wipe"],
                                      device: try currentDevice(), timeout: 20)
        return json["wipedAt"]?.stringValue.flatMap(Self.parseRFC3339)
    }

    /// `POST /api/device/memory/wipe {confirm:"backup_off"}` -> `{backup:false}`: the wearer turned the
    /// backup off. Deletes items and tombstones only; the saved-answers shelf stays, no `wipedAt`.
    func memoryBackupOff() async throws {
        _ = try await sendJSON(route: Self.memoryWipeRoute, method: "POST", body: ["confirm": "backup_off"],
                               device: try currentDevice(), timeout: 20)
    }

    /// `POST /api/device/assistant/migrate-out {noteIds}` -> `{memoryMoved:true}` in ONE server
    /// transaction (delete exactly these notes, clear deletedNote and saveReceipts, set
    /// memoryMoved). 409 `notes_changed` when the server's note set differs: re-import and retry.
    func migrateOut(noteIds: [String]) async throws {
        let json = try await sendJSON(route: Self.migrateOutRoute, method: "POST",
                                      body: ["noteIds": .array(noteIds.map { .string($0) })],
                                      device: try currentDevice(), timeout: 20)
        guard json["memoryMoved"]?.boolValue == true else { throw AsterAPIError.invalidResponse }
    }

    /// `GET /api/device/clips` -> `{clips:[{id,title,text,savedAt}], limit}` (D9 shelf, plaintext
    /// on Aster's server, cap 50).
    func clips() async throws -> (items: [ClipItem], limit: Int) {
        let json = try await sendJSON(route: Self.clipsRoute, method: "GET", body: nil, device: try currentDevice(), timeout: 12)
        guard let rows = json["clips"]?.arrayValue, rows.count <= MemoryLimits.clips else { throw AsterAPIError.invalidResponse }
        let items: [ClipItem] = try rows.map { row in
            guard let id = row["id"]?.stringValue, let title = row["title"]?.stringValue, let text = row["text"]?.stringValue
            else { throw AsterAPIError.invalidResponse }
            return ClipItem(id: id, title: title, text: text, savedAt: Self.epochDate(row["savedAt"]))
        }
        return (items, json["limit"]?.intValue ?? MemoryLimits.clips)
    }

    /// `POST /api/device/clips/delete {id}` -> `{clips:[…]}`.
    func deleteClip(id: String) async throws {
        _ = try await sendJSON(route: Self.clipsDeleteRoute, method: "POST", body: ["id": .string(id)],
                               device: try currentDevice(), timeout: 15)
    }

    // MARK: Patch A2 automatic memory (PATCH_A2_PLAN §2 M2; backend/VOICE_ROUTE.md §16)
    // (`ServerMemoryExtractor` below adapts this route for `MemoryAutoLearner`.)

    static let memoryExtractRoute = "/api/device/memory/extract"
    /// Server budget 20 s upstream; the phone allows a little more. Never on the turn path.
    static let memoryExtractTimeoutSeconds: TimeInterval = 28

    /// `POST /api/device/memory/extract {lines[{id,speaker,text}], timezone, at, notes[]}` ->
    /// `{items[{text,kind,person,when,line_ids,replaces_text}], day_summary, dropped}`. The lines are
    /// already masked (MG2). One attempt; the learner backs off and retries. A server without the route
    /// answers 404 `not_found` (the learner then uses the on-device extractor when it can).
    func memoryExtract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult {
        let body: [String: JSONValue] = [
            "lines": .array(request.lines.map { ["id": .string($0.id), "speaker": .string($0.speaker), "text": .string($0.text)] }),
            "timezone": .string(request.timezone), "at": .string(request.at),
            "notes": .array(request.notes.map { .string($0) }),
        ]
        let json = try await sendJSON(route: Self.memoryExtractRoute, method: "POST", body: body, device: try currentDevice(),
                                      timeout: Self.memoryExtractTimeoutSeconds)
        return try Self.parseMemoryExtract(json)
    }

    /// Strict parse of the extract answer (bounded; unknown kinds are left for the guards to drop).
    static func parseMemoryExtract(_ json: JSONValue) throws -> MemoryExtractResult {
        guard let rows = json["items"]?.arrayValue, rows.count <= 24 else { throw AsterAPIError.invalidResponse }
        let items: [MemoryExtractItem] = try rows.map { row in
            guard let text = row["text"]?.stringValue, text.count <= 400, let kind = row["kind"]?.stringValue,
                  let ids = row["line_ids"]?.arrayValue else { throw AsterAPIError.invalidResponse }
            return MemoryExtractItem(text: text, kind: kind, person: row["person"]?.stringValue, when: row["when"]?.stringValue,
                                     lineIds: ids.compactMap(\.stringValue).prefix(40).map { $0 },
                                     replacesText: row["replaces_text"]?.stringValue)
        }
        let summary = json["day_summary"]?.stringValue ?? ""
        return MemoryExtractResult(items: items, daySummary: String(summary.prefix(400)))
    }

    /// Server times in the relay are epoch seconds (`savedAt`); null stays nil (no invented dates).
    static func epochDate(_ value: JSONValue?) -> Date? {
        switch value {
        case .int(let v)?: return Date(timeIntervalSince1970: Double(v))
        case .double(let v)?: return Date(timeIntervalSince1970: v)
        default: return nil
        }
    }

    static func rfc3339(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func parseRFC3339(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }
}

/// aster-api's extraction route (the default extractor, D-X1-1). Errors become codes only.
struct ServerMemoryExtractor: MemoryExtracting {
    let api: AsterAPI
    func extract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult {
        do {
            return try await api.memoryExtract(request)
        } catch let error as AsterAPIError {
            throw MemoryExtractFailure(code: error.code)
        }
    }
}
