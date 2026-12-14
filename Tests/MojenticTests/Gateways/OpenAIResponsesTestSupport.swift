import Foundation
@testable import Mojentic
import Testing

/// The captured exchanges with the live Responses API, shared with the other ports.
enum ResponsesFixture {
    static let model = "gpt-6.2-sol"

    static func text(_ name: String) throws -> String {
        let url = try #require(
            Bundle.module.url(
                forResource: name, withExtension: nil, subdirectory: "Fixtures/openai_responses"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func object(_ name: String) throws -> [String: JSONValue] {
        try parsed(text(name + ".json"))
    }

    static func input(_ name: String) throws -> [JSONValue] {
        try #require(object(name + ".request")["input"]?.elements)
    }

    static func output(_ name: String) throws -> [JSONValue] {
        try #require(object(name)["output"]?.elements)
    }

    /// The text of the user message that starts each captured tool loop.
    static func question() throws -> String {
        try #require(input("tool_round_1").first?.objectValue?["content"]?.stringValue)
    }

    static func parsed(_ text: String) throws -> [String: JSONValue] {
        try #require(JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).objectValue)
    }

    /// A captured response with some fields replaced.
    static func response(
        _ name: String = "tool_round_3", changing fields: [String: JSONValue]
    ) throws -> String {
        try JSONValue.object(object(name).merging(fields) { _, new in new }).text()
    }

    /// Constructed, not captured: a model cannot be made to refuse on demand.
    static func refusal() throws -> String {
        try response(changing: [
            "output": [
                [
                    "type": "message", "role": "assistant",
                    "content": [["type": "refusal", "refusal": "I cannot help with that."]],
                ],
                ["type": "function_call", "call_id": "c", "name": "lookup_balance", "arguments": "{}"],
            ]
        ])
    }

    /// Constructed, not captured.
    static func failure() throws -> String {
        try response(changing: [
            "status": "failed", "output": [],
            "error": ["code": "server_error", "message": "PROVIDER-TEXT"],
        ])
    }

    /// Constructed, not captured: the output limit arrived after a complete call.
    static func incompleteCall() throws -> String {
        try response(
            "tool_round_1",
            changing: ["status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"]])
    }

    /// A terminal stream event that carries a response body.
    static func terminal(_ body: String) throws -> String {
        let response = try parsed(body)
        let status = response["status"]?.stringValue ?? ""
        return event("response.\(status)", ["response": .object(response)])
    }

    static func event(_ type: String, _ fields: [String: JSONValue] = [:]) -> String {
        let data = JSONValue.object(fields.merging(["type": .string(type)]) { _, new in new }).text()
        return "event: \(type)\ndata: \(data)\n\n"
    }
}

extension JSONValue {
    var elements: [JSONValue]? {
        if case .array(let values) = self { return values }
        return nil
    }

    func text() -> String {
        (try? JSONEncoder().encode(self)).flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
    }
}

/// Answers the two lookups of the captured tool loop, and counts them.
struct LookupBalance: LLMTool {
    let lookups = RecoveryLocked<[JSONValue]>([])

    let descriptor = ToolDescriptor(
        name: "lookup_balance",
        description: "Return the balance in cents for an account number",
        parameters: [
            "type": "object",
            "properties": ["account": ["type": "integer"], "currency": ["type": "string"]],
            "required": ["account"],
        ])

    func execute(arguments: JSONValue) async throws -> JSONValue {
        lookups.withLock { $0.append(arguments) }
        return arguments.objectValue?["account"] == 1153 ? 48211 : 90017
    }
}

extension InProcessHTTPFixture {
    convenience init(_ bodies: [String], status: Int = 200) throws {
        try self.init(replies: bodies.map { RecoveryReply(status: status, body: $0) })
    }

    /// The default gateway, with every request in this process.
    func responsesGateway(_ policy: CompletionRecoveryPolicy? = nil) -> OpenAIGateway {
        openAIGateway(.responses, policy)
    }

    func openAIGateway(_ api: OpenAIAPI, _ policy: CompletionRecoveryPolicy? = nil) -> OpenAIGateway {
        let recovery = policy.map { isolated(reportingDeliveries(to: self, $0)) }
        #if canImport(FoundationNetworking)
            // FoundationNetworking does not give the bytes of a custom URLProtocol to a task delegate.
            return OpenAIGateway(
                apiKey: "credential-sentinel",
                api: api,
                baseURL: url,
                client: client,
                lineTransport: self,
                recovery: recovery,
            )
        #else
            return OpenAIGateway(
                apiKey: "credential-sentinel", api: api, baseURL: url, client: client, recovery: recovery)
        #endif
    }

    func bodies() throws -> [[String: JSONValue]] {
        try texts.map(ResponsesFixture.parsed)
    }

    var texts: [String] {
        requests.withLock { $0 }.map { String(bytes: $0, encoding: .utf8) ?? "" }
    }

    var paths: [String] {
        requestHeaders.withLock { $0 }.map { $0.components(separatedBy: " ")[1] }
    }
}

/// A public streaming API, with or without recovery.
enum ResponsesStreamMode: String, CaseIterable, CustomTestStringConvertible {
    case gateway, gatewayRecovering, events, eventsRecovering

    /// The modes in which the fixture's bytes go through Mojentic's own line reader.
    static var readingBytes: [Self] {
        #if canImport(FoundationNetworking)
            return [.gatewayRecovering, .eventsRecovering]
        #else
            return allCases
        #endif
    }

    var singleTurn: Bool { self == .events || self == .eventsRecovering }
    var recovers: Bool { self == .gatewayRecovering || self == .eventsRecovering }
    var testDescription: String { rawValue }
}

/// What a consumer saw of one stream.
struct ResponsesStreamResult {
    var content = ""
    var calls: [LLMToolCall] = []
    var evidence: CompletionEvidence?
    var failure: (any Error)?
    var recorder = RecoveryRecorder()

    /// The cause below the timing and recovery wrappers.
    var cause: MojenticError? {
        if let recovery = failure as? RecoveryError {
            return recovery.failure.inspectEvidence().cause as? MojenticError
        }
        if case .streamFailure(let wrapped)? = failure as? MojenticError {
            return wrapped.cause as? MojenticError
        }
        return failure as? MojenticError
    }

    /// The evidence that a failure carries.
    var failureEvidence: CompletionEvidence? {
        if let recovery = failure as? RecoveryError { return recovery.evidence }
        if case .streamFailure(let wrapped)? = failure as? MojenticError { return wrapped.evidence }
        return nil
    }
}

/// Play stream bodies through one public API and collect what the consumer sees.
func playResponses(
    _ server: InProcessHTTPFixture,
    _ mode: ResponsesStreamMode,
    attempts: Int = 1,
    tools: [any LLMTool]? = nil
) async throws -> ResponsesStreamResult {
    var result = ResponsesStreamResult()
    let gateway = server.responsesGateway(
        mode.recovers ? recoveryPolicy(result.recorder, attempts: attempts) : nil)
    let model = ResponsesFixture.model
    let messages = [LLMMessage.user("hello")]
    if mode.singleTurn {
        for await event in gateway.completeStreamEventsRecovering(
            model: model, messages: messages, config: .init())
        {
            #expect(result.evidence == nil && result.failure == nil, "Nothing follows the terminal event")
            switch event {
            case .content(let text): result.content += text
            case .completed(let evidence): result.evidence = evidence
            case .error(let error): result.failure = error
            case .recoveryFailure(let error): result.failure = error
            case .progress, .metrics: break
            }
        }
        return result
    }
    do {
        for try await event in gateway.streamRecovering(
            model: model, messages: messages, tools: tools, config: .init())
        {
            switch event {
            case .textDelta(let text): result.content += text
            case .toolCallRequest(let call): result.calls.append(call)
            case .done(_, _, let evidence): result.evidence = evidence
            case .thinkingDelta: Issue.record("Encrypted reasoning is not readable thinking")
            case .progress, .metrics: break
            }
        }
    } catch { result.failure = error }
    return result
}
