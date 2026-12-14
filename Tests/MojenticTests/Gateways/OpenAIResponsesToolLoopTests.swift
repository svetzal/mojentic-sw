import Foundation
@testable import Mojentic
import Testing

/// Reasoning continues between requests only if every item returns unchanged and in order.
@Suite(.serialized)
struct OpenAIResponsesToolLoopTests {
    static let rounds = ["tool_round_1", "tool_round_2", "tool_round_3"]

    /// The captured requests also asked for a reasoning summary.
    static func config(retain: Bool = false) -> CompletionConfig {
        CompletionConfig(
            maxTokens: 6000,
            retainThinking: retain,
            extraOptions: ["reasoning": ["effort": "high", "summary": "auto"]])
    }

    static func bodies(streaming: Bool) throws -> [String] {
        try rounds.map { round in
            let body = try ResponsesFixture.text(round + ".json")
            return streaming ? try ResponsesFixture.terminal(body) : body
        }
    }

    private func run(
        _ server: InProcessHTTPFixture, streaming: Bool, recovering: Bool = false, tool: LookupBalance
    ) async throws -> LLMResponse {
        let policy = recovering ? recoveryPolicy(RecoveryRecorder()) : nil
        let broker = LLMBroker(gateway: server.responsesGateway(policy))
        let messages = try [LLMMessage.user(ResponsesFixture.question())]
        guard streaming else {
            return try await broker.complete(
                model: ResponsesFixture.model, messages: messages, tools: [tool], config: Self.config())
        }
        var final: LLMResponse?
        for try await event in broker.stream(
            model: ResponsesFixture.model, messages: messages, tools: [tool], config: Self.config())
        {
            if case .done(let response) = event { final = response }
        }
        return try #require(final)
    }

    @Test(arguments: [false, true], [false, true])
    func eachRequestRepeatsEveryEarlierItem(streaming: Bool, recovering: Bool) async throws {
        let server = try InProcessHTTPFixture(Self.bodies(streaming: streaming))
        let tool = LookupBalance()
        let response = try await run(server, streaming: streaming, recovering: recovering, tool: tool)
        var expected = try Self.rounds.map { try ResponsesFixture.object($0 + ".request") }
        if streaming { for index in expected.indices { expected[index]["stream"] = true } }
        #expect(try server.bodies() == expected)
        #expect(tool.lookups.withLock { $0 } == [["account": 1153], ["account": 857]])
        #expect(response.content.contains("90,017 cents") == !streaming)
        #expect(response.finishReason == .stop)
        #expect(response.retainedMessages.isEmpty)
    }

    /// Proves that the comparison above fails for each loss that the API would hide.
    @Test func theComparisonDetectsEachLostMovedOrChangedItem() throws {
        let captured = try ResponsesFixture.input("tool_round_3")
        let output = try ResponsesFixture.output("tool_round_1")
        let message = LLMMessage.assistant(
            nil, thinking: nil, nativeItems: OpenAIResponsesRequestTests.items(output))
        func input(_ items: [JSONValue]) throws -> [JSONValue] {
            var edited = message
            edited.nativeItems = OpenAIResponsesRequestTests.items(items)
            let body = OpenAIResponses.requestBody(
                model: "m",
                messages: try [.user(ResponsesFixture.question()), edited],
                tools: nil,
                config: .init(),
                responseFormat: nil,
                stream: false)
            return try #require(body.objectValue?["input"]?.elements)
        }
        let prefix = Array(captured.prefix(3))
        #expect(try input(output) == prefix)
        #expect(try input(output.reversed()) != prefix)
        for index in output.indices {
            var removed = output
            removed.remove(at: index)
            #expect(try input(removed) != prefix)
            for key in try #require(output[index].objectValue).keys {
                var fields = try #require(output[index].objectValue)
                fields[key] = "changed"
                var changed = output
                changed[index] = .object(fields)
                #expect(try input(changed) != prefix)
            }
        }
    }

    @Test(arguments: [false, true])
    func unknownItemsReturnUnchanged(streaming: Bool) async throws {
        let items =
            try ResponsesFixture.output("tool_round_1") + [["type": "not_known_yet", "x": [nil, 1.5]]]
        let first = try ResponsesFixture.response("tool_round_1", changing: ["output": .array(items)])
        let replies = try [first, ResponsesFixture.text("tool_round_3.json")]
        let server = try InProcessHTTPFixture(
            streaming ? replies.map(ResponsesFixture.terminal) : replies)
        _ = try await run(server, streaming: streaming, tool: LookupBalance())
        let input = try #require(server.bodies().last?["input"]?.elements)
        #expect(Array(input.dropFirst().prefix(items.count)) == items)
    }

    @Test(arguments: [false, true])
    func anIncompleteCallIsNotRun(streaming: Bool) async throws {
        let body = try ResponsesFixture.incompleteCall()
        let server = try InProcessHTTPFixture([streaming ? ResponsesFixture.terminal(body) : body])
        let tool = LookupBalance()
        if streaming {
            await #expect(throws: MojenticError.self) {
                _ = try await run(server, streaming: true, tool: tool)
            }
        } else {
            let response = try await run(server, streaming: false, tool: tool)
            #expect(response.finishReason == .length)
            #expect(response.metadata?["incomplete_details"] == ["reason": "max_output_tokens"])
        }
        #expect(tool.lookups.withLock { $0.isEmpty })
        #expect(server.requests.withLock { $0.count } == 1)
    }

    // MARK: - Sessions

    private func session(_ server: InProcessHTTPFixture, retain: Bool) -> ChatSession {
        ChatSession(
            broker: LLMBroker(gateway: server.responsesGateway()),
            model: ResponsesFixture.model,
            tools: [LookupBalance()],
            config: Self.config(retain: retain))
    }

    @Test(arguments: [false, true], [false, true])
    func aSessionKeepsTheWholeTurnOnlyWhenAsked(streaming: Bool, retain: Bool) async throws {
        let bodies = try Self.bodies(streaming: streaming)
        let server = try InProcessHTTPFixture(bodies + [bodies[2]])
        let session = session(server, retain: retain)
        for text in [try ResponsesFixture.question(), "Thanks"] {
            if streaming {
                for try await _ in session.stream(text) {}
            } else {
                _ = try await session.send(text)
            }
        }
        let answer = try ResponsesFixture.output("tool_round_3")
        // The stream fixtures here have a terminal event only, so the session has no text to keep.
        let spoken: [JSONValue] =
            streaming ? [] : [["role": "assistant", "content": .string(try Self.text(of: answer))]]
        let expected =
            try retain
            ? ResponsesFixture.input("tool_round_3") + answer
            : ResponsesFixture.input("tool_round_1") + spoken
        let sent = try #require(server.bodies().last?["input"]?.elements)
        #expect(sent == expected + [["role": "user", "content": "Thanks"]])
    }

    private static func text(of output: [JSONValue]) throws -> String {
        let parts = output.last?.objectValue?["content"]?.elements
        return try #require(parts?.first?.objectValue?["text"]?.stringValue)
    }

    @Test(arguments: [false, true])
    func anUnfinishedTurnDoesNotEnterARetainedHistory(streaming: Bool) async throws {
        let body = try ResponsesFixture.text("truncated.json")
        let server = try InProcessHTTPFixture([streaming ? ResponsesFixture.terminal(body) : body])
        let session = session(server, retain: true)
        await #expect(throws: MojenticError.self) {
            if streaming {
                for try await _ in session.stream("hello") {}
            } else {
                _ = try await session.send("hello")
            }
        }
        #expect(await session.messages().isEmpty)
    }

    /// A saved conversation must be able to continue.
    @Test func nativeItemsSurviveEncodingAndOldMessagesStillDecode() throws {
        let items = try OpenAIResponsesRequestTests.items(ResponsesFixture.output("tool_round_1"))
        let message = LLMMessage.assistant("a", thinking: nil, nativeItems: items)
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(LLMMessage.self, from: data) == message)
        let old = Data(#"{"role":"assistant","content":"a"}"#.utf8)
        #expect(try JSONDecoder().decode(LLMMessage.self, from: old) == .assistant("a"))
    }
}
