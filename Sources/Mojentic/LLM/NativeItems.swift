/// A provider's own record of an assistant turn, kept so that a later request can repeat it.
///
/// OpenAI's Responses API returns the model's encrypted reasoning as items beside
/// the text and the tool calls. The model can use that reasoning in the next
/// request only if the request repeats the items, unchanged and in order. If one is
/// missing, the API answers without the reasoning and usually does not say so.
///
/// Treat the items as opaque. They take the place of ``LLMMessage/content`` and
/// ``LLMMessage/toolCalls`` in the request, so an edited copy of an assistant
/// message must not carry them. A gateway for another API ignores them.
///
/// The items are private evidence. Printing, reflecting or logging this value shows
/// only the API name and the number of items. `Codable` keeps them, so that a saved
/// conversation can continue.
public struct NativeItems: Sendable, Codable, Hashable {
    /// The API whose format the items have, such as `openai_responses`.
    public let api: String

    /// The model that the request named.
    public let model: String

    /// The items as the provider returned them, in order.
    public let items: [JSONValue]

    /// Create a record of a provider's items.
    public init(api: String, model: String, items: [JSONValue]) {
        self.api = api
        self.model = model
        self.items = items
    }
}

extension NativeItems: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Safe summary without the items.
    public var description: String { "Native items (\(api), \(items.count))" }

    /// Safe debug summary without the items.
    public var debugDescription: String { description }

    /// A mirror that hides the items from `dump` and other reflection.
    public var customMirror: Mirror { Mirror(self, children: ["api": api, "count": items.count]) }
}
