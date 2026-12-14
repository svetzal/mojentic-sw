import Foundation
@testable import Mojentic
import Testing

/// Both streaming APIs over the Responses event format, with and without recovery.
@Suite(DeterministicStreamTime(), .serialized)
struct OpenAIResponsesStreamTests {
    private func play(
        _ body: String, _ mode: ResponsesStreamMode, splitAt: Int? = nil, truncated: Bool = false
    ) async throws -> ResponsesStreamResult {
        let reply = RecoveryReply(body: body, truncated: truncated, splitAt: splitAt)
        let server = try InProcessHTTPFixture(replies: [reply])
        let result = try await playResponses(server, mode)
        #expect(server.requests.withLock { $0.count } == 1)
        #expect(try server.bodies().first?["stream"] == true)
        return result
    }

    private static func delta(_ text: String) -> String {
        ResponsesFixture.event("response.output_text.delta", ["delta": .string(text)])
    }

    private static func arguments(_ text: String) -> String {
        ResponsesFixture.event("response.function_call_arguments.delta", ["delta": .string(text)])
    }

    private static func answer() throws -> String {
        try ResponsesFixture.terminal(ResponsesFixture.text("tool_round_3.json"))
    }

    /// The response in the terminal event of a captured stream.
    private static func final(_ name: String) throws -> [String: JSONValue] {
        let line = try ResponsesFixture.text(name + ".sse").split(separator: "\n").last
        let event = try ResponsesFixture.parsed(String(#require(line).dropFirst("data: ".count)))
        return try #require(event["response"]?.objectValue)
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func aTextStreamEndsWithItsTerminalEvent(_ mode: ResponsesStreamMode) async throws {
        let body = try ResponsesFixture.text("stream_text.sse")
        let final = try Self.final("stream_text")
        for split in [nil, 1, 7, 4096] as [Int?] {
            let result = try await play(body, mode, splitAt: split)
            #expect(!result.content.isEmpty)
            #expect(result.failure == nil)
            let evidence = try #require(result.evidence)
            #expect(evidence.finishReason == "stop")
            #expect(evidence.usage == Usage(promptTokens: 12, completionTokens: 12, totalTokens: 24))
            #expect(evidence.providerModel == "gpt-6.2-sol")
            #expect(evidence.metadata?["id"] == final["id"])
            #expect(evidence.metadata?["usage"] == final["usage"])
            #expect(evidence.nativeItems?.items == final["output"]?.elements)
        }
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func eventsThatCarryNoOutputAreIgnored(_ mode: ResponsesStreamMode) async throws {
        let body =
            try ": comment\n\n" + ResponsesFixture.event("response.not_known_yet", ["delta": 7])
            + ResponsesFixture.event("response.output_item.added", ["item": ["type": "reasoning"]])
            + ResponsesFixture.event("response.reasoning_summary_text.delta", ["delta": "thinking"])
            + Self.delta("one\u{2028}") + Self.delta("") + Self.delta("two") + Self.answer()
        let result = try await play(body, mode)
        #expect(result.content == "one\u{2028}two")
        #expect(result.evidence?.finishReason == "stop")
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func aToolCallStreamGivesOneCallAndTheCompleteItems(_ mode: ResponsesStreamMode) async throws {
        let result = try await play(ResponsesFixture.text("stream_tool_call.sse"), mode)
        guard !mode.singleTurn else {
            guard case .unexpectedToolCalls = result.cause else {
                Issue.record("Expected unexpected tool calls")
                return
            }
            return
        }
        #expect(
            result.calls == [
                LLMToolCall(
                    id: "call_111e6718d63a45afbb4798f92cebc226",
                    name: "lookup_balance",
                    arguments: ["account": 1153])
            ])
        let items = try #require(result.evidence?.nativeItems?.items)
        #expect(items == (try Self.final("stream_tool_call")["output"]?.elements))
        // An earlier event of this stream has an incomplete value for the same item.
        let early = items.first?.objectValue?["encrypted_content"]
        #expect(early != "encrypted-placeholder-07")
    }

    @Test(arguments: [ResponsesStreamMode.events, .eventsRecovering])
    func aCallThatOnlyTheTerminalEventHasIsAlsoUnexpected(_ mode: ResponsesStreamMode) async throws {
        let body = try ResponsesFixture.terminal(ResponsesFixture.text("tool_round_1.json"))
        guard case .unexpectedToolCalls = try await play(body, mode).cause else {
            Issue.record("Expected unexpected tool calls")
            return
        }
    }

    // MARK: - Unfinished streams

    @Test(arguments: ResponsesStreamMode.allCases)
    func anUnfinishedResponseFollowsItsContentAsAnError(_ mode: ResponsesStreamMode) async throws {
        let streams = try [
            ("length", "", ResponsesFixture.text("stream_truncated.sse")),
            ("length", "a", Self.delta("a") + ResponsesFixture.terminal(ResponsesFixture.incompleteCall())),
            ("refusal", "b", Self.delta("b") + ResponsesFixture.terminal(ResponsesFixture.refusal())),
        ]
        for (reason, content, body) in streams {
            let result = try await play(body, mode)
            #expect(result.content == content)
            #expect(result.calls.isEmpty && result.evidence == nil)
            guard case .incompleteCompletion(let evidence)? = result.cause else {
                Issue.record("Expected an incomplete completion")
                continue
            }
            #expect(evidence.finishReason == reason)
            #expect(evidence.nativeItems == nil)
            #expect(result.failureEvidence?.finishReason == reason)
            #expect(result.failureEvidence?.nativeItems == nil)
        }
    }

    /// The last line holds the whole terminal object, but its line end never arrived.
    @Test(arguments: ResponsesStreamMode.allCases, ["stream_text", "stream_tool_call"])
    func aStreamWithoutItsTerminalEventIsIncomplete(_ mode: ResponsesStreamMode, name: String) async throws {
        let body = try ResponsesFixture.text(name + ".sse")
        let cuts = [
            String(body.trimmingCharacters(in: .whitespacesAndNewlines)),
            try #require(body.components(separatedBy: "event: response.completed").first),
        ]
        for cut in cuts where !(mode.singleTurn && name == "stream_tool_call") {
            let result = try await play(cut, mode)
            #expect(result.calls.isEmpty && result.evidence == nil)
            guard case .incompleteStream? = result.cause else {
                Issue.record("Expected an incomplete stream")
                continue
            }
            #expect(result.failureEvidence?.nativeItems == nil)
        }
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func providerErrorsKeepTheirCode(_ mode: ResponsesStreamMode) async throws {
        let fields: [String: JSONValue] = [
            "code": "server_error", "message": "PROVIDER-TEXT", "param": nil, "sequence_number": 3,
        ]
        let bodies = try [
            ResponsesFixture.terminal(ResponsesFixture.failure()), ResponsesFixture.event("error", fields),
        ]
        for body in bodies {
            let result = try await play(body, mode)
            guard case .providerError(let status, let detail)? = result.cause else {
                Issue.record("Expected the provider's error")
                continue
            }
            #expect(status == nil)
            #expect(detail.objectValue?["code"] == "server_error")
            #expect(detail.objectValue?["sequence_number"] == nil)
            #expect(!String(describing: result.failure).contains("PROVIDER-TEXT"))
            if let recovery = result.failure as? RecoveryError {
                #expect(recovery.failure.category == .providerResponse)
                #expect(recovery.failure.providerCode == "server_error")
                #expect(recovery.failure.provider == .openAI)
            }
        }
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func anEventThatCannotBeReadIsAnError(_ mode: ResponsesStreamMode) async throws {
        let invalid = try [
            "data: {\n\n", "data: [DONE]\n\n", "data: 7\n\n", "data: {}\n\n",
            ResponsesFixture.event("response.output_text.delta", ["delta": 7]),
            ResponsesFixture.event("response.completed"),
            ResponsesFixture.event("response.completed", ["response": ["status": "queued", "output": []]]),
            ResponsesFixture.event(
                "response.completed",
                [
                    "response": .object(
                        ResponsesFixture.parsed(
                            ResponsesFixture.response(changing: [
                                "output": [["type": "function_call", "call_id": "c", "name": "n"]]
                            ])))
                ]),
        ]
        for body in invalid {
            let result = try await play(Self.delta("a") + body + Self.answer(), mode)
            #expect(result.content == "a")
            guard case .invalidStreamEvent? = result.cause else {
                Issue.record("Expected an invalid stream event for \(body)")
                continue
            }
        }
    }

    @Test(arguments: ResponsesStreamMode.readingBytes)
    func textThatIsNotUTF8IsAnError(_ mode: ResponsesStreamMode) async throws {
        let bytes = try Data(Self.delta("a").utf8) + [0xFF, 0x0A] + Data(Self.answer().utf8)
        let server = try InProcessHTTPFixture(replies: [RecoveryReply(body: "", bytes: bytes)])
        let result = try await playResponses(server, mode)
        #expect(result.content == "a")
        guard case .invalidStreamEvent? = result.cause else {
            Issue.record("Expected an invalid stream event")
            return
        }
    }

    @Test func aRejectedStreamIsTheProvidersError() async throws {
        for mode in ResponsesStreamMode.allCases {
            let server = try InProcessHTTPFixture(
                [ResponsesFixture.text("error_orphan_tool_output.json")], status: 400)
            let result = try await playResponses(server, mode, attempts: 3)
            switch result.failure {
            case let recovery as RecoveryError: #expect(recovery.failure.status == 400)
            default:
                switch result.cause {
                case .http(let status, _), .providerError(.some(let status), _): #expect(status == 400)
                default: Issue.record("Expected the HTTP failure")
                }
            }
            #expect(server.paths == ["/responses"])
        }
    }

    // MARK: - Timing

    @Test(arguments: ResponsesStreamMode.allCases, ["content", "tool_call"])
    func theClockStartsAtTheFirstReadableToken(_ mode: ResponsesStreamMode, kind: String) async throws {
        let silent =
            ResponsesFixture.event("response.output_item.added", ["item": ["type": "reasoning"]])
            + ResponsesFixture.event("response.reasoning_summary_text.delta", ["delta": "thinking"])
            + Self.delta("") + Self.arguments("")
        let first = kind == "content" ? Self.delta("a") : Self.arguments("{")
        let body = try silent + first + Self.answer()
        let server = try InProcessHTTPFixture(replies: [
            RecoveryReply(body: body, splitAt: silent.utf8.count, holdSuffix: true, prefixDelay: 0.025)
        ])
        defer { server.release() }
        let task = Task { try await playResponses(server, mode) }
        var arrival = server.arrivals.makeAsyncIterator()
        #expect(await arrival.next() == 1)
        if mode.recovers { await server.deliveries.wait { $0 > 0 } }
        TestStreamClock.current?.advance(100)
        server.releaseSuffix()
        let metadata = try await #require(task.value.evidence?.metadata)
        #expect(metadata["first_token_kind"] == .string(kind))
        #expect(timingNumber(metadata["time_to_first_token_ms"]).map { $0 >= 100 } == true)
    }

    @Test(arguments: ResponsesStreamMode.allCases)
    func aStreamWithoutTokensHasNoFirstTokenTime(_ mode: ResponsesStreamMode) async throws {
        let cutShort = String(Self.delta("a").trimmingCharacters(in: .newlines))
        for body in [try ResponsesFixture.text("stream_truncated.sse"), cutShort] {
            let result = try await play(body, mode)
            let metadata = try #require(result.failureEvidence?.metadata)
            #expect(metadata["request_duration_ms"] != nil)
            #expect(metadata["time_to_first_token_ms"] == nil)
            #expect(metadata["first_token_kind"] == nil)
        }
    }
}
