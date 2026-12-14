/// Responses stream state owned by one recovery attempt.
struct OpenAIResponsesRecoveryParser {
    let model: String
    private(set) var observed = RecoverySemanticProgress()
    private(set) var evidence = CompletionEvidence()
    private(set) var terminal = false

    init(model: String) { self.model = model }

    /// Convert one event; only a finished response gives executable tool calls.
    mutating func consume(
        _ object: [String: JSONValue], singleTurn: Bool,
    ) throws -> [RecoveryGatewayStreamEvent] {
        switch try OpenAIResponsesEvent(object, model: model) {
        case .ignored: return []
        case .content(let text):
            observed.contentBytes += text.utf8.count
            return [.textDelta(text)]
        case .toolFragment:
            observed.toolFragments += 1
            return []
        case .toolCallCompleted:
            observed.completedToolCalls += 1
            if singleTurn { throw MojenticError.unexpectedToolCalls }
            return []
        case .terminal(let response):
            terminal = true
            observed.completedToolCalls = max(observed.completedToolCalls, response.toolCalls.count)
            evidence = response.evidence
            evidence = try response.completedEvidence()
            if singleTurn, !response.toolCalls.isEmpty { throw MojenticError.unexpectedToolCalls }
            let metrics = response.usage.map {
                RecoveryGatewayStreamEvent.metrics(CompletionEvidence(usage: $0))
            }
            return [metrics].compactMap(\.self)
                + response.toolCalls.map(RecoveryGatewayStreamEvent.toolCallRequest)
        }
    }
}
