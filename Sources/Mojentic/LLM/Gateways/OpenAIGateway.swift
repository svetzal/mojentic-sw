import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Gateway for OpenAI, through the Responses API or the legacy Chat Completions API.
///
/// Completions use the Responses API unless the caller selects
/// ``OpenAIAPI/chatCompletions``. The Responses API receives every control that the
/// caller sets. For Chat Completions, ``OpenAIModelRegistry`` selects the token
/// parameter name, the temperature handling and the `response_format` shape.
///
/// See <doc:OpenAI> for what each API receives and how reasoning continues between requests.
///
/// > Note: the gateway never reads `OPENAI_API_KEY` from the environment.
/// > Callers must thread the key through their app configuration.
public struct OpenAIGateway: RecoveryStreamingGateway {
    private(set) var recovery: CompletionRecoveryPolicy?
    let api: OpenAIAPI
    let baseURL: URL
    private let apiKey: String
    let client: HTTPClient
    let lineTransport: any LineStreamingTransport
    private let registry: OpenAIModelRegistry

    /// Default OpenAI v1 base URL (`https://api.openai.com/v1`).
    public static let defaultBaseURL: URL = {
        guard let url = URL(string: "https://api.openai.com/v1") else {
            preconditionFailure("Built-in OpenAI base URL must be valid")
        }
        return url
    }()

    /// Create an OpenAI gateway.
    public init(
        apiKey: String,
        api: OpenAIAPI = .responses,
        baseURL: URL = OpenAIGateway.defaultBaseURL,
        client: HTTPClient = HTTPClient(),
        registry: OpenAIModelRegistry = .shared,
    ) {
        self.init(
            apiKey: apiKey,
            api: api,
            baseURL: baseURL,
            client: client,
            registry: registry,
            // A Responses stream has no end marker that would expose a line cut short.
            lineTransport: api == .responses ? client.requiringLineEnds() : client,
        )
    }

    /// Opt into bounded per-request recovery using isolated HTTP attempts.
    public init(
        apiKey: String,
        api: OpenAIAPI = .responses,
        baseURL: URL = OpenAIGateway.defaultBaseURL,
        client: HTTPClient = HTTPClient(),
        registry: OpenAIModelRegistry = .shared,
        recovery: CompletionRecoveryPolicy?,
    ) {
        self.init(apiKey: apiKey, api: api, baseURL: baseURL, client: client, registry: registry)
        self.recovery = recovery
    }

    /// Create an OpenAI gateway whose streaming requests go through `lineTransport`.
    init(
        apiKey: String,
        api: OpenAIAPI = .responses,
        baseURL: URL = OpenAIGateway.defaultBaseURL,
        client: HTTPClient = HTTPClient(),
        registry: OpenAIModelRegistry = .shared,
        lineTransport: any LineStreamingTransport,
        recovery: CompletionRecoveryPolicy? = nil,
    ) {
        precondition(!apiKey.isEmpty, "OpenAI API key must not be empty")
        self.apiKey = apiKey
        self.api = api
        self.baseURL = baseURL
        self.client = client
        self.lineTransport = lineTransport
        self.recovery = recovery
        self.registry = registry
    }

    // MARK: - LLMGateway

    /// The selected API, as traces record it: `responses` or `chat_completions`.
    public var completionAPI: String? { api.rawValue }

    /// Run a non-streaming completion.
    public func complete(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) async throws -> LLMGatewayResponse {
        if api == .responses {
            return try await responsesComplete(model: model, messages: messages, tools: tools, config: config)
        }
        try config.validateReasoning(provider: "openai", messages: messages)
        let body = buildRequest(
            model: model,
            messages: messages,
            tools: tools,
            config: config,
            stream: false,
            responseFormat: config.responseFormat.map(Self.responseFormatPayload),
        )
        let url = baseURL.appendingPathComponent("chat/completions")
        if let recovery {
            var engine = BufferedRecovery(policy: recovery, provider: .openAI, operation: .ordinary)
            return try await engine.run(
                url: url,
                headers: authHeaders(),
                body: body,
                timeout: client.bufferedRequestTimeout,
                decode: { data, _ in
                    try Self.decodeRecoveryChat(data)
                },
            )
        }
        let response = try await client.postJSON(
            url: url,
            body: body,
            headers: authHeaders(),
            responseType: OpenAIChatResponse.self,
        )
        return response.toGatewayResponse()
    }

    /// Run a structured-output completion.
    public func completeJSON(
        model: String,
        messages: [LLMMessage],
        schema: JSONValue,
        config: CompletionConfig,
    ) async throws -> JSONValue {
        try await completeStructured(model: model, messages: messages, schema: schema, config: config)
            .value
    }

    /// Run a structured-output completion, keeping
    /// the provider's usage, model, finish reason and metadata.
    public func completeStructured(
        model: String,
        messages: [LLMMessage],
        schema: JSONValue,
        config: CompletionConfig,
    ) async throws -> StructuredGatewayResponse {
        if api == .responses {
            return try await responsesStructured(
                model: model, messages: messages, schema: schema, config: config)
        }
        try config.validateReasoning(provider: "openai", messages: messages)
        let capabilities = registry.capabilities(for: model)
        let responseFormat: JSONValue =
            if capabilities.supportsJSONSchema {
                [
                    "type": "json_schema",
                    "json_schema": ["name": "Response", "schema": schema, "strict": true],
                ]
            } else {
                ["type": "json_object"]
            }
        let body = buildRequest(
            model: model,
            messages: messages,
            tools: nil,
            config: config,
            stream: false,
            responseFormat: responseFormat,
        )
        let url = baseURL.appendingPathComponent("chat/completions")
        if let recovery {
            var engine = BufferedRecovery(
                policy: recovery, provider: .openAI, operation: .structured,
            )
            return try await engine.run(
                url: url,
                headers: authHeaders(),
                body: body,
                timeout: client.bufferedRequestTimeout,
                decode: { data, _ in
                    try Self.decodeRecoveryChat(data)
                },
                project: { response in
                    let value = try JSONDecoder().decode(JSONValue.self, from: Data(response.content.utf8))
                    return StructuredGatewayResponse(value: value, response: response)
                },
            )
        }
        let wire = try await client.postJSON(
            url: url,
            body: body,
            headers: authHeaders(),
            responseType: OpenAIChatResponse.self,
        )
        let response = wire.toGatewayResponse()
        let content = response.content
        do {
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(content.utf8))
            return StructuredGatewayResponse(value: value, response: response)
        } catch {
            throw MojenticError.decoding(
                message: "OpenAI returned non-JSON content for structured output: \(content)"
            )
        }
    }

    /// Return only an explicitly registered context limit, without HTTP or inferred profiles.
    public func modelContextWindow(model: String) async throws -> ModelContextWindow? {
        registry.modelContextWindow(model: model)
    }

    /// List models available on the OpenAI account (`/v1/models`).
    public func availableModels() async throws -> [String] {
        let url = baseURL.appendingPathComponent("models")
        let response = try await client.getJSON(
            url: url,
            headers: authHeaders(),
            responseType: OpenAIModelListResponse.self,
        )
        return response.data.map(\.id).sorted()
    }

    /// Stream a completion via SSE; emits normalised
    /// ``GatewayStreamEvent`` values.
    public func stream(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) -> AsyncThrowingStream<GatewayStreamEvent, any Error> {
        if api == .responses {
            return responsesStream(model: model, messages: messages, tools: tools, config: config)
        }
        do { try config.validateReasoning(provider: "openai", messages: messages) } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let body = buildRequest(
            model: model,
            messages: messages,
            tools: tools,
            config: config,
            stream: true,
            responseFormat: config.responseFormat.map(Self.responseFormatPayload),
        )
        return OpenAILegacyStreaming.events(
            transport: lineTransport,
            url: baseURL.appendingPathComponent("chat/completions"),
            body: body,
            headers: authHeaders(),
            parser: OpenAILegacyStreamParser(),
        )
    }

    /// Stream one turn with no tools via SSE and report completion evidence.
    ///
    /// With the Responses API, success requires a completed response without tool
    /// calls. With Chat Completions, it requires `finish_reason: "stop"` and the
    /// `data: [DONE]` marker, and the request asks for usage in the final chunk.
    public func completeStreamEvents(
        model: String,
        messages: [LLMMessage],
        config: CompletionConfig,
    ) -> AsyncStream<CompletionStreamEvent> {
        if api == .responses {
            return responsesStreamEvents(model: model, messages: messages, config: config)
        }
        do { try config.validateReasoning(provider: "openai", messages: messages) } catch {
            return AsyncStream {
                $0.yield(.error(error as? MojenticError ?? .invalidArgument(message: "Invalid reasoning")))
                $0.finish()
            }
        }
        var body = buildRequest(
            model: model,
            messages: messages,
            tools: nil,
            config: config,
            stream: true,
            responseFormat: config.responseFormat.map(Self.responseFormatPayload),
        )
        if case .object(var fields) = body {
            fields["stream_options"] = ["include_usage": true]
            body = .object(fields)
        }
        return CompletionEventStreaming.events(
            transport: lineTransport,
            url: baseURL.appendingPathComponent("chat/completions"),
            body: body,
            headers: authHeaders(),
            parser: OpenAICompletionEventParser(),
        )
    }

    /// Stream tool-capable completions with bounded recovery and typed failures.
    public func streamRecovering(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
    ) -> AsyncThrowingStream<RecoveryGatewayStreamEvent, any Error> {
        if api == .responses, let recovery {
            return responsesStreamRecovering(
                recovery, model: model, messages: messages, tools: tools, config: config)
        }
        guard let recovery else {
            return RecoveryStreamBridge.lift(
                stream(model: model, messages: messages, tools: tools, config: config)
            )
        }
        do { try config.validateReasoning(provider: "openai", messages: messages) } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let body = buildRequest(
            model: model,
            messages: messages,
            tools: tools,
            config: config,
            stream: true,
            responseFormat: config.responseFormat.map(Self.responseFormatPayload),
        )
        return StreamingRecovery.gatewayEvents(
            policy: recovery,
            provider: .openAI,
            url: baseURL.appendingPathComponent("chat/completions"),
            headers: authHeaders(),
            body: body,
            timeout: client.bufferedRequestTimeout,
        )
    }

    /// Stream one turn with recovery, under the success rules of ``completeStreamEvents(model:messages:config:)``.
    public func completeStreamEventsRecovering(
        model: String,
        messages: [LLMMessage],
        config: CompletionConfig,
    ) -> AsyncStream<RecoveryCompletionStreamEvent> {
        if api == .responses, let recovery {
            return responsesStreamEventsRecovering(
                recovery, model: model, messages: messages, config: config)
        }
        guard let recovery else {
            return RecoveryStreamBridge.lift(
                completeStreamEvents(model: model, messages: messages, config: config)
            )
        }
        do { try config.validateReasoning(provider: "openai", messages: messages) } catch {
            return AsyncStream {
                $0.yield(.error(error as? MojenticError ?? .invalidArgument(message: "Invalid reasoning")))
                $0.finish()
            }
        }
        var body = buildRequest(
            model: model,
            messages: messages,
            tools: nil,
            config: config,
            stream: true,
            responseFormat: config.responseFormat.map(Self.responseFormatPayload),
        )
        if case .object(var fields) = body {
            fields["stream_options"] = ["include_usage": true]
            body = .object(fields)
        }
        return StreamingRecovery.completionEvents(
            policy: recovery,
            provider: .openAI,
            url: baseURL.appendingPathComponent("chat/completions"),
            headers: authHeaders(),
            body: body,
            timeout: client.bufferedRequestTimeout,
        )
    }

    // MARK: - Helpers

    /// Map a configured ``ResponseFormat`` onto OpenAI's `response_format` payload.
    static func responseFormatPayload(_ format: ResponseFormat) -> JSONValue {
        switch format {
        case .text: ["type": "text"]
        case .jsonObject: ["type": "json_object"]
        case .jsonSchema(let schema):
            ["type": "json_schema", "json_schema": ["name": "response", "schema": schema]]
        }
    }

    /// Validate recovery responses without changing shared legacy or oMLX decoding.
    private static func decodeRecoveryChat(_ data: Data) throws -> LLMGatewayResponse {
        let wire = try JSONDecoder().decode(OpenAIChatResponse.self, from: data)
        guard wire.choices.count == 1 else {
            throw MojenticError.decoding(message: "Expected one OpenAI completion choice")
        }
        for count in [wire.usage?.promptTokens, wire.usage?.completionTokens, wire.usage?.totalTokens] {
            if let count, count < 0 {
                throw MojenticError.decoding(message: "Invalid OpenAI usage count")
            }
        }
        for call in wire.choices.first?.message.toolCalls ?? [] {
            let arguments = try JSONDecoder().decode(JSONValue.self, from: Data(call.function.arguments.utf8))
            guard !call.function.name.isEmpty, arguments.objectValue != nil else {
                throw MojenticError.decoding(message: "Invalid OpenAI tool call")
            }
        }
        return wire.toGatewayResponse()
    }

    func authHeaders() -> [String: String] {
        ["Authorization": "Bearer \(apiKey)"]
    }

    private func buildRequest(
        model: String,
        messages: [LLMMessage],
        tools: [any LLMTool]?,
        config: CompletionConfig,
        stream: Bool,
        responseFormat: JSONValue?,
    ) -> JSONValue {
        let capabilities = registry.capabilities(for: model)
        var dict: [String: JSONValue] = [
            "model": .string(model), "messages": .array(OpenAIMessageAdapter.adapt(messages)),
            "stream": .bool(stream),
        ]
        if let temperature = config.temperature {
            if let allowed = capabilities.supportedTemperatures {
                if let value = allowed.first {
                    dict["temperature"] = .number(allowed.count == 1 ? value : temperature)
                }
            } else {
                dict["temperature"] = .number(temperature)
            }
        }
        if let topP = config.topP {
            dict["top_p"] = .number(topP)
        }
        if let maxTokens = config.maxTokens {
            dict[capabilities.tokenLimitParameter] = .integer(maxTokens)
        }
        if let effort = config.reasoning {
            dict["reasoning_effort"] = effort.openAIValue
        }
        if let format = responseFormat {
            dict["response_format"] = format
        }
        if let tools, !tools.isEmpty, capabilities.supportsTools {
            dict["tools"] = .array(tools.map { OpenAIMessageAdapter.tool($0.descriptor) })
        }
        for (key, value) in config.extraOptions {
            dict[key] = value
        }
        return .object(dict)
    }
}
