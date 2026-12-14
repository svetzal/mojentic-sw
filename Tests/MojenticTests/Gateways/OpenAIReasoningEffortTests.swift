import Foundation
import Mojentic
import Testing

/// Each effort reaches OpenAI by name, for every model and every public operation.
@Suite(.serialized)
struct OpenAIReasoningEffortTests {
    static let efforts: [(ReasoningEffort, JSONValue)] = [
        (.disabled, "none"), (.low, "low"), (.medium, "medium"), (.high, "high"), (.xhigh, "xhigh"),
    ]

    @Test(arguments: efforts, ["gpt-4o", "o3", "unregistered-model"])
    func chatCompletionsSendsTheEffortByName(
        _ effort: (ReasoningEffort, JSONValue), model: String
    ) async throws {
        let server = try InProcessHTTPFixture(replies: [RecoveryReply(status: 400, body: "{}")])
        let gateway = OpenAIGateway(
            apiKey: "key", api: .chatCompletions, baseURL: server.url, client: server.client)
        try await callEveryOperation(gateway, model: model, config: .init(reasoning: effort.0))
        let bodies = try server.requests.withLock { $0 }.map {
            try #require(JSONDecoder().decode(JSONValue.self, from: $0).objectValue)
        }
        #expect(bodies.count == 4)
        for body in bodies { #expect(body["reasoning_effort"] == effort.1) }
    }

    @Test func readableReasoningInTheHistoryFailsBeforeDispatch() async throws {
        let server = try InProcessHTTPFixture(replies: [])
        let gateway = OpenAIGateway(
            apiKey: "key", api: .chatCompletions, baseURL: server.url, client: server.client)
        let history: [LLMMessage] = [.user("go"), .assistant("done", thinking: "because"), .user("next")]
        await #expect(throws: MojenticError.self) {
            _ = try await gateway.complete(
                model: "gpt-4o", messages: history, tools: nil, config: .init())
        }
        try await callEveryOperation(gateway, model: "gpt-4o", messages: history, config: .init())
        #expect(server.requests.withLock { $0.isEmpty })
    }
}

/// Send one request through each public gateway operation, ignoring how each call ends.
func callEveryOperation(
    _ gateway: any RecoveryStreamingGateway,
    model: String,
    messages: [LLMMessage] = [.user("go")],
    config: CompletionConfig
) async throws {
    _ = try? await gateway.complete(model: model, messages: messages, tools: nil, config: config)
    _ = try? await gateway.completeStructured(
        model: model, messages: messages, schema: ["type": "object"], config: config)
    let stream = gateway.streamRecovering(model: model, messages: messages, tools: nil, config: config)
    do { for try await _ in stream {} } catch {}
    for await _ in gateway.completeStreamEventsRecovering(
        model: model, messages: messages, config: config)
    {}
}
