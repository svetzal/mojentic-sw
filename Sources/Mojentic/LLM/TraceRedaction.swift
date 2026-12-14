/// What traces record in place of native items.
///
/// Tracers can store, print and export their events, and encrypted reasoning is private
/// evidence. The broker therefore records which API carried a call, never its items.
extension LLMMessage {
    var traced: LLMMessage {
        var message = self
        message.nativeItems = nil
        return message
    }
}

extension LLMGateway {
    /// The metadata of a call trace.
    var traceMetadata: [String: JSONValue]? { completionAPI.map { ["api": .string($0)] } }
}

extension LLMGatewayResponse {
    /// The response as a trace records it, with the API in its metadata.
    func traced(by gateway: any LLMGateway) -> LLMGatewayResponse {
        let metadata = (metadata ?? [:]).merging(gateway.traceMetadata ?? [:]) { _, api in api }
        return LLMGatewayResponse(
            content: content,
            toolCalls: toolCalls,
            thinking: thinking,
            finishReason: finishReason,
            usage: usage,
            providerFinishReason: providerFinishReason,
            providerModel: providerModel,
            metadata: metadata.isEmpty ? nil : metadata,
        )
    }
}
