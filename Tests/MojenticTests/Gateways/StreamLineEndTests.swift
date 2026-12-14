import Foundation
import Mojentic
import Testing

// FoundationNetworking does not give the bytes of a custom URLProtocol to a task delegate, so this
// fixture cannot stream through the Linux reader.
#if !canImport(FoundationNetworking)
    /// JSON text can contain the Unicode line separators unescaped, so only a line feed ends a line.
    @Suite(.serialized)
    struct StreamLineEndTests {
        private static let text = "one\u{2028}two\u{2029}three\u{85}four"

        @Test(arguments: ["\n", "\r\n"])
        func aChatCompletionsStreamKeepsUnicodeLineSeparators(_ end: String) async throws {
            let frame = #"{"choices":[{"delta":{"content":"\#(Self.text)"},"finish_reason":"stop"}]}"#
            let server = try InProcessHTTPFixture(replies: [
                RecoveryReply(body: "data: \(frame)\(end)\(end)data: [DONE]\(end)\(end)")
            ])
            let gateway = OpenAIGateway(
                apiKey: "key", api: .chatCompletions, baseURL: server.url, client: server.client)
            #expect(try await content(gateway) == Self.text)
        }

        @Test func anOllamaStreamKeepsUnicodeLineSeparators() async throws {
            // The last line has no line feed, which Ollama's terminal frame makes safe.
            let frame = #"{"message":{"content":"\#(Self.text)"},"done":true,"done_reason":"stop"}"#
            let server = try InProcessHTTPFixture(replies: [RecoveryReply(body: frame)])
            #expect(try await content(OllamaGateway(baseURL: server.url, client: server.client)) == Self.text)
        }

        private func content(_ gateway: some LLMGateway) async throws -> String {
            var content = ""
            for try await event in gateway.stream(
                model: "fixture", messages: [.user("go")], tools: nil, config: .init())
            {
                if case .textDelta(let text) = event { content += text }
            }
            return content
        }
    }
#endif
