import Foundation

/// Response-level fields OpenAI reports alongside every completion and
/// stream chunk, kept as provider metadata.
struct OpenAIResponseEnvelope: Decodable {
    let id: String?
    let created: Int?
    let systemFingerprint: String?
    let serviceTier: String?

    enum CodingKeys: String, CodingKey {
        case id
        case created
        case systemFingerprint = "system_fingerprint"
        case serviceTier = "service_tier"
    }

    /// Reported fields as a metadata map; `nil` when none were reported.
    var metadata: [String: JSONValue]? {
        var fields: [String: JSONValue] = [:]
        if let id {
            fields["id"] = .string(id)
        }
        if let created {
            fields["created"] = .integer(created)
        }
        if let systemFingerprint {
            fields["system_fingerprint"] = .string(systemFingerprint)
        }
        if let serviceTier {
            fields["service_tier"] = .string(serviceTier)
        }
        return fields.isEmpty ? nil : fields
    }
}

struct OpenAIChatResponse: Decodable {
    let choices: [Choice]
    let usage: OpenAIUsage?
    let model: String?
    let envelope: OpenAIResponseEnvelope

    enum CodingKeys: String, CodingKey {
        case choices
        case usage
        case model
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        choices = try container.decode([Choice].self, forKey: .choices)
        usage = try container.decodeIfPresent(OpenAIUsage.self, forKey: .usage)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        envelope = try OpenAIResponseEnvelope(from: decoder)
    }

    struct Choice: Decodable {
        let message: Message
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct Message: Decodable {
        let content: String?
        let toolCalls: [OpenAIToolCall]?

        enum CodingKeys: String, CodingKey {
            case content
            case toolCalls = "tool_calls"
        }
    }

    func toGatewayResponse() -> LLMGatewayResponse {
        let choice = choices.first
        let calls = (choice?.message.toolCalls ?? []).compactMap { raw -> LLMToolCall? in
            let arguments = OpenAIToolCall.decodeArguments(raw.function.arguments)
            return LLMToolCall(id: raw.id, name: raw.function.name, arguments: arguments)
        }
        let finishReason = choice?.finishReason.flatMap { FinishReason(rawValue: $0) ?? .other }
        return LLMGatewayResponse(
            content: choice?.message.content ?? "",
            toolCalls: calls,
            thinking: nil,
            finishReason: finishReason,
            usage: usage?.toUsage(),
            providerFinishReason: choice?.finishReason,
            providerModel: model,
            metadata: envelope.metadata,
        )
    }
}

struct OpenAIToolCall: Decodable {
    let id: String?
    let function: Function

    struct Function: Decodable {
        let name: String
        let arguments: String
    }

    static func decodeArguments(_ raw: String) -> JSONValue {
        guard
            let data = raw.data(using: .utf8),
            let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .object([:]) }
        return value
    }
}

struct OpenAIUsage: Decodable {
    let promptTokens: Int?
    let completionTokens: Int?
    let totalTokens: Int?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }

    func toUsage() -> Usage {
        Usage(promptTokens: promptTokens, completionTokens: completionTokens, totalTokens: totalTokens)
    }
}

/// The `data[].id` entries of an OpenAI-compatible `GET /v1/models` response.
struct OpenAIModelListResponse: Decodable {
    let data: [Entry]

    struct Entry: Decodable { let id: String }
}
