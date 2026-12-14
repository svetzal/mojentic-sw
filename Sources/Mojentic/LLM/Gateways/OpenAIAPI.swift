/// The OpenAI API that ``OpenAIGateway`` uses for completions.
///
/// The caller selects it. Neither the model name nor the base URL changes it, and
/// the gateway never sends a failed request to the other API.
public enum OpenAIAPI: String, Sendable, Codable, Hashable, CaseIterable {
    /// The Responses API at `/responses`, which is the default.
    ///
    /// OpenAI's newer reasoning models accept function tools only here.
    case responses

    /// The legacy Chat Completions API at `/chat/completions`.
    ///
    /// Select it for an OpenAI-compatible server that has no Responses API.
    case chatCompletions = "chat_completions"
}
