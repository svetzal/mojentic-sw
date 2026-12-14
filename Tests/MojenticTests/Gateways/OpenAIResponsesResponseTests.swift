import Foundation
@testable import Mojentic
import Testing

/// How the default OpenAI gateway reads a buffered response.
@Suite(.serialized)
struct OpenAIResponsesResponseTests {
    private func complete(_ body: String) async throws -> LLMGatewayResponse {
        let server = try InProcessHTTPFixture([body])
        return try await server.responsesGateway().complete(
            model: "requested", messages: [.user("hello")], tools: nil, config: .init())
    }

    private func structured(_ body: String) async throws -> StructuredGatewayResponse {
        let server = try InProcessHTTPFixture([body])
        return try await server.responsesGateway().completeStructured(
            model: "requested", messages: [.user("hello")], schema: ["type": "object"], config: .init())
    }

    @Test func aToolRoundHasCallsItemsUsageAndMetadata() async throws {
        let response = try await complete(ResponsesFixture.text("tool_round_1.json"))
        let captured = try ResponsesFixture.object("tool_round_1")
        #expect(
            response.toolCalls == [
                LLMToolCall(
                    id: "call_4c3828fa53454954ab4c1c23b7954516",
                    name: "lookup_balance",
                    arguments: ["account": 1153])
            ])
        #expect(response.finishReason == .toolCalls)
        #expect(response.content.isEmpty && response.thinking == nil)
        #expect(response.providerModel == "gpt-6.2-sol")
        let usage = try #require(captured["usage"]?.objectValue)
        #expect(response.usage?.promptTokens == usage["input_tokens"]?.intValue)
        #expect(response.usage?.completionTokens == usage["output_tokens"]?.intValue)
        #expect(response.usage?.totalTokens == usage["total_tokens"]?.intValue)
        // The details, reasoning tokens included, have no typed field.
        #expect(
            response.metadata == [
                "id": captured["id"] ?? .null, "status": "completed", "usage": .object(usage),
            ])
        #expect(
            try response.nativeItems
                == NativeItems(
                    api: "openai_responses",
                    model: "requested",
                    items: ResponsesFixture.output("tool_round_1")))
    }

    @Test func textOfEveryMessageIsJoined() async throws {
        let part: (String) -> JSONValue = { text in
            ["type": "message", "content": [["type": "output_text", "text": .string(text)]]]
        }
        let body = try ResponsesFixture.response(changing: [
            "output": [part("one "), ["type": "not_known_yet"], part("two")]
        ])
        let response = try await complete(body)
        #expect(response.content == "one two")
        #expect(response.finishReason == .stop)
    }

    @Test func unfinishedResponsesKeepTheirReasonAndReturnNoCall() async throws {
        let truncated = try await complete(ResponsesFixture.text("truncated.json"))
        #expect(truncated.finishReason == .length)
        #expect(truncated.content.isEmpty)
        #expect(truncated.metadata?["incomplete_details"] == ["reason": "max_output_tokens"])

        let withCall = try await complete(ResponsesFixture.incompleteCall())
        #expect(withCall.finishReason == .length)
        #expect(withCall.toolCalls.isEmpty)

        let filtered = try await complete(
            ResponsesFixture.response(changing: [
                "status": "incomplete", "incomplete_details": ["reason": "content_filter"],
            ]))
        #expect(filtered.finishReason == .contentFilter)
        let unknown = try await complete(
            ResponsesFixture.response(changing: [
                "status": "incomplete", "incomplete_details": ["reason": "new_reason"],
            ]))
        #expect(unknown.finishReason == .other)
        #expect(unknown.providerFinishReason == "new_reason")
    }

    /// The refusal is constructed from the documented shape.
    @Test func aRefusalComesBeforeItsToolCalls() async throws {
        let response = try await complete(ResponsesFixture.refusal())
        #expect(response.finishReason == .refusal)
        #expect(response.metadata?["refusal"] == "I cannot help with that.")
        #expect(response.content.isEmpty && response.toolCalls.isEmpty)
    }

    /// The failure is constructed from the documented shape.
    @Test func aFailedResponseIsTheProvidersError() async throws {
        do {
            _ = try await complete(ResponsesFixture.failure())
            Issue.record("Expected the provider's error")
        } catch MojenticError.providerError(let status, let detail) {
            #expect(status == nil)
            #expect(detail.objectValue?["code"] == "server_error")
        }
    }

    static let invalid: [[String: JSONValue]] = [
        ["status": "queued"], ["status": nil], ["status": "incomplete", "incomplete_details": nil],
        ["output": nil], ["output": [["type": "function_call", "name": "n", "arguments": "{}"]]],
        ["output": [["type": "function_call", "call_id": "c", "name": "n", "arguments": "{"]]],
        ["output": [["type": "function_call", "call_id": "c", "name": "n", "arguments": "[1]"]]],
        ["output": [["type": "function_call", "call_id": "c", "name": "n"]]],
    ]

    @Test(arguments: invalid)
    func aMalformedResponseIsADecodingError(_ change: [String: JSONValue]) async throws {
        await expectDecodingError(try ResponsesFixture.response(changing: change))
    }

    @Test func aBodyThatIsNotAnObjectIsADecodingError() async throws {
        for body in ["SENTINEL", "[]"] { await expectDecodingError(body) }
    }

    private func expectDecodingError(_ body: String) async {
        do {
            _ = try await complete(body)
            Issue.record("Expected a decoding error")
        } catch MojenticError.decoding(let message) {
            #expect(!message.contains("SENTINEL"))
        } catch { Issue.record("Unexpected \(type(of: error))") }
    }

    /// The request succeeded, so the only signs are the metadata and one warning.
    @Test func removedReasoningIsReportedWithoutARetry() async throws {
        _ = RequestFidelityLogCapture.install
        let server = try InProcessHTTPFixture([ResponsesFixture.text("reasoning_removed.json")])
        let removed = try #require(ResponsesFixture.object("reasoning_removed")["input_transformations"])
        let before = RequestFidelityLogCapture.entries.withLock { $0.count }
        let response = try await RequestFidelityLogCapture.$recording.withValue(true) {
            try await server.responsesGateway().complete(
                model: ResponsesFixture.model, messages: [.user("hello")], tools: nil, config: .init())
        }
        #expect(response.finishReason == .toolCalls)
        #expect(response.metadata?["input_transformations"] == removed)
        #expect(server.requests.withLock { $0.count } == 1)
        let logged = RequestFidelityLogCapture.entries.withLock { Array($0.dropFirst(before)) }
        #expect(logged.map(\.level) == [.warning])
        #expect(logged.first?.message.contains("input_transformations") == true)
        #expect(logged.allSatisfy { !$0.message.contains("rs_") })
    }

    // MARK: - Structured output

    @Test func structuredOutputSendsAnOrdinarySchemaAndReturnsTheObject() async throws {
        let captured = try ResponsesFixture.object("structured.request")
        let format = try #require(captured["text"]?.objectValue?["format"]?.objectValue)
        let server = try InProcessHTTPFixture([ResponsesFixture.text("structured.json")])
        let result = try await server.responsesGateway().completeStructured(
            model: ResponsesFixture.model,
            messages: [.user("Capital of Canada")],
            schema: #require(format["schema"]),
            config: .init(maxTokens: 2000))
        #expect(result.value.objectValue?["city"] == "Ottawa")
        #expect(result.response.finishReason == .stop)
        #expect(
            try server.bodies().first
                == captured.merging(["input": [["role": "user", "content": "Capital of Canada"]]]) { $1 })
    }

    @Test func structuredOutputUsesTheLastMessageOnly() async throws {
        let part: (String) -> JSONValue = { text in
            ["type": "message", "content": [["type": "output_text", "text": .string(text)]]]
        }
        let body = try ResponsesFixture.response(changing: [
            "output": [part("Let me think."), part(#"{"a":1}"#)]
        ])
        #expect(try await structured(body).value == ["a": 1])
    }

    @Test func unfinishedStructuredOutputIsIncompleteAndNotInvalidJSON() async throws {
        let bodies = try [
            ("refusal", ResponsesFixture.refusal()), ("length", ResponsesFixture.text("truncated.json")),
        ]
        for (reason, body) in bodies {
            do {
                _ = try await structured(body)
                Issue.record("Expected an incomplete completion")
            } catch MojenticError.incompleteCompletion(let evidence) {
                #expect(evidence.finishReason == reason)
                #expect(evidence.nativeItems == nil)
            }
        }
    }

    @Test func structuredTextThatIsNotJSONIsADecodingErrorWithoutTheText() async throws {
        do {
            _ = try await structured(ResponsesFixture.text("tool_round_3.json"))
            Issue.record("Expected a decoding error")
        } catch MojenticError.decoding(let message) { #expect(!message.contains("Balance")) }
    }
}
