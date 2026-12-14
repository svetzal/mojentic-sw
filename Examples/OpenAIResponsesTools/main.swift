import Foundation
import Mojentic

/// The second lookup needs the result of the first, so the model calls the tool in two
/// rounds and then answers. The example does this twice: with an ordinary call, then with
/// a stream. It prints the token usage of every request. When the model reasons, its
/// reasoning goes back to the API in each later round, and the example prints a line if
/// the API did not use it.
///
/// This example calls the live API and uses tokens:
///
///     swift run OpenAIResponsesTools gpt-6.2-sol
@main
struct OpenAIResponsesTools {
    static let question = """
        Account numbers are primes. Look up the account whose number is the third prime \
        after 1000. Then look up the account whose number is the next prime after that \
        balance. Make one lookup at a time, and report both balances in one sentence.
        """

    static func main() async {
        guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty else {
            print("Set OPENAI_API_KEY to run this example.")
            exit(1)
        }
        guard CommandLine.arguments.count == 2 else {
            print("Usage: swift run OpenAIResponsesTools <model>")
            exit(1)
        }
        let model = CommandLine.arguments[1]
        let store = EventStore()
        let broker = LLMBroker(gateway: OpenAIGateway(apiKey: key), tracer: EventStoreTracer(store: store))
        let config = CompletionConfig(maxTokens: 2000, reasoning: .medium)
        do {
            print("Ordinary call with \(model)")
            let response = try await broker.complete(
                model: model, messages: [.user(question)], tools: [LookupBalance()], config: config)
            for case .llmResponse(let payload) in await store.allEvents() {
                report(payload.finishReason, payload.metadata)
            }
            guard response.finishReason == .stop else {
                print("Failed: the answer is not complete")
                exit(1)
            }
            print("  answer: \(response.content)")

            print("Stream with \(model)")
            for try await event in broker.stream(
                model: model, messages: [.user(question)], tools: [LookupBalance()], config: config)
            {
                switch event {
                case .textDelta(let text): print(text, terminator: "")
                case .metrics(let evidence):
                    print("")
                    report(evidence.finishReason, evidence.metadata)
                default: break
                }
            }
        } catch {
            print("Failed: \(error)")
            exit(1)
        }
    }

    static func report(_ finishReason: String?, _ metadata: [String: JSONValue]?) {
        let usage = metadata?["usage"]?.objectValue
        let details = usage?["output_tokens_details"]?.objectValue
        let count: (JSONValue?) -> Int = { $0?.intValue ?? 0 }
        print(
            "  \(finishReason ?? "unfinished"): \(count(usage?["input_tokens"])) input, "
                + "\(count(usage?["output_tokens"])) output (\(count(details?["reasoning_tokens"])) reasoning)"
        )
        if let removed = metadata?["input_transformations"] { print("  reasoning not used: \(removed)") }
    }
}

struct LookupBalance: LLMTool {
    let descriptor = ToolDescriptor(
        name: "lookup_balance",
        description: "Return the balance in cents for an account number",
        parameters: [
            "type": "object",
            "properties": ["account": ["type": "integer"]],
            "required": ["account"],
        ])

    func execute(arguments: JSONValue) async throws -> JSONValue {
        guard let account = arguments.objectValue?["account"]?.intValue else {
            throw MojenticError.invalidArgument(message: "Missing account")
        }
        let balance = account * 7919 % 1000
        print("  tool: lookup_balance(\(account)) = \(balance)")
        return .integer(balance)
    }
}
