import Foundation
@testable import Mojentic
import Testing

/// What the default OpenAI gateway sends.
@Suite(.serialized)
struct OpenAIResponsesRequestTests {
    static let hello = [LLMMessage.user("hello")]

    private func body(
        _ messages: [LLMMessage] = hello,
        model: String = ResponsesFixture.model,
        tools: [any LLMTool]? = nil,
        config: CompletionConfig = .init()
    ) async throws -> [String: JSONValue] {
        let server = try InProcessHTTPFixture([ResponsesFixture.text("tool_round_3.json")])
        _ = try await server.responsesGateway().complete(
            model: model, messages: messages, tools: tools, config: config)
        #expect(server.paths == ["/responses"])
        return try #require(server.bodies().first)
    }

    private func input(_ messages: [LLMMessage]) async throws -> [JSONValue] {
        try #require(await body(messages)["input"]?.elements)
    }

    // MARK: - API selection

    @Test func everyOperationUsesResponsesByDefault() async throws {
        let server = try InProcessHTTPFixture(["{}"], status: 400)
        try await callEveryOperation(server.responsesGateway(), model: "any-model", config: .init())
        #expect(server.paths == Array(repeating: "/responses", count: 4))
        for body in try server.bodies() { #expect(body["store"] == false) }
        #expect(try server.bodies().map { $0["stream"] } == [nil, nil, true, true])
        for body in try server.bodies() { #expect(body["stream_options"] == nil) }
    }

    @Test func chatCompletionsIsALegacySetting() async throws {
        let server = try InProcessHTTPFixture(["{}"], status: 400)
        let gateway = OpenAIGateway(
            apiKey: "key", api: .chatCompletions, baseURL: server.url, client: server.client)
        try await callEveryOperation(gateway, model: "gpt-6.2-sol", config: .init())
        #expect(server.paths == Array(repeating: "/chat/completions", count: 4))
        for body in try server.bodies() {
            #expect(body["messages"] != nil)
            #expect(body["input"] == nil && body["store"] == nil)
        }
    }

    static let controls: [(CompletionConfig, [String: JSONValue])] = [
        (.init(maxTokens: 12), ["max_output_tokens": 12]),
        (.init(temperature: 0.5), ["temperature": 0.5]),
        (.init(topP: 0.25), ["top_p": 0.25]),
        (.init(reasoning: .disabled), ["reasoning": ["effort": "none"]]),
        (.init(reasoning: .low), ["reasoning": ["effort": "low"]]),
        (.init(reasoning: .medium), ["reasoning": ["effort": "medium"]]),
        (.init(reasoning: .high), ["reasoning": ["effort": "high"]]),
        (.init(reasoning: .xhigh), ["reasoning": ["effort": "xhigh"]]),
        (.init(responseFormat: .text), ["text": ["format": ["type": "text"]]]),
        (.init(responseFormat: .jsonObject), ["text": ["format": ["type": "json_object"]]]),
        (
            .init(responseFormat: .jsonSchema(["type": "object"])),
            [
                "text": [
                    "format": [
                        "type": "json_schema", "name": "response", "schema": ["type": "object"],
                        "strict": false,
                    ]
                ]
            ]
        ),
    ]

    @Test(arguments: controls)
    func eachControlAddsOneField(_ config: CompletionConfig, fields: [String: JSONValue]) async throws {
        let expected = try await body().merging(fields) { _, new in new }
        #expect(try await body(config: config) == expected)
        // The registry lists these models with other limits; this path does not use it.
        for model in ["o1", "gpt-3.5-turbo", "not-a-known-model"] {
            let sent = try await body(model: model, config: config)
            #expect(sent == expected.merging(["model": .string(model)]) { _, new in new })
        }
    }

    @Test func providerOverridesCannotTurnOnStorage() async throws {
        let sent = try await body(
            config: .init(
                maxTokens: 5,
                numCtx: 4096,
                extraOptions: ["store": true, "max_output_tokens": 9, "prompt_cache_key": "k"]))
        #expect(sent["store"] == false)
        #expect(sent["max_output_tokens"] == 9)
        #expect(sent["prompt_cache_key"] == "k")
        #expect(sent.keys.allSatisfy { !$0.contains("ctx") })
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func toolsAreFlatAndStateStrict(_ strict: Bool?) async throws {
        struct Plain: LLMTool {
            let descriptor: ToolDescriptor
            func execute(arguments _: JSONValue) async throws -> JSONValue { .null }
        }
        let tool = Plain(
            descriptor: .init(name: "n", description: "d", parameters: ["type": "object"], strict: strict))
        #expect(
            try await body(tools: [tool])["tools"] == [
                [
                    "type": "function", "name": "n", "description": "d", "parameters": ["type": "object"],
                    "strict": .bool(strict ?? false),
                ]
            ])
        let legacy = OpenAIMessageAdapter.tool(tool.descriptor).objectValue?["function"]?.objectValue
        #expect(legacy?["strict"] == strict.map(JSONValue.bool))
    }

    // MARK: - Failures before dispatch

    @Test(arguments: OpenAIAPI.allCases)
    func controlsWithoutAnEquivalentAreNotSent(_ api: OpenAIAPI) async throws {
        let server = try InProcessHTTPFixture(["{}"], status: 400)
        let gateway = OpenAIGateway(apiKey: "key", api: api, baseURL: server.url, client: server.client)
        try await callEveryOperation(gateway, model: "m", config: .init(reasoning: .enabled))
        let profile = ReasoningProfile(supportedEfforts: [.high], supportsHistory: true)
        try await callEveryOperation(
            gateway, model: "m", config: .init(reasoning: .high, reasoningProfile: profile))
        try await callEveryOperation(
            gateway, model: "m", messages: [.user("a"), .assistant("b", thinking: "c")], config: .init())
        #expect(server.requests.withLock { $0.isEmpty })

        try await callEveryOperation(gateway, model: "m", config: .init(retainThinking: true))
        #expect(server.requests.withLock { $0.count } == (api == .responses ? 4 : 0))
    }

    @Test(arguments: [nil, "", .null, 7] as [JSONValue?])
    func retainedReasoningWithoutItsEncryptedContentIsNotSent(_ content: JSONValue?) async throws {
        let server = try InProcessHTTPFixture(["{}"], status: 400)
        var item: [String: JSONValue] = ["type": "reasoning", "id": "rs_1"]
        item["encrypted_content"] = content
        let message = LLMMessage.assistant("b", thinking: nil, nativeItems: Self.items([.object(item)]))
        let history = [LLMMessage.user("a"), message]
        try await callEveryOperation(
            server.responsesGateway(), model: "m", messages: history, config: .init())
        await #expect(throws: MojenticError.self) {
            _ = try await server.responsesGateway().complete(
                model: "m", messages: history, tools: nil, config: .init())
        }
        #expect(server.requests.withLock { $0.isEmpty })
    }

    // MARK: - Messages

    @Test func textMessagesKeepTheirOrderAndRoles() async throws {
        #expect(
            try await input([.system("s"), .user("u"), .assistant("a"), .user("v")]) == [
                ["role": "system", "content": "s"], ["role": "user", "content": "u"],
                ["role": "assistant", "content": "a"], ["role": "user", "content": "v"],
            ])
    }

    @Test func imagesAreSentAsTheCapturedRequestHasThem() async throws {
        let captured = try ResponsesFixture.input("image")
        let parts = try #require(captured.first?.objectValue?["content"]?.elements)
        let address = try #require(parts.last?.objectValue?["image_url"]?.stringValue)
        let image = ImageContent(
            base64: address.replacingOccurrences(of: "data:image/png;base64,", with: ""),
            mimeType: "image/png")
        #expect(try await input([.user(text: "What colour is this pixel?", images: [image])]) == captured)

        let remote = try ImageContent(url: #require(URL(string: "https://example.com/a.png")), detail: "low")
        #expect(
            try await input([.user(text: "", images: [remote])]) == [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_image", "image_url": "https://example.com/a.png", "detail": "low",
                        ]
                    ],
                ]
            ])
    }

    @Test func anAssistantTurnWithoutNativeItemsIsRebuilt() async throws {
        let calls = [
            LLMToolCall(id: "c1", name: "n", arguments: ["a": 1]),
            LLMToolCall(id: "c2", name: "m", arguments: [:]),
        ]
        let history: [LLMMessage] = [
            .user("u"), .assistant("text", toolCalls: calls), .tool(callId: "c1", content: "1"),
            .tool(callId: "c2", content: "2"), .assistant(toolCalls: [calls[1]]),
            .tool(callId: "c2", content: "3"),
        ]
        func call(_ id: String, _ name: String, _ arguments: String) -> JSONValue {
            [
                "type": "function_call", "call_id": .string(id), "name": .string(name),
                "arguments": .string(arguments),
            ]
        }
        let result: (String, String) -> JSONValue = { id, output in
            ["type": "function_call_output", "call_id": .string(id), "output": .string(output)]
        }
        #expect(
            try await input(history) == [
                ["role": "user", "content": "u"], ["role": "assistant", "content": "text"],
                call("c1", "n", #"{"a":1}"#), call("c2", "m", "{}"), result("c1", "1"), result("c2", "2"),
                call("c2", "m", "{}"), result("c2", "3"),
            ])
    }

    @Test func nativeItemsReplaceTheTurnWhateverTheModel() async throws {
        let items: [JSONValue] = [
            ["type": "reasoning", "encrypted_content": "e", "future": ["x": nil]], ["type": "not_known_yet"],
        ]
        let call = LLMToolCall(id: "ignored", name: "n", arguments: [:])
        let message = LLMMessage.assistant(
            "ignored", toolCalls: [call], thinking: nil, nativeItems: Self.items(items, model: "older-model"))
        #expect(try await input([.user("u"), message]) == [["role": "user", "content": "u"]] + items)
    }

    @Test func nativeItemsOfAnotherAPIAreIgnored() async throws {
        let message = LLMMessage.assistant(
            "text",
            thinking: nil,
            nativeItems: NativeItems(api: "another_api", model: "m", items: [["type": "reasoning"]]))
        #expect(try await input([message]) == [["role": "assistant", "content": "text"]])
    }

    static func items(_ items: [JSONValue], model: String = ResponsesFixture.model) -> NativeItems {
        NativeItems(api: "openai_responses", model: model, items: items)
    }
}
