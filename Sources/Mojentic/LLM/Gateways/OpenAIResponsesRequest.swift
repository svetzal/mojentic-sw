import Foundation

/// The wire format of OpenAI's Responses API, without I/O.
///
/// This part turns messages and configuration into a request body. It does not use
/// ``OpenAIModelRegistry``: each control that the caller set is sent, and the API
/// rejects what the model does not support.
enum OpenAIResponses {
    /// The name that marks native items in this API's format.
    static let nativeAPI = "openai_responses"

    /// Check what must fail before a request is sent.
    static func validate(_ messages: [LLMMessage], config: CompletionConfig) throws {
        try config.validateReasoning(provider: nativeAPI, messages: messages)
        // The API ignores such an item without a report, so the loss would be silent.
        let items = messages.flatMap { retainedItems($0) ?? [] }.compactMap(\.objectValue)
        let reasoning = items.filter { $0["type"] == "reasoning" }
        guard reasoning.allSatisfy({ $0["encrypted_content"]?.stringValue?.isEmpty == false }) else {
            throw MojenticError.invalidArgument(
                message: "A retained OpenAI reasoning item has no encrypted_content")
        }
    }

    static func requestBody(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
        responseFormat: ResponseFormat?,
        stream: Bool,
    ) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model), "input": .array(messages.flatMap(inputItems)),
        ]
        if let maxTokens = config.maxTokens { body["max_output_tokens"] = .integer(maxTokens) }
        if let temperature = config.temperature { body["temperature"] = .number(temperature) }
        if let topP = config.topP { body["top_p"] = .number(topP) }
        if let effort = config.reasoning { body["reasoning"] = ["effort": effort.openAIValue] }
        if let responseFormat { body["text"] = ["format": textFormat(responseFormat)] }
        if let tools, !tools.isEmpty { body["tools"] = .array(tools.map { tool($0.descriptor) }) }
        if stream { body["stream"] = true }
        body.merge(config.extraOptions) { _, option in option }
        // Mojentic carries the conversation itself, so nothing can turn storage on.
        body["store"] = false
        return .object(body)
    }

    /// Without `strict`, the API treats the schema as strict and rejects ordinary ones.
    private static func textFormat(_ format: ResponseFormat) -> JSONValue {
        switch format {
        case .text: ["type": "text"]
        case .jsonObject: ["type": "json_object"]
        case .jsonSchema(let schema):
            ["type": "json_schema", "name": "response", "schema": schema, "strict": false]
        }
    }

    /// Without `strict`, the API changes the schema: it makes optional parameters required.
    private static func tool(_ descriptor: ToolDescriptor) -> JSONValue {
        [
            "type": "function", "name": .string(descriptor.name),
            "description": .string(descriptor.description), "parameters": descriptor.parameters,
            "strict": .bool(descriptor.strict ?? false),
        ]
    }

    /// The items that replace a message's content and tool calls, when they have this API's format.
    private static func retainedItems(_ message: LLMMessage) -> [JSONValue]? {
        guard message.role == .assistant, let native = message.nativeItems, native.api == nativeAPI
        else { return nil }
        return native.items
    }

    private static func inputItems(_ message: LLMMessage) -> [JSONValue] {
        let text = message.content ?? ""
        switch message.role {
        case .system: return [["role": "system", "content": .string(text)]]
        case .user: return [["role": "user", "content": userContent(text, images: message.images ?? [])]]
        case .assistant:
            if let items = retainedItems(message) { return items }
            let content: [JSONValue] =
                text.isEmpty ? [] : [["role": "assistant", "content": .string(text)]]
            return content + (message.toolCalls ?? []).map(functionCall)
        case .tool:
            return [
                [
                    "type": "function_call_output", "call_id": .string(message.toolCallId ?? ""),
                    "output": .string(text),
                ]
            ]
        }
    }

    private static func userContent(_ text: String, images: [ImageContent]) -> JSONValue {
        guard !images.isEmpty else { return .string(text) }
        let parts: [JSONValue] = text.isEmpty ? [] : [["type": "input_text", "text": .string(text)]]
        return .array(
            parts
                + images.map { image in
                    var part: [String: JSONValue] = [
                        "type": "input_image", "image_url": .string(OpenAIMessageAdapter.url(of: image)),
                    ]
                    if let detail = image.detail { part["detail"] = .string(detail) }
                    return .object(part)
                })
    }

    private static func functionCall(_ call: LLMToolCall) -> JSONValue {
        [
            "type": "function_call", "call_id": .string(call.id ?? ""), "name": .string(call.name),
            "arguments": .string(OpenAIMessageAdapter.encodedArguments(of: call)),
        ]
    }
}
