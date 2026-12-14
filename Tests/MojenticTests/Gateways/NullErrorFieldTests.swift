import Foundation
import Mojentic
import Testing

/// A successful payload can contain an `error` field that is null, which reports no error.
@Suite(.serialized)
struct NullErrorFieldTests {
    @Test func anUnreadableBufferedResponseIsAProtocolFailure() async throws {
        let server = try InProcessHTTPFixture(replies: [RecoveryReply(body: #"{"error":null}"#)])
        let gateway = RecoveryBoundary(omlx: true, structured: false, openAI: true)
            .gateway(server, policy: recoveryPolicy(RecoveryRecorder(), attempts: 1))
        let error = try await recoveryFailure {
            _ = try await gateway.complete(
                model: "fixture", messages: [.user("go")], tools: nil, config: .init())
        }
        #expect(error.failure.category == .protocolFailure)
    }

    @Test(arguments: [false, true])
    func aStreamWithNullErrorsCompletes(recovery: Bool) async throws {
        let frame = #"{"error":null,"choices":[{"delta":{"content":"answer"},"finish_reason":"stop"}]}"#
        let server = try InProcessHTTPFixture(replies: [
            RecoveryReply(body: "data: \(frame)\n\ndata: [DONE]\n\n")
        ])
        let gateway = RecoveryBoundary(omlx: true, structured: false, openAI: true)
            .gateway(server, policy: recovery ? recoveryPolicy(RecoveryRecorder()) : nil)
        var content = ""
        var finishReason: String?
        for await event in try gateway.completeStreamEventsRecovering(
            model: "fixture", messages: [.user("go")], config: .init())
        {
            if case .content(let text) = event { content += text }
            if case .completed(let evidence) = event { finishReason = evidence.finishReason }
        }
        #expect(content == "answer")
        #expect(finishReason == "stop")
    }
}
