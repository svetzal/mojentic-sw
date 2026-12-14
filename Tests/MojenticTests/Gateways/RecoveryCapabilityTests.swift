import Mojentic
import Testing

@Suite("Public recovery capabilities")
struct RecoveryCapabilityTests {

    @Test
    func ollamaCapabilities() {
        let capabilities = OllamaGateway.recoveryCapabilities
        #expect(capabilities.localRequestCancellation == .supported)
        #expect(capabilities.remoteRequestCancellation == .unsupported)
        #expect(capabilities.exactRequestStatus == .unsupported)
        #expect(capabilities.idempotency == .unknown)
        #expect(capabilities.exactAttemptTermination == .unknown)
    }

    @Test
    func oMLXCapabilities() {
        let capabilities = OMLXGateway.recoveryCapabilities
        #expect(capabilities.localRequestCancellation == .supported)
        #expect(capabilities.remoteRequestCancellation == .unsupported)
        #expect(capabilities.exactRequestStatus == .unsupported)
        #expect(capabilities.idempotency == .unknown)
        #expect(capabilities.exactAttemptTermination == .unknown)
    }

    @Test(arguments: [
        (OpenAIAPI.responses, RecoveryCapabilitySupport.unsupported), (.chatCompletions, .unknown),
    ])
    func openAICapabilities(_ api: OpenAIAPI, idempotency: RecoveryCapabilitySupport) {
        let capabilities = OpenAIGateway.recoveryCapabilities(for: api)
        #expect(capabilities.localRequestCancellation == .supported)
        #expect(capabilities.remoteRequestCancellation == .unsupported)
        #expect(capabilities.exactRequestStatus == .unsupported)
        #expect(capabilities.idempotency == idempotency)
        #expect(capabilities.exactAttemptTermination == .unknown)
    }

    #if anthropic
        @Test
        func anthropicCapabilities() {
            let capabilities = AnthropicGateway.recoveryCapabilities
            #expect(capabilities.localRequestCancellation == .supported)
            #expect(capabilities.remoteRequestCancellation == .unsupported)
            #expect(capabilities.exactRequestStatus == .unsupported)
            #expect(capabilities.idempotency == .unknown)
            #expect(capabilities.exactAttemptTermination == .unknown)
        }
    #endif
}
