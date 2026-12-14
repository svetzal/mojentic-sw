extension OllamaGateway {
    /// Documented recovery facilities for Ollama.
    ///
    /// Endpoint: `POST /api/chat`. Every value below was inspected on October 12, 2026.
    /// [Provider reference](https://docs.ollama.com/api/chat) is the evidence for the endpoint facilities.
    /// [URLSessionTask cancellation](https://developer.apple.com/documentation/foundation/urlsessiontask/cancel())
    /// establishes local task cancellation only.
    ///
    /// | Facility | Support | Evidence in the inspected reference |
    /// | --- | --- | --- |
    /// | Local request cancellation | supported | Local task cancellation; no remote guarantee |
    /// | Remote request cancellation | unsupported | No active-request cancellation operation described |
    /// | Request status | unsupported | No active exact-attempt status query described |
    /// | Idempotency | unknown | No inference deduplication guarantee specified |
    /// | Exact-attempt termination | unknown | No evidence for one particular attempt |
    ///
    /// See <doc:RecoveryCapabilities> for the capability criteria and limits.
    public static var recoveryCapabilities: CompletionRecoveryCapabilities {
        CompletionRecoveryCapabilities()
    }
}

extension OMLXGateway {
    /// Documented recovery facilities for oMLX.
    ///
    /// Endpoint: `POST /v1/chat/completions`. Every value below was inspected on October 12, 2026.
    /// [Provider reference](https://github.com/jundot/omlx) is the evidence for the endpoint facilities.
    /// [URLSessionTask cancellation](https://developer.apple.com/documentation/foundation/urlsessiontask/cancel())
    /// establishes local task cancellation only.
    ///
    /// | Facility | Support | Evidence in the inspected reference |
    /// | --- | --- | --- |
    /// | Local request cancellation | supported | Local task cancellation; no remote guarantee |
    /// | Remote request cancellation | unsupported | No active-request cancellation operation described |
    /// | Request status | unsupported | No active exact-attempt status query described |
    /// | Idempotency | unknown | No inference deduplication guarantee specified |
    /// | Exact-attempt termination | unknown | No evidence for one particular attempt |
    ///
    /// See <doc:RecoveryCapabilities> for the capability criteria and limits.
    public static var recoveryCapabilities: CompletionRecoveryCapabilities {
        CompletionRecoveryCapabilities()
    }
}

extension OpenAIGateway {
    /// Documented recovery facilities for each OpenAI completion API.
    ///
    /// Endpoints: `POST https://api.openai.com/v1/responses`, inspected on December 14, 2026,
    /// and `POST https://api.openai.com/v1/chat/completions`, inspected on October 12, 2026.
    /// The [Responses reference](https://developers.openai.com/api/reference/resources/responses/methods/create),
    /// the [background guide](https://developers.openai.com/api/docs/guides/background) and the
    /// [Chat Completions reference](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)
    /// are the evidence for the endpoint facilities.
    /// [URLSessionTask cancellation](https://developer.apple.com/documentation/foundation/urlsessiontask/cancel())
    /// establishes local task cancellation only.
    ///
    /// | Facility | Responses | Chat Completions |
    /// | --- | --- | --- |
    /// | Local request cancellation | supported | supported |
    /// | Remote request cancellation | unsupported | unsupported |
    /// | Request status | unsupported | unsupported |
    /// | Idempotency | unsupported | unknown |
    /// | Exact-attempt termination | unknown | unknown |
    ///
    /// The Responses API can cancel and retrieve only a stored background response, and
    /// Mojentic never stores one. Its reference describes no idempotency control.
    ///
    /// See <doc:RecoveryCapabilities> for the capability criteria and limits.
    public static func recoveryCapabilities(for api: OpenAIAPI) -> CompletionRecoveryCapabilities {
        switch api {
        case .responses: CompletionRecoveryCapabilities(idempotency: .unsupported)
        case .chatCompletions: CompletionRecoveryCapabilities(idempotency: .unknown)
        }
    }
}

#if anthropic
    extension AnthropicGateway {
        /// Documented recovery facilities for Anthropic Messages.
        ///
        /// Endpoint: `POST https://api.anthropic.com/v1/messages`. Every value below was inspected on October 12, 2026.
        /// [Provider reference](https://platform.claude.com/docs/en/api/messages/create) is the evidence for the endpoint facilities.
        /// [URLSessionTask cancellation](https://developer.apple.com/documentation/foundation/urlsessiontask/cancel())
        /// establishes local task cancellation only.
        ///
        /// | Facility | Support | Evidence in the inspected reference |
        /// | --- | --- | --- |
        /// | Local request cancellation | supported | Local task cancellation; no remote guarantee |
        /// | Remote request cancellation | unsupported | No active-request cancellation operation described |
        /// | Request status | unsupported | No active exact-attempt status query described |
        /// | Idempotency | unknown | No inference deduplication guarantee specified |
        /// | Exact-attempt termination | unknown | No evidence for one particular attempt |
        ///
        /// See <doc:RecoveryCapabilities> for the capability criteria and limits.
        public static var recoveryCapabilities: CompletionRecoveryCapabilities {
            CompletionRecoveryCapabilities()
        }
    }
#endif
