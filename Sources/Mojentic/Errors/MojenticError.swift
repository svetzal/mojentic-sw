/// Errors raised by the Mojentic library across gateways, tools, and the broker.
///
/// Public APIs in `Mojentic` that can fail throw this error type. Recovery-enabled
/// calls are the exception: they throw ``RecoveryError``.
/// Phase 1 covers gateway transport errors, schema/decoding failures, tool
/// dispatch problems, and the broker's recursion-depth guard. Additional cases
/// will be added in later phases (tracer, agents, realtime).
public enum MojenticError: Error, Sendable, CustomStringConvertible {
    /// The gateway returned a non-success HTTP response.
    case http(status: Int, body: String)

    /// The gateway transport failed before a response was received.
    case transport(message: String)

    /// The gateway response could not be decoded into the expected shape.
    case decoding(message: String)

    /// JSON schema generation failed for the supplied type.
    case schema(message: String)

    /// A tool was requested by the model but no matching tool was registered.
    case toolNotFound(name: String)

    /// A tool raised while executing.
    case toolExecution(name: String, message: String)

    /// The broker's recursive tool-call loop exceeded `maxToolIterations`.
    case toolDepthExceeded(limit: Int)

    /// An agent's self-recursion exceeded its configured depth cap.
    case recursionDepthExceeded(limit: Int)

    /// The structured-output response could not be decoded into the requested type.
    case structuredDecoding(typeName: String, message: String)

    /// The current `Task` was cancelled before the operation completed.
    case cancelled

    /// An invariant required by the caller was violated (e.g. empty model name).
    case invalidArgument(message: String)

    /// The provider ended the turn with a finish reason that is not a success.
    ///
    /// A stream reports this after its content. Structured output from OpenAI's
    /// Responses API reports it for a refusal or an answer that was cut off. Carries
    /// the provider's evidence.
    case incompleteCompletion(CompletionEvidence)

    /// A single-turn event stream ended without the provider's terminal
    /// marker. Carries whatever evidence arrived first; `nil` when none did.
    case incompleteStream(CompletionEvidence?)

    /// A single-turn event stream contained a native tool call. That API
    /// supplies no tools and executes none.
    case unexpectedToolCalls

    /// The provider reported an error in a single-turn event stream: an
    /// error frame (`status` is `nil`) or a non-2xx HTTP response (`status`
    /// is the HTTP status). `detail` is the reported payload.
    case providerError(status: Int?, detail: JSONValue)

    /// A single-turn event stream request failed: the connection or the body
    /// read failed.
    case requestFailed(message: String)

    /// A stream frame could not be parsed as the provider's event shape.
    case invalidStreamEvent(message: String)

    /// The gateway does not support single-turn event streams.
    case streamEventsUnsupported

    /// Streaming failure retaining its original cause and terminal timing evidence.
    case streamFailure(StreamFailure)

    /// Human-readable representation of the error suitable for logging.
    public var description: String {
        switch self {
        case .streamFailure(let failure): failure.description
        case .http(let status, let body): "HTTP \(status): \(body)"
        case .transport(let message): "Transport error: \(message)"
        case .decoding(let message): "Decoding error: \(message)"
        case .schema(let message): "Schema error: \(message)"
        case .toolNotFound(let name): "Tool not found: \(name)"
        case .toolExecution(let name, let message): "Tool '\(name)' failed: \(message)"
        case .toolDepthExceeded(let limit): "Tool-call recursion exceeded limit (\(limit))"
        case .recursionDepthExceeded(let limit): "Agent recursion exceeded depth limit (\(limit))"
        case .structuredDecoding(let typeName, let message):
            "Failed to decode structured output as \(typeName): \(message)"
        case .cancelled: "Operation cancelled"
        case .invalidArgument(let message): "Invalid argument: \(message)"
        case .incompleteCompletion(let evidence):
            "Incomplete completion (finish reason: \(evidence.finishReason ?? "none"))"
        case .incompleteStream: "Stream ended without a terminal marker"
        case .unexpectedToolCalls: "Stream contained unexpected tool calls"
        case .providerError(let status, let detail):
            "Provider error\(status.map { " (HTTP \($0))" } ?? ""): \(detail)"
        case .requestFailed(let message): "Request failed: \(message)"
        case .invalidStreamEvent(let message): "Invalid stream event: \(message)"
        case .streamEventsUnsupported: "Gateway does not support single-turn event streams"
        }
    }
}
