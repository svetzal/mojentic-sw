import Foundation
import Mojentic
import Testing

#if anthropic
    /// Each reasoning control reaches Anthropic in its own form, for every model and operation.
    @Suite(.serialized)
    struct AnthropicReasoningControlTests {
        static let controls: [(ReasoningEffort?, [String: JSONValue])] = [
            (nil, [:]),
            (.disabled, ["thinking": ["type": "disabled"]]),
            (.enabled, ["thinking": ["type": "adaptive"]]),
            (.low, ["output_config": ["effort": "low"]]),
            (.medium, ["output_config": ["effort": "medium"]]),
            (.high, ["output_config": ["effort": "high"]]),
            (.xhigh, ["output_config": ["effort": "xhigh"]]),
        ]

        @Test(arguments: controls, ["claude-3-haiku-20240307", "claude-opus-4-7", "unregistered-model"])
        func everyOperationSendsTheNativeControl(
            _ control: (ReasoningEffort?, [String: JSONValue]), model: String
        ) async throws {
            let server = try InProcessHTTPFixture(replies: [RecoveryReply(status: 400, body: "{}")])
            // The single-turn events API needs a recovery policy on this gateway.
            let gateway = AnthropicGateway(
                apiKey: "key",
                baseURL: server.url,
                client: server.client,
                recovery: server.isolated(recoveryPolicy(RecoveryRecorder(), attempts: 1)))
            try await callEveryOperation(gateway, model: model, config: .init(reasoning: control.0))
            let bodies = try server.requests.withLock { $0 }.map {
                try #require(JSONDecoder().decode(JSONValue.self, from: $0).objectValue)
            }
            #expect(bodies.count == 4)
            for body in bodies {
                #expect(body.filter { ["thinking", "output_config"].contains($0.key) } == control.1)
            }
        }

        @Test func anUnsupportedControlReturnsTheProvidersError() async throws {
            let server = try InProcessHTTPFixture(replies: [
                RecoveryReply(
                    status: 400,
                    body: #"{"type":"error","error":{"type":"invalid_request_error","message":"no"}}"#)
            ])
            let gateway = AnthropicGateway(apiKey: "key", baseURL: server.url, client: server.client)
            let failure = await httpFailure {
                _ = try await gateway.complete(
                    model: "claude-opus-5-5",
                    messages: [.user("go")],
                    tools: nil,
                    config: .init(reasoning: .disabled))
            }
            #expect(failure?.status == 400)
            #expect(server.requests.withLock { $0.count } == 1)
        }
    }
#endif
