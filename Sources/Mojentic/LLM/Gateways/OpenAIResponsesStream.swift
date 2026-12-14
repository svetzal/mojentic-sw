import Foundation

/// One server-sent event of the Responses API, reduced to what Mojentic acts on.
///
/// The stream has no `[DONE]` marker: only a terminal event ends it. Executable tool
/// calls and native items come from the terminal event, because the items in earlier
/// events can be incomplete.
enum OpenAIResponsesEvent {
    /// Visible text.
    case content(String)
    /// Part of a tool call's arguments.
    case toolFragment
    /// A tool call is complete, but the response that holds it is not.
    case toolCallCompleted
    /// The response ended, finished or not.
    case terminal(LLMGatewayResponse)
    /// An event that carries no output, or one that this version does not know.
    case ignored

    /// Read one complete line; a line without `data:` carries no event.
    init(line: String, model: String) throws {
        guard line.hasPrefix("data:") else {
            self = .ignored
            return
        }
        guard
            let object = try? JSONDecoder().decode(JSONValue.self, from: Data(line.dropFirst(5).utf8))
                .objectValue
        else { throw MojenticError.invalidStreamEvent(message: "Expected a JSON event") }
        try self.init(object, model: model)
    }

    init(_ event: [String: JSONValue], model: String) throws {
        guard let type = event["type"]?.stringValue else {
            throw MojenticError.invalidStreamEvent(message: "Event has no type")
        }
        switch type {
        case "response.output_text.delta":
            let text = try Self.delta(event)
            self = text.isEmpty ? .ignored : .content(text)
        case "response.function_call_arguments.delta":
            self = try Self.delta(event).isEmpty ? .ignored : .toolFragment
        case "response.output_item.done":
            let item = event["item"]?.objectValue
            self = item?["type"] == "function_call" ? .toolCallCompleted : .ignored
        case "response.completed", "response.incomplete", "response.failed":
            guard let response = event["response"]?.objectValue else {
                throw MojenticError.invalidStreamEvent(message: "Terminal event has no response")
            }
            do {
                self = try .terminal(OpenAIResponses.response(from: response, model: model))
            } catch MojenticError.decoding(let message) {
                throw MojenticError.invalidStreamEvent(message: message)
            }
        case "error":
            let reported = event.filter { ["code", "message", "param"].contains($0.key) }
            throw MojenticError.providerError(status: nil, detail: event.reportedError ?? .object(reported))
        default: self = .ignored
        }
    }

    private static func delta(_ event: [String: JSONValue]) throws -> String {
        guard let delta = event["delta"]?.stringValue else {
            throw MojenticError.invalidStreamEvent(message: "Delta is not text")
        }
        return delta
    }
}

/// Applies the single-turn rules to a Responses stream: success is `stop`, without tool calls.
struct OpenAIResponsesCompletionParser: CompletionEventParser {
    let model: String
    private(set) var isTerminal = false

    /// The client timing keeps the evidence of a stream that ends early.
    var partialEvidence: CompletionEvidence? { nil }

    init(model: String) { self.model = model }

    mutating func consume(line: String) -> [CompletionStreamEvent] {
        guard !isTerminal else { return [] }
        do {
            switch try OpenAIResponsesEvent(line: line, model: model) {
            case .content(let text): return [.content(text)]
            case .toolFragment, .ignored: return []
            case .toolCallCompleted: throw MojenticError.unexpectedToolCalls
            case .terminal(let response):
                if response.finishReason == .toolCalls { throw MojenticError.unexpectedToolCalls }
                isTerminal = true
                return [.completed(try response.completedEvidence())]
            }
        } catch {
            isTerminal = true
            return [.error(error as? MojenticError ?? .invalidStreamEvent(message: "Malformed event"))]
        }
    }
}

/// Runs one Responses request for ``LLMGateway/stream(model:messages:tools:config:)``.
enum OpenAIResponsesStreaming {
    /// Yield text as it arrives, then the tool calls and evidence of a finished response.
    ///
    /// Terminating the returned stream cancels the request.
    static func events(
        transport: any LineStreamingTransport,
        url: URL,
        body: JSONValue,
        headers: [String: String],
        model: String,
    ) -> AsyncThrowingStream<GatewayStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let timing = StreamMeasurement()
                do {
                    let lines = try await transport.streamLines(
                        url: url, body: body, headers: headers, timing: timing)
                    for try await line in lines {
                        try Task.checkCancellation()
                        switch try OpenAIResponsesEvent(line: line, model: model) {
                        case .content(let text): continuation.yield(.textDelta(text))
                        case .toolFragment, .toolCallCompleted, .ignored: break
                        case .terminal(let response):
                            let evidence = try timing.evidence(response.completedEvidence())
                            for call in response.toolCalls { continuation.yield(.toolCallRequest(call)) }
                            continuation.yield(
                                .done(
                                    finishReason: response.finishReason,
                                    usage: response.usage,
                                    evidence: evidence))
                            continuation.finish()
                            return
                        }
                    }
                    try Task.checkCancellation()
                    throw MojenticError.incompleteStream(nil)
                } catch is CancellationError {
                    continuation.finish(throwing: timing.failure(MojenticError.cancelled))
                } catch let error as MojenticError {
                    continuation.finish(throwing: timing.error(error))
                } catch { continuation.finish(throwing: timing.failure(error)) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
