import Foundation

/// The shell of the Responses API: it sends what ``OpenAIResponses`` builds.
extension OpenAIGateway {
    private var responsesURL: URL { baseURL.appendingPathComponent("responses") }

    /// Check the request and build its body, so that an invalid request is never sent.
    private func responsesBody(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]? = nil,
        config: CompletionConfig,
        format: ResponseFormat?,
        stream: Bool,
    ) throws -> JSONValue {
        try OpenAIResponses.validate(messages, config: config)
        return OpenAIResponses.requestBody(
            model: model,
            messages: messages,
            tools: tools,
            config: config,
            responseFormat: format,
            stream: stream,
        )
    }

    func responsesComplete(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) async throws -> LLMGatewayResponse {
        let body = try responsesBody(
            model: model,
            messages: messages,
            tools: tools,
            config: config,
            format: config.responseFormat,
            stream: false,
        )
        return try await sendResponses(body, model: model, operation: .ordinary) { $0 }
    }

    func responsesStructured(
        model: String,
        messages: [LLMMessage],
        schema: JSONValue,
        config: CompletionConfig,
    ) async throws -> StructuredGatewayResponse {
        let body = try responsesBody(
            model: model,
            messages: messages,
            config: config,
            format: .jsonSchema(schema),
            stream: false,
        )
        return try await sendResponses(body, model: model, operation: .structured) { response in
            // A refused or cut-off answer is not a malformed one.
            _ = try response.completedEvidence()
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(response.content.utf8))
            else {
                throw MojenticError.decoding(
                    message: "OpenAI returned content that is not JSON for structured output")
            }
            return StructuredGatewayResponse(value: value, response: response)
        }
    }

    private func sendResponses<Result: Sendable>(
        _ body: JSONValue,
        model: String,
        operation: RecoveryOperation,
        project: (LLMGatewayResponse) throws -> Result,
    ) async throws -> Result {
        let structured = operation == .structured
        guard let recovery else {
            let data = try await client.postRaw(url: responsesURL, body: body, headers: authHeaders())
            return try project(OpenAIResponses.response(from: data, model: model, structured: structured))
        }
        var engine = BufferedRecovery(
            policy: recovery,
            provider: .openAI,
            operation: operation,
            format: .openAIResponses(model: model),
        )
        return try await engine.run(
            url: responsesURL,
            headers: authHeaders(),
            body: body,
            timeout: client.bufferedRequestTimeout,
            decode: { data, _ in
                try OpenAIResponses.response(from: data, model: model, structured: structured)
            },
            project: project,
        )
    }

    func responsesStream(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) -> AsyncThrowingStream<GatewayStreamEvent, any Error> {
        do {
            let body = try responsesBody(
                model: model,
                messages: messages,
                tools: tools,
                config: config,
                format: config.responseFormat,
                stream: true,
            )
            return OpenAIResponsesStreaming.events(
                transport: lineTransport,
                url: responsesURL,
                body: body,
                headers: authHeaders(),
                model: model,
            )
        } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    func responsesStreamRecovering(
        _ policy: CompletionRecoveryPolicy,
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) -> AsyncThrowingStream<RecoveryGatewayStreamEvent, any Error> {
        do {
            let body = try responsesBody(
                model: model,
                messages: messages,
                tools: tools,
                config: config,
                format: config.responseFormat,
                stream: true,
            )
            return StreamingRecovery.gatewayEvents(
                policy: policy,
                provider: .openAI,
                format: .openAIResponses(model: model),
                url: responsesURL,
                headers: authHeaders(),
                body: body,
                timeout: client.bufferedRequestTimeout,
            )
        } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    func responsesStreamEvents(
        model: String,
        messages: [LLMMessage],
        config: CompletionConfig,
    ) -> AsyncStream<CompletionStreamEvent> {
        do {
            let body = try responsesBody(
                model: model,
                messages: messages,
                config: config,
                format: config.responseFormat,
                stream: true,
            )
            return CompletionEventStreaming.events(
                transport: lineTransport,
                url: responsesURL,
                body: body,
                headers: authHeaders(),
                parser: OpenAIResponsesCompletionParser(model: model),
            )
        } catch {
            return AsyncStream {
                $0.yield(.error(Self.rejection(error)))
                $0.finish()
            }
        }
    }

    func responsesStreamEventsRecovering(
        _ policy: CompletionRecoveryPolicy,
        model: String,
        messages: [LLMMessage],
        config: CompletionConfig,
    ) -> AsyncStream<RecoveryCompletionStreamEvent> {
        do {
            let body = try responsesBody(
                model: model,
                messages: messages,
                config: config,
                format: config.responseFormat,
                stream: true,
            )
            return StreamingRecovery.completionEvents(
                policy: policy,
                provider: .openAI,
                format: .openAIResponses(model: model),
                url: responsesURL,
                headers: authHeaders(),
                body: body,
                timeout: client.bufferedRequestTimeout,
            )
        } catch {
            return AsyncStream {
                $0.yield(.error(Self.rejection(error)))
                $0.finish()
            }
        }
    }

    private static func rejection(_ error: any Error) -> MojenticError {
        error as? MojenticError ?? .invalidArgument(message: "Invalid OpenAI request")
    }
}
