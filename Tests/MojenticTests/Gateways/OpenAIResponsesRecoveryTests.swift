import Foundation
@testable import Mojentic
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Recovery over the Responses format: what can be sent again, and what is private.
@Suite(.serialized)
struct OpenAIResponsesRecoveryTests {
    static let sentinel = "SENTINEL-ENCRYPTED"

    private static var history: [LLMMessage] {
        get throws {
            let call = LLMToolCall(
                id: "call_4c3828fa53454954ab4c1c23b7954516", name: "n", arguments: ["account": 1153])
            return try [
                .user("hello"),
                .assistant(
                    nil,
                    toolCalls: [call],
                    thinking: nil,
                    nativeItems: OpenAIResponsesRequestTests.items(ResponsesFixture.output("tool_round_1"))),
                .tool(callId: call.id ?? "", content: "1"),
            ]
        }
    }

    private static func replies(_ bodies: String...) -> [RecoveryReply] {
        [RecoveryReply(status: 503, body: "{}")] + bodies.map { RecoveryReply(body: $0) }
    }

    @Test func aRetrySendsAnIdenticalBody() async throws {
        let answer = try ResponsesFixture.text("tool_round_3.json")
        let buffered = try InProcessHTTPFixture(replies: Self.replies(answer))
        let response = try await buffered.responsesGateway(recoveryPolicy(RecoveryRecorder())).complete(
            model: ResponsesFixture.model, messages: Self.history, tools: nil, config: .init())
        #expect(response.finishReason == .stop)

        let streamed = try InProcessHTTPFixture(replies: Self.replies(ResponsesFixture.terminal(answer)))
        for try await _ in streamed.responsesGateway(recoveryPolicy(RecoveryRecorder())).streamRecovering(
            model: ResponsesFixture.model, messages: try Self.history, tools: nil, config: .init())
        {}

        for server in [buffered, streamed] {
            let bodies = server.requests.withLock { $0 }
            #expect(bodies.count == 2)
            #expect(bodies.first == bodies.last)
            let input = try #require(server.bodies().last?["input"]?.elements)
            #expect(try Array(input.dropFirst().prefix(2)) == ResponsesFixture.output("tool_round_1"))
        }
    }

    @Test(arguments: [
        (ResponsesFixture.event("response.reasoning_summary_text.delta", ["delta": "a"]), 2),
        (ResponsesFixture.event("response.not_known_yet", ["delta": "a"]), 2),
        (ResponsesFixture.event("response.output_text.delta", ["delta": "a"]), 1),
        (ResponsesFixture.event("response.function_call_arguments.delta", ["delta": "{"]), 1),
    ])
    func outputThatArrivedIsNotRequestedAgain(_ event: String, requests: Int) async throws {
        for mode in [ResponsesStreamMode.gatewayRecovering, .eventsRecovering] {
            let answer = try ResponsesFixture.terminal(ResponsesFixture.text("tool_round_3.json"))
            let server = try InProcessHTTPFixture(replies: [
                RecoveryReply(body: event, truncated: true), RecoveryReply(body: answer),
            ])
            let result = try await playResponses(server, mode, attempts: 2)
            #expect(server.requests.withLock { $0.count } == requests)
            #expect((result.failure == nil) == (requests == 2))
            if requests == 1 {
                let failure = try #require(result.failure as? RecoveryError)
                #expect(failure.outcome == .interrupted)
            }
        }
    }

    @Test func aReceivedToolCallIsObservedButNotDelivered() async throws {
        let body = try ResponsesFixture.text("stream_tool_call.sse")
            .components(separatedBy: "event: response.completed")[0]
        let server = try InProcessHTTPFixture(replies: [RecoveryReply(body: body, truncated: true)])
        let result = try await playResponses(server, .gatewayRecovering, attempts: 2)
        let progress = try #require((result.failure as? RecoveryError)?.failure.progress)
        #expect(progress.observed.completedToolCalls == 1)
        #expect(progress.observed.toolFragments == 6)
        #expect(progress.delivered == RecoverySemanticProgress())
        #expect(result.calls.isEmpty)
    }

    @Test func bufferedFailuresAreTypedAndCountWhatArrived() async throws {
        let bodies = try [
            (ResponsesFixture.text("truncated.json"), RecoveryCategory.protocolFailure, 0),
            (ResponsesFixture.incompleteCall(), .protocolFailure, 1),
            (ResponsesFixture.failure(), .providerResponse, 0),
        ]
        for (body, category, calls) in bodies {
            let server = try InProcessHTTPFixture([body])
            let failure = try await recoveryFailure {
                _ = try await server.responsesGateway(recoveryPolicy(RecoveryRecorder())).complete(
                    model: ResponsesFixture.model, messages: [.user("hello")], tools: nil, config: .init())
            }
            #expect(failure.failure.category == category)
            #expect(failure.failure.provider == .openAI)
            #expect(failure.failure.progress.observed.completedToolCalls == calls)
            #expect(failure.failure.progress.delivered == RecoverySemanticProgress())
            #expect(server.requests.withLock { $0.count } == 1)
        }
    }

    @Test func aRejectionCarriesItsAllowedCodeOnly() async throws {
        for (code, expected) in [("model_not_found", "model_not_found"), ("invalid_encrypted_content", nil)] {
            let body = #"{"error":{"code":"\#(code)","message":"\#(Self.sentinel)"}}"#
            let server = try InProcessHTTPFixture([body], status: 400)
            let failure = try await recoveryFailure {
                _ = try await server.responsesGateway(recoveryPolicy(RecoveryRecorder())).complete(
                    model: ResponsesFixture.model, messages: [.user("hello")], tools: nil, config: .init())
            }
            #expect(failure.failure.status == 400)
            #expect(failure.failure.providerCode == expected)
            #expect(!String(describing: failure).contains(Self.sentinel))
            #expect(server.requests.withLock { $0.count } == 1)
        }
    }

    @Test func cancellationReportsTheBodyThatArrived() async throws {
        let body = try ResponsesFixture.text("tool_round_1.json")
        let server = try InProcessHTTPFixture(replies: [RecoveryReply(body: body)])
        let task = RecoveryLocked<Task<Void, any Error>?>(nil)
        var policy = recoveryPolicy(RecoveryRecorder())
        let observe = policy.wireObserver
        let received = RecoveryLocked(0)
        policy.wireObserver = { event in
            try observe?(event)
            if case .body(_, let data) = event {
                received.withLock { $0 += data.count }
                if received.withLock({ $0 }) == body.utf8.count { task.withLock { $0?.cancel() } }
            }
        }
        let gateway = server.responsesGateway(policy)
        let start = AsyncStream<Void>.makeStream()
        let running = Task {
            for await _ in start.stream {}
            _ = try await gateway.complete(
                model: ResponsesFixture.model, messages: [.user("hello")], tools: nil, config: .init())
        }
        task.withLock { $0 = running }
        start.continuation.finish()
        let failure = try await recoveryFailure { try await running.value }
        #expect(failure.outcome == .cancelled)
        #expect(failure.failure.progress.observed.completedToolCalls == 1)
        #expect(failure.failure.progress.delivered == RecoverySemanticProgress())
    }

    // MARK: - Private evidence

    @Test(arguments: OpenAIAPI.allCases, [false, true])
    func tracesNameTheAPIAndOmitNativeItems(_ api: OpenAIAPI, streaming: Bool) async throws {
        let bodies = try OpenAIResponsesToolLoopTests.bodies(streaming: streaming)
        let chat =
            #"{"choices":[{"message":{"content":"a"},"delta":{"content":"a"},"finish_reason":"stop"}]}"#
        let server = try InProcessHTTPFixture(
            api == .responses ? bodies : [streaming ? "data: \(chat)\n\ndata: [DONE]\n\n" : chat])
        let gateway = OpenAIGateway(apiKey: "key", api: api, baseURL: server.url, client: server.client)
        let store = EventStore()
        let broker = LLMBroker(gateway: gateway, tracer: EventStoreTracer(store: store))
        let tools = [LookupBalance()]
        if streaming {
            for try await _ in broker.stream(model: "m", messages: try Self.history, tools: tools) {}
        } else {
            _ = try await broker.complete(model: "m", messages: try Self.history, tools: tools)
        }
        await expectPrivateTraces(store, api: api, calls: api == .responses ? 3 : 1)
    }

    @Test func singleTurnAndStructuredTracesNameTheAPIToo() async throws {
        let answer = try ResponsesFixture.text("structured.json")
        let store = EventStore()
        for streaming in [false, true] {
            let server = try InProcessHTTPFixture([streaming ? ResponsesFixture.terminal(answer) : answer])
            let broker = LLMBroker(
                gateway: server.responsesGateway(), tracer: EventStoreTracer(store: store))
            if streaming {
                for await _ in broker.generateStreamEvents(model: "m", messages: try Self.history) {}
                for await _ in broker.generateRecoveryStreamEvents(model: "m", messages: try Self.history) {}
            } else {
                _ = try await broker.completeJSON(
                    model: "m", messages: Self.history, responseType: City.self)
            }
        }
        await expectPrivateTraces(store, api: .responses, calls: 3)
    }

    private struct City: Codable, Sendable, JSONSchemaProviding {
        let city: String
        static let jsonSchema: JSONValue = ["type": "object"]
    }

    private func expectPrivateTraces(_ store: EventStore, api: OpenAIAPI, calls: Int) async {
        let events = await store.allEvents()
        let metadata = events.compactMap { event -> JSONValue? in
            switch event {
            case .llmCall(let payload): payload.metadata?["api"] ?? .null
            case .llmResponse(let payload): payload.metadata?["api"] ?? .null
            default: nil
            }
        }
        #expect(metadata == Array(repeating: .string(api.rawValue), count: calls * 2))
        let stored = (try? JSONEncoder().encode(events)).flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
        #expect(!stored.isEmpty && !stored.contains("encrypted-placeholder"))
    }

    @Test func formattingLogsAndErrorsOmitNativeItems() async throws {
        _ = RequestFidelityLogCapture.install
        let reasoning: JSONValue = ["type": "reasoning", "encrypted_content": .string(Self.sentinel)]
        let items = OpenAIResponsesRequestTests.items([reasoning])
        let values: [Any] = [
            items, LLMMessage.assistant("a", thinking: nil, nativeItems: items),
            LLMGatewayResponse(content: "a", nativeItems: items),
        ]
        var evidence = CompletionEvidence()
        evidence.nativeItems = items
        for value in values + [evidence] {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [String(describing: value), String(reflecting: value), dumped] {
                #expect(!text.contains(Self.sentinel))
            }
        }
        #expect(String(describing: items) == "Native items (openai_responses, 1)")

        let before = RequestFidelityLogCapture.entries.withLock { $0.count }
        let bodies = try [
            ResponsesFixture.terminal(
                ResponsesFixture.response("truncated", changing: ["output": [reasoning]])),
            ResponsesFixture.event("response.output_item.done", ["item": reasoning]),
        ]
        try await RequestFidelityLogCapture.$recording.withValue(true) {
            for body in bodies {
                for mode in ResponsesStreamMode.allCases {
                    let result = try await playResponses(InProcessHTTPFixture([body]), mode)
                    let failure = try #require(result.failure)
                    #expect(!String(describing: failure).contains(Self.sentinel))
                    #expect(!String(reflecting: failure).contains(Self.sentinel))
                }
            }
        }
        let logged = RequestFidelityLogCapture.entries.withLock { Array($0.dropFirst(before)) }
        #expect(logged.allSatisfy { !$0.message.contains(Self.sentinel) })
    }

    @Test func otherGatewaysSendNoNativeItems() async throws {
        let server = try InProcessHTTPFixture(["{}"], status: 400)
        var gateways: [any LLMGateway] = [
            OpenAIGateway(apiKey: "k", api: .chatCompletions, baseURL: server.url, client: server.client),
            OllamaGateway(baseURL: server.url, client: server.client),
            OMLXGateway(
                configuration: .init(host: server.url, apiKey: nil),
                transport: server.client,
                lineTransport: server),
        ]
        #if anthropic
            gateways.append(AnthropicGateway(apiKey: "k", baseURL: server.url, client: server.client))
        #endif
        for gateway in gateways {
            _ = try? await gateway.complete(
                model: "m", messages: Self.history, tools: nil, config: .init())
        }
        let bodies = server.texts
        #expect(bodies.count == gateways.count)
        for body in bodies {
            #expect(!body.contains("encrypted") && !body.contains("nativeItems"))
            #expect(body.contains("1153"), "The portable tool call is still sent")
        }
    }
}
