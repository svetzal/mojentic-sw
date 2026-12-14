import Foundation
import Logging

/// This part turns a response object into a gateway response.
extension OpenAIResponses {
    private static let logger = Logger(label: "mojentic.gateway.openai")

    /// Decode a buffered response body.
    static func response(
        from data: Data, model: String, structured: Bool = false
    ) throws -> LLMGatewayResponse {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue else {
            throw invalid("not a JSON object")
        }
        return try response(from: root, model: model, structured: structured)
    }

    /// Convert a response object.
    ///
    /// Tool calls are present only with the finish reason `tool_calls`, so a caller
    /// cannot run one from an unfinished response. Structured output uses the last
    /// message only.
    static func response(
        from root: [String: JSONValue], model: String, structured: Bool = false
    ) throws -> LLMGatewayResponse {
        if root["status"] == "failed" {
            throw MojenticError.providerError(status: nil, detail: root.reportedError ?? .null)
        }
        guard case .array(let output)? = root["output"] else { throw invalid("no output") }
        let reason = try finishReason(root, output: output)
        let calls = reason == "tool_calls" ? try output.filter(isFunctionCall).map(toolCall) : []
        reportRemovedReasoning(root)
        let messages = output.filter { $0.objectValue?["type"] == "message" }
        return LLMGatewayResponse(
            content: texts(
                in: structured ? messages.suffix(1) : messages[...], type: "output_text", field: "text"
            ).joined(),
            toolCalls: calls,
            finishReason: FinishReason(rawValue: reason) ?? .other,
            usage: usage(root["usage"]?.objectValue),
            providerFinishReason: reason,
            providerModel: root["model"]?.stringValue,
            metadata: metadata(root, refusals: refusals(output)),
            nativeItems: NativeItems(api: nativeAPI, model: model, items: output),
        )
    }

    /// The API reports no finish reason, so derive one.
    private static func finishReason(_ root: [String: JSONValue], output: [JSONValue]) throws -> String {
        switch root["status"]?.stringValue {
        case "completed":
            if !refusals(output).isEmpty { return "refusal" }
            return output.contains(where: isFunctionCall) ? "tool_calls" : "stop"
        case "incomplete":
            guard let reason = root["incomplete_details"]?.objectValue?["reason"]?.stringValue else {
                throw invalid("incomplete without a reason")
            }
            return reason == "max_output_tokens" ? "length" : reason
        default: throw invalid("unknown status")
        }
    }

    private static func isFunctionCall(_ item: JSONValue) -> Bool {
        item.objectValue?["type"] == "function_call"
    }

    private static func toolCall(_ item: JSONValue) throws -> LLMToolCall {
        guard let fields = item.objectValue, let id = fields["call_id"]?.stringValue, !id.isEmpty,
            let name = fields["name"]?.stringValue, !name.isEmpty,
            let arguments = fields["arguments"]?.stringValue,
            let value = try? JSONDecoder().decode(JSONValue.self, from: Data(arguments.utf8)),
            value.objectValue != nil
        else { throw invalid("malformed function call") }
        return LLMToolCall(id: id, name: name, arguments: value)
    }

    private static func refusals(_ output: [JSONValue]) -> [String] {
        texts(in: output[...], type: "refusal", field: "refusal")
    }

    /// The text of every content part of one type, in order.
    private static func texts(
        in items: ArraySlice<JSONValue>, type: JSONValue, field: String
    ) -> [String] {
        let parts = items.flatMap { item -> [JSONValue] in
            guard case .array(let parts)? = item.objectValue?["content"] else { return [] }
            return parts
        }
        return parts.compactMap { part in
            part.objectValue?["type"] == type ? part.objectValue?[field]?.stringValue : nil
        }
    }

    private static func usage(_ reported: [String: JSONValue]?) -> Usage? {
        guard let reported else { return nil }
        func count(_ key: String) -> Int? {
            if case .integer(let value)? = reported[key] { return value }
            return nil
        }
        return Usage(
            promptTokens: count("input_tokens"),
            completionTokens: count("output_tokens"),
            totalTokens: count("total_tokens"))
    }

    private static func metadata(_ root: [String: JSONValue], refusals: [String]) -> [String: JSONValue]? {
        let reported = ["id", "status", "incomplete_details", "input_transformations", "usage"]
        var metadata = root.filter { key, value in
            reported.contains(key) && value != .null && value != .array([])
        }
        if !refusals.isEmpty { metadata["refusal"] = .string(refusals.joined()) }
        return metadata.isEmpty ? nil : metadata
    }

    /// The request succeeded, but the model did not see all of its earlier reasoning.
    private static func reportRemovedReasoning(_ root: [String: JSONValue]) {
        guard case .array(let removed)? = root["input_transformations"], !removed.isEmpty else { return }
        logger.warning(
            """
            OpenAI did not use \(removed.count) item(s) of retained reasoning. \
            The response metadata gives the reasons under input_transformations.
            """)
    }

    private static func invalid(_ problem: String) -> MojenticError {
        .decoding(message: "Invalid OpenAI response: \(problem)")
    }

    /// Count the semantic output in a received body, for recovery progress.
    static func observed(_ root: [String: JSONValue]) -> RecoverySemanticProgress {
        var progress = RecoverySemanticProgress()
        guard case .array(let output)? = root["output"] else { return progress }
        progress.contentBytes = texts(in: output[...], type: "output_text", field: "text").joined().utf8.count
        let calls = output.filter(isFunctionCall)
        progress.toolFragments = calls.count
        progress.completedToolCalls = calls.filter { (try? toolCall($0)) != nil }.count
        return progress
    }
}
