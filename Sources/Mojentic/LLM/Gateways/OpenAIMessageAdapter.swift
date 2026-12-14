import Foundation

/// Translates between Mojentic's universal ``LLMMessage`` and OpenAI's
/// chat-message JSON shape (role, content, tool_calls, tool_call_id, and
/// multimodal content parts).
///
/// Pure functions / value types — no I/O. Lives separately from
/// ``OpenAIGateway`` so message-shape changes can be unit-tested without
/// touching the HTTP boundary.
public enum OpenAIMessageAdapter {
    /// Convert Mojentic messages to OpenAI Chat Completions message JSON.
    public static func adapt(_ messages: [LLMMessage]) -> [JSONValue] {
        adapt(messages, nativeReasoning: false)
    }

    /// Opt in only for compatible servers that support unsigned reasoning history.
    static func adapt(_ messages: [LLMMessage], nativeReasoning: Bool) -> [JSONValue] {
        messages.map { message in
            let value = adaptSingle(message)
            guard nativeReasoning, message.role == .assistant, let thinking = message.thinking else {
                return value
            }
            guard case .object(var fields) = value else { return value }
            fields["reasoning_content"] = .string(thinking)
            return .object(fields)
        }
    }

    /// Convert a tool descriptor to an OpenAI `function` tool definition.
    static func tool(_ descriptor: ToolDescriptor) -> JSONValue {
        var function: [String: JSONValue] = [
            "name": .string(descriptor.name), "description": .string(descriptor.description),
            "parameters": descriptor.parameters,
        ]
        if let strict = descriptor.strict { function["strict"] = .bool(strict) }
        return ["type": "function", "function": .object(function)]
    }

    private static func adaptSingle(_ message: LLMMessage) -> JSONValue {
        switch message.role {
        case .system: return ["role": "system", "content": .string(message.content ?? "")]
        case .user: return adaptUser(message)
        case .assistant: return adaptAssistant(message)
        case .tool:
            var dict: [String: JSONValue] = ["role": "tool", "content": .string(message.content ?? "")]
            if let id = message.toolCallId {
                dict["tool_call_id"] = .string(id)
            }
            return .object(dict)
        }
    }

    private static func adaptUser(_ message: LLMMessage) -> JSONValue {
        let images = message.images ?? []
        if images.isEmpty {
            return ["role": "user", "content": .string(message.content ?? "")]
        }
        var parts: [JSONValue] = []
        if let text = message.content, !text.isEmpty {
            parts.append(["type": "text", "text": .string(text)])
        }
        for image in images {
            parts.append(imagePart(image))
        }
        return ["role": "user", "content": .array(parts)]
    }

    /// The address of a remote image, or a data URL for an inline one.
    static func url(of image: ImageContent) -> String {
        switch image.source {
        case .url(let url): url.absoluteString
        case .data(let base64, let mimeType): "data:\(mimeType);base64,\(base64)"
        }
    }

    private static func imagePart(_ image: ImageContent) -> JSONValue {
        var imageURL: [String: JSONValue] = ["url": .string(url(of: image))]
        if let detail = image.detail {
            imageURL["detail"] = .string(detail)
        }
        return ["type": "image_url", "image_url": .object(imageURL)]
    }

    private static func adaptAssistant(_ message: LLMMessage) -> JSONValue {
        var dict: [String: JSONValue] = ["role": "assistant", "content": .string(message.content ?? "")]
        if let calls = message.toolCalls, !calls.isEmpty {
            dict["tool_calls"] = .array(calls.map(adaptToolCall))
        }
        return .object(dict)
    }

    private static func adaptToolCall(_ call: LLMToolCall) -> JSONValue {
        [
            "id": .string(call.id ?? ""), "type": "function",
            "function": ["name": .string(call.name), "arguments": .string(encodedArguments(of: call))],
        ]
    }

    /// The call's arguments as the JSON text that OpenAI expects.
    static func encodedArguments(of call: LLMToolCall) -> String {
        let encoded = try? JSONEncoder().encode(call.arguments)
        return encoded.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
