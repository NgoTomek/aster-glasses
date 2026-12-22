// Minimal OpenAI Realtime (GA) event model for the "oai-events" data channel.
// Owner: G2.
//
// Contract (INTERFACES.md "Realtime"):
// - `RealtimeServerEvent.decode(_:)` never throws: unknown or malformed events
//   become `.other(type:raw:)` so the probe still logs them.
// - `RealtimeClientEvent.encoded()` produces the exact JSON sent on the data
//   channel. Event names follow https://developers.openai.com/api/docs/guides/realtime-conversations
//   and realtime-vad. WebRTC-only events (`output_audio_buffer.*`) are decoded
//   when present; their presence on this transport is not hardware-verified.

import Foundation

/// A function call from the model (a `function_call` item in `response.done`,
/// or `response.function_call_arguments.done`, which is logged but not dispatched).
struct RealtimeFunctionCall: Sendable, Equatable {
    let callId: String
    let name: String
    /// Raw JSON arguments string as sent by the model (validate before use).
    let arguments: String
    let itemId: String?
    let responseId: String?
    /// The output item's own `status` ("completed", "incomplete", ...); nil when absent.
    var itemStatus: String? = nil

    /// True when the item may be executed: status "completed" or absent.
    var isComplete: Bool { itemStatus == nil || itemStatus == "completed" }
}

/// Server -> client events the app reacts to. Everything else is `.other`.
enum RealtimeServerEvent: Sendable, Equatable {
    /// `tools`: the pinned tool NAMES of the session (Build A A16 `conv_session.tools[]`; names only).
    /// `toolDefinitions` (Patch M2 review): the full definitions, recorded into `SessionToolCatalog` by the client
    /// only for the call they belong to (never from a standby's or a retired call's events).
    case sessionCreated(sessionId: String?, model: String?, tools: [String] = [], toolDefinitions: [JSONValue] = [])
    /// s1025 r2: `toolDefinitions`, the session's tools as the echo lists them (nil when it has no `tools` key). 25 Oct
    /// (89ce5b9e): session.created came back as a stub with no tools while session.updated listed all of them, so the
    /// client adds them to the call's `SessionToolCatalog` (it never removes one: see `SessionToolCatalog.merged`).
    case sessionUpdated(toolDefinitions: [JSONValue]? = nil)
    case speechStarted(itemId: String?, audioStartMs: Int?)
    case speechStopped(itemId: String?, audioEndMs: Int?)
    case inputTranscriptCompleted(itemId: String?, transcript: String)
    /// W2 fast answers FA0-2: `conversation.item.input_audio_transcription.delta`, for timing only (D4: nothing fires on a
    /// delta; fast_turn logs how long the first one leads the completion). The boot log drops `*.delta` server events.
    case inputTranscriptDelta(itemId: String?, delta: String)
    /// `metadata` (r2): `response.metadata` string values; a phone line's create is tagged `aster_line` (ScriptedLine).
    case responseCreated(responseId: String?, metadata: [String: String] = [:])
    /// `status` is e.g. "completed", "cancelled", "incomplete", "failed".
    /// `inputTokens` / `cachedTokens`: `response.usage.input_tokens` and
    /// `usage.input_token_details.cached_tokens`, logged (counts only) for MEMORY_SPEC measurement M1
    /// (does a context `session.update` bust the prompt cache?). nil when the event has no usage.
    /// `reason`: `response.status_details.reason` (e.g. "max_output_tokens", "turn_detected",
    /// "client_cancelled"; Build A A3 / A16). A code, never text.
    case responseDone(responseId: String?, status: String?, functionCalls: [RealtimeFunctionCall],
                      inputTokens: Int? = nil, cachedTokens: Int? = nil, reason: String? = nil)
    case functionCallArgumentsDone(RealtimeFunctionCall)
    case outputTranscriptDelta(responseId: String?, delta: String)
    case outputTranscriptDone(responseId: String?, transcript: String)
    /// Text-only replies (quiet mode, `output_modalities: ["text"]`; docs/DISCRETION_SPEC.md §1):
    /// `response.output_text.delta` / `.done`. Never audio evidence.
    case outputTextDelta(responseId: String?, delta: String)
    case outputTextDone(responseId: String?, text: String)
    /// WebRTC: the server started playing response audio on the remote track.
    case outputAudioBufferStarted(responseId: String?)
    case outputAudioBufferStopped(responseId: String?)
    case outputAudioBufferCleared(responseId: String?)
    /// `conversation.item.added` (GA; `conversation.item.created` on older shapes): the server
    /// accepted an item. Used as the image item's acknowledgement (vision spec §10.2).
    case conversationItemAdded(itemId: String?)
    case conversationItemDeleted(itemId: String?)
    case error(code: String?, message: String, eventId: String?)
    case other(type: String, raw: JSONValue)

    /// Wire `type` of this event (for logging).
    var type: String {
        switch self {
        case .sessionCreated: return "session.created"
        case .sessionUpdated: return "session.updated"
        case .speechStarted: return "input_audio_buffer.speech_started"
        case .speechStopped: return "input_audio_buffer.speech_stopped"
        case .inputTranscriptCompleted: return "conversation.item.input_audio_transcription.completed"
        case .inputTranscriptDelta: return "conversation.item.input_audio_transcription.delta"
        case .responseCreated: return "response.created"
        case .responseDone: return "response.done"
        case .functionCallArgumentsDone: return "response.function_call_arguments.done"
        case .outputTranscriptDelta: return "response.output_audio_transcript.delta"
        case .outputTranscriptDone: return "response.output_audio_transcript.done"
        case .outputTextDelta: return "response.output_text.delta"
        case .outputTextDone: return "response.output_text.done"
        case .outputAudioBufferStarted: return "output_audio_buffer.started"
        case .outputAudioBufferStopped: return "output_audio_buffer.stopped"
        case .outputAudioBufferCleared: return "output_audio_buffer.cleared"
        case .conversationItemAdded: return "conversation.item.added"
        case .conversationItemDeleted: return "conversation.item.deleted"
        case .error: return "error"
        case .other(let type, _): return type
        }
    }

    /// Decodes one data-channel message. Never throws.
    static func decode(_ data: Data) -> RealtimeServerEvent {
        guard let json = JSONValue.decode(data), let type = json["type"]?.stringValue else {
            return .other(type: "unparseable", raw: .string(String(decoding: data.prefix(512), as: UTF8.self)))
        }
        let responseId = json["response_id"]?.stringValue
        switch type {
        case "session.created":
            // Patch M2 C7: the full tool definitions travel with the event; RealtimeClient records them per call
            // (Patch M2 review: decode runs for every peer, including a standby, so it records nothing itself).
            let definitions = json["session"]?["tools"]?.arrayValue ?? []
            let tools = definitions.compactMap { $0["name"]?.stringValue }
            return .sessionCreated(sessionId: json["session"]?["id"]?.stringValue, model: json["session"]?["model"]?.stringValue,
                                   tools: tools, toolDefinitions: definitions)
        case "session.updated":
            // s1025 r2: the tools travel too; RealtimeClient adds them to the call's catalog (decode records nothing).
            return .sessionUpdated(toolDefinitions: json["session"]?["tools"]?.arrayValue)
        case "input_audio_buffer.speech_started":
            return .speechStarted(itemId: json["item_id"]?.stringValue, audioStartMs: json["audio_start_ms"]?.intValue)
        case "input_audio_buffer.speech_stopped":
            return .speechStopped(itemId: json["item_id"]?.stringValue, audioEndMs: json["audio_end_ms"]?.intValue)
        case "conversation.item.input_audio_transcription.completed":
            return .inputTranscriptCompleted(itemId: json["item_id"]?.stringValue,
                                             transcript: json["transcript"]?.stringValue ?? "")
        case "conversation.item.input_audio_transcription.delta":
            return .inputTranscriptDelta(itemId: json["item_id"]?.stringValue, delta: json["delta"]?.stringValue ?? "")
        case "response.created":
            var metadata: [String: String] = [:]
            for (key, value) in json["response"]?["metadata"]?.objectValue ?? [:] {
                if let text = value.stringValue { metadata[key] = text }
            }
            return .responseCreated(responseId: json["response"]?["id"]?.stringValue, metadata: metadata)
        case "response.done":
            let response = json["response"]
            let calls: [RealtimeFunctionCall] = (response?["output"]?.arrayValue ?? []).compactMap { item in
                guard item["type"]?.stringValue == "function_call",
                      let callId = item["call_id"]?.stringValue,
                      let name = item["name"]?.stringValue else { return nil }
                // Every function_call item is kept with its item status; the
                // controller executes only complete items of a completed response.
                return RealtimeFunctionCall(callId: callId, name: name,
                                            arguments: item["arguments"]?.stringValue ?? "{}",
                                            itemId: item["id"]?.stringValue,
                                            responseId: response?["id"]?.stringValue,
                                            itemStatus: item["status"]?.stringValue)
            }
            let usage = response?["usage"]
            return .responseDone(responseId: response?["id"]?.stringValue,
                                 status: response?["status"]?.stringValue, functionCalls: calls,
                                 inputTokens: usage?["input_tokens"]?.intValue,
                                 cachedTokens: usage?["input_token_details"]?["cached_tokens"]?.intValue,
                                 reason: response?["status_details"]?["reason"]?.stringValue)
        case "response.function_call_arguments.done":
            // `name` may be absent on this event (older shapes); the same call also
            // arrives complete inside `response.done`, which is the only place the
            // app dispatches calls from. This event is decoded for logging only.
            guard let callId = json["call_id"]?.stringValue else { return .other(type: type, raw: json) }
            return .functionCallArgumentsDone(RealtimeFunctionCall(
                callId: callId, name: json["name"]?.stringValue ?? "",
                arguments: json["arguments"]?.stringValue ?? "{}",
                itemId: json["item_id"]?.stringValue, responseId: responseId))
        case "response.output_audio_transcript.delta":
            return .outputTranscriptDelta(responseId: responseId, delta: json["delta"]?.stringValue ?? "")
        case "response.output_audio_transcript.done":
            return .outputTranscriptDone(responseId: responseId, transcript: json["transcript"]?.stringValue ?? "")
        case "response.output_text.delta":
            return .outputTextDelta(responseId: responseId, delta: json["delta"]?.stringValue ?? "")
        case "response.output_text.done":
            return .outputTextDone(responseId: responseId, text: json["text"]?.stringValue ?? "")
        case "output_audio_buffer.started":
            return .outputAudioBufferStarted(responseId: responseId)
        case "output_audio_buffer.stopped":
            return .outputAudioBufferStopped(responseId: responseId)
        case "output_audio_buffer.cleared":
            return .outputAudioBufferCleared(responseId: responseId)
        case "conversation.item.added", "conversation.item.created":
            return .conversationItemAdded(itemId: json["item"]?["id"]?.stringValue)
        case "conversation.item.deleted":
            return .conversationItemDeleted(itemId: json["item_id"]?.stringValue)
        case "error":
            return .error(code: json["error"]?["code"]?.stringValue,
                          message: json["error"]?["message"]?.stringValue ?? "unknown error",
                          eventId: json["error"]?["event_id"]?.stringValue)
        default:
            // Includes "response.cancelled" (named in the realtime-conversations
            // guide); the GA shape reports cancellation as `response.done` with
            // status "cancelled", which is decoded above.
            return .other(type: type, raw: json)
        }
    }

    /// Compact, content-free fields for ProbeLog (`rt_server`): ids, statuses
    /// and text LENGTHS only, never transcript or argument text.
    var logFields: [String: JSONValue] {
        func opt(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        switch self {
        case .sessionCreated(let sessionId, let model, let tools, _):
            return ["session_id": opt(sessionId), "model": opt(model), "tools": .array(tools.map { .string($0) })]
        case .sessionUpdated(let tools): return tools.map { ["tools": .int($0.count)] } ?? [:]   // a count, never the list
        case .speechStarted(let itemId, let ms): return ["item_id": opt(itemId), "audio_start_ms": ms.map(JSONValue.int) ?? .null]
        case .speechStopped(let itemId, let ms): return ["item_id": opt(itemId), "audio_end_ms": ms.map(JSONValue.int) ?? .null]
        case .inputTranscriptCompleted(let itemId, let text): return ["item_id": opt(itemId), "len": .int(text.count)]
        case .inputTranscriptDelta(let itemId, let delta): return ["item_id": opt(itemId), "len": .int(delta.count)]
        case .responseCreated(let id, let metadata):
            // r2: whether the server echoes a phone line's tag (an id, never text).
            var fields: [String: JSONValue] = ["response_id": opt(id)]
            if let line = metadata["aster_line"] { fields["aster_line"] = .string(line) }
            return fields
        case .responseDone(let id, let status, let calls, let input, let cached, let reason):
            var fields: [String: JSONValue] = ["response_id": opt(id), "status": opt(status), "function_calls": .int(calls.count)]
            if let reason { fields["reason"] = .string(String(reason.prefix(40))) }
            if let input { fields["input_tokens"] = .int(input) }
            if let cached { fields["cached_tokens"] = .int(cached) }
            return fields
        case .functionCallArgumentsDone(let call):
            return ["call_id": .string(call.callId), "name": .string(call.name), "args_len": .int(call.arguments.count)]
        case .outputTranscriptDelta(let id, let delta): return ["response_id": opt(id), "len": .int(delta.count)]
        case .outputTranscriptDone(let id, let text): return ["response_id": opt(id), "len": .int(text.count)]
        case .outputTextDelta(let id, let delta): return ["response_id": opt(id), "len": .int(delta.count)]
        case .outputTextDone(let id, let text): return ["response_id": opt(id), "len": .int(text.count)]
        case .outputAudioBufferStarted(let id), .outputAudioBufferStopped(let id), .outputAudioBufferCleared(let id):
            return ["response_id": opt(id)]
        case .conversationItemAdded(let id), .conversationItemDeleted(let id):
            return ["item_id": opt(id)]
        case .error(let code, let message, let eventId):
            return ["code": opt(code), "message": .string(String(message.prefix(300))), "event_id": opt(eventId)]
        case .other: return [:]
        }
    }
}

/// Client -> server events. `encoded()` is what goes on the data channel.
enum RealtimeClientEvent: Sendable, Equatable {
    /// `session.update` with `session.type = "realtime"` plus the given fields merged in.
    case sessionUpdate(session: [String: JSONValue])
    /// `conversation.item.create` with a user message containing one `input_text` part (C2, injected research).
    case userText(String)
    /// `conversation.item.create` with a system message containing one `input_text` part.
    case systemText(String)
    /// `conversation.item.create` `{type:"function_call_output", call_id, output}`.
    case functionCallOutput(callId: String, output: String)
    /// `response.create`, optionally with per-response instructions.
    case responseCreate(instructions: String?)
    /// r2: `response.create` with a whole `response` object (a phone line: `input: []`, `tool_choice`, `metadata`;
    /// built by `ScriptedLine.responseBody`, or by `ScriptedLine.minimalContextBody` in a call whose server refused no
    /// context: the line's words as the whole input).
    case responseCreateBody([String: JSONValue])
    /// `response.cancel` (optionally for a specific response id).
    case responseCancel(responseId: String?)
    /// WebRTC-only: drop unplayed output audio (also truncates the conversation item).
    case outputAudioBufferClear
    case inputAudioBufferClear
    case inputAudioBufferCommit
    /// `conversation.item.create` with a client item id: a user message with one `input_text`
    /// part and one `input_image` part (base64 JPEG data URL, detail high). Vision spec §10.2.
    case imageItem(itemId: String, text: String, jpegDataURL: String)
    /// `conversation.item.delete {item_id}` (the image leaves the conversation, §9.4).
    case itemDelete(itemId: String)
    /// s1023 history: `conversation.item.create` of a user message with a client item id and one `input_text` part
    /// (RECENT CONVERSATION: a later delete or forget removes it with `itemDelete`). Review fix: `previousItemId` is sent
    /// as `previous_item_id`, so a rebuilt item goes right behind the one it replaces (without it the server appends it
    /// after every live turn).
    case userTextItem(itemId: String, text: String, previousItemId: String? = nil)

    var type: String {
        switch self {
        case .sessionUpdate: return "session.update"
        case .userText, .systemText, .functionCallOutput, .imageItem, .userTextItem: return "conversation.item.create"
        case .itemDelete: return "conversation.item.delete"
        case .responseCreate, .responseCreateBody: return "response.create"
        case .responseCancel: return "response.cancel"
        case .outputAudioBufferClear: return "output_audio_buffer.clear"
        case .inputAudioBufferClear: return "input_audio_buffer.clear"
        case .inputAudioBufferCommit: return "input_audio_buffer.commit"
        }
    }

    /// Pause/resume helper: `session.update` that re-sends the preset's
    func asJSON(eventId: String? = nil) -> JSONValue {
        var object: [String: JSONValue] = ["type": .string(type)]
        if let eventId { object["event_id"] = .string(eventId) }
        switch self {
        case .sessionUpdate(let session):
            var merged = session
            merged["type"] = "realtime"
            object["session"] = .object(merged)
        case .userText(let text):
            object["item"] = ["type": "message", "role": "user", "content": [["type": "input_text", "text": .string(text)]]]
        case .systemText(let text):
            object["item"] = ["type": "message", "role": "system", "content": [["type": "input_text", "text": .string(text)]]]
        case .functionCallOutput(let callId, let output):
            object["item"] = ["type": "function_call_output", "call_id": .string(callId), "output": .string(output)]
        case .responseCreate(let instructions):
            if let instructions { object["response"] = ["instructions": .string(instructions)] }
        case .responseCreateBody(let response):
            object["response"] = .object(response)
        case .responseCancel(let responseId):
            if let responseId { object["response_id"] = .string(responseId) }
        case .imageItem(let itemId, let text, let url):
            object["item"] = ["id": .string(itemId), "type": "message", "role": "user", "content": [
                ["type": "input_text", "text": .string(text)],
                ["type": "input_image", "image_url": .string(url), "detail": "high"],
            ]]
        case .itemDelete(let itemId):
            object["item_id"] = .string(itemId)
        case .userTextItem(let itemId, let text, let previousItemId):
            if let previousItemId { object["previous_item_id"] = .string(previousItemId) }
            object["item"] = ["id": .string(itemId), "type": "message", "role": "user",
                              "content": [["type": "input_text", "text": .string(text)]]]
        case .outputAudioBufferClear, .inputAudioBufferClear, .inputAudioBufferCommit:
            break
        }
        return .object(object)
    }

    func encoded(eventId: String? = nil) -> Data { asJSON(eventId: eventId).encodedData() }
}
