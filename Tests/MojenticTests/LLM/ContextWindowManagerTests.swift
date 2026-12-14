import Foundation
@testable import Mojentic
import Testing

@Suite("TokenBudgetContextWindowManager")
struct ContextWindowManagerTests {
    private func makeManager(budget: Int) -> TokenBudgetContextWindowManager {
        TokenBudgetContextWindowManager(
            budget: budget,
            model: "test",
            tokenizer: ApproximateTokenizerGateway(charactersPerToken: 4, perMessageOverhead: 0),
        )
    }

    @Test("returns input unchanged when it already fits")
    func passThroughWhenFits() async throws {
        let manager = makeManager(budget: 1000)
        let messages: [LLMMessage] = [.system("rules"), .user("hi")]
        let trimmed = try await manager.trim(messages, reserving: 0)
        #expect(trimmed == messages)
    }

    @Test("evicts oldest non-system messages when over budget")
    func evictOldest() async throws {
        let manager = makeManager(budget: 15)
        let messages: [LLMMessage] = [
            .system("pinned system prompt"), .user(String(repeating: "a", count: 80)),
            .assistant(String(repeating: "b", count: 80)), .user("latest question"),
        ]
        let trimmed = try await manager.trim(messages, reserving: 0)
        #expect(trimmed.first?.role == .system)
        #expect(trimmed.last?.content == "latest question")
        // The middle filler turns must be evicted.
        #expect(trimmed.count < messages.count)
    }

    @Test("always preserves the most recent user turn")
    func preservesLatestUser() async throws {
        let manager = makeManager(budget: 5)
        let messages: [LLMMessage] = [
            .system("rules"), .user(String(repeating: "x", count: 200)), .user("only the latest matters"),
        ]
        let trimmed = try await manager.trim(messages, reserving: 0)
        #expect(trimmed.contains(where: { $0.content == "only the latest matters" }))
        #expect(trimmed.first?.role == .system)
    }

    @Test("evicts a tool call together with its results")
    func evictsToolExchangeAsOneUnit() async throws {
        let filler = String(repeating: "r", count: 40)
        let call = LLMToolCall(id: "a", name: "look", arguments: [:])
        let messages: [LLMMessage] = [
            .user("first"), .assistant(toolCalls: [call, call]), .tool(callId: "a", content: filler),
            .tool(callId: "a", content: filler), .assistant("done"), .user("latest"),
        ]
        for budget in 1...40 {
            let trimmed = try await makeManager(budget: budget).trim(messages, reserving: 0)
            let calls = trimmed.filter { $0.toolCalls != nil }.count
            let results = trimmed.filter { $0.role == .tool }.count
            #expect(results == calls * 2, "budget \(budget)")
        }
    }
}
