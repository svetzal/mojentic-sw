import Foundation

/// Pure decoding and failure-category inference for the buffered wire boundary.
extension BufferedRecovery {
    static func rejectLengthLimit(_ response: LLMGatewayResponse) throws {
        if response.providerFinishReason == "length" {
            throw MojenticError.incompleteCompletion(
                CompletionEvidence(
                    finishReason: response.providerFinishReason,
                    usage: response.usage,
                    providerModel: response.providerModel,
                    metadata: response.metadata,
                )
            )
        }
    }

    static func category(for result: RecoveryHTTPResult) -> RecoveryCategory {
        if let status = result.response?.statusCode, !(200..<300).contains(status) {
            // Known permanent statuses stay HTTP failures even with truncated bodies.
            .http
        } else if let cause = result.cause {
            switch (cause as? URLError)?.code {
            case .timedOut: .clientTimeout
            case .cancelled: .cancellation
            default: .transport
            }
        } else if reportsError(result.body) {
            .providerResponse
        } else {
            .protocolFailure
        }
    }

    private static func reportsError(_ body: Data) -> Bool {
        (try? JSONDecoder().decode(JSONValue.self, from: body))?.objectValue?.reportedError != nil
    }

    static func semanticEvidence(_ data: Data, provider: RecoveryProvider) -> RecoverySemanticProgress {
        guard
            let root = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue
        else {
            return RecoverySemanticProgress()
        }
        if provider == .anthropic {
            var progress = RecoverySemanticProgress()
            for block in root["content"]?.recoveryArray ?? [] {
                let fields = block.objectValue
                switch fields?["type"]?.stringValue {
                case "text": progress.contentBytes += fields?["text"]?.stringValue?.utf8.count ?? 0
                case "thinking": progress.reasoningBytes += fields?["thinking"]?.stringValue?.utf8.count ?? 0
                case "tool_use":
                    progress.toolFragments += 1
                    if completeAnthropicTool(fields) {
                        progress.completedToolCalls += 1
                    }
                default: break
                }
            }
            return progress
        }
        let message: [String: JSONValue]? =
            if provider == .ollama {
                root["message"]?.objectValue
            } else {
                root["choices"]?.recoveryArray?.first?.objectValue?["message"]?.objectValue
            }
        var progress = RecoverySemanticProgress()
        progress.contentBytes = message?["content"]?.stringValue?.utf8.count ?? 0
        progress.reasoningBytes =
            (message?[provider == .ollama ? "thinking" : "reasoning_content"]?.stringValue?.utf8.count) ?? 0
        progress.toolFragments = message?["tool_calls"]?.recoveryArray?.count ?? 0
        if provider == .ollama {
            let wire = try? JSONDecoder().decode(OllamaChatResponse.self, from: data)
            progress.completedToolCalls = wire?.message.toolCalls?.count ?? 0
        } else {
            let wire = try? JSONDecoder().decode(OpenAIChatResponse.self, from: data)
            progress.completedToolCalls = wire?.toGatewayResponse().toolCalls.count ?? 0
        }
        return progress
    }

    private static func completeAnthropicTool(_ fields: [String: JSONValue]?) -> Bool {
        guard
            let id = fields?["id"]?.stringValue,
            !id.isEmpty,
            let name = fields?["name"]?.stringValue,
            !name.isEmpty,
            fields?["input"]?.objectValue != nil
        else { return false }
        return true
    }
}

extension JSONValue {
    fileprivate var recoveryArray: [JSONValue]? {
        if case .array(let values) = self {
            return values
        }
        return nil
    }
}
