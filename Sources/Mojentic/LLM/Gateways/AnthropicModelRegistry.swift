import Foundation

/// Capability flags + metadata for a well-known Anthropic model.
public struct AnthropicModelCapabilities: Sendable, Hashable {
    /// Whether the model accepts the `tools` field.
    public let supportsTools: Bool
    /// Whether the model accepts inline image content.
    public let supportsVision: Bool

    /// Construct a capability record.
    public init(supportsTools: Bool = true, supportsVision: Bool = true) {
        self.supportsTools = supportsTools
        self.supportsVision = supportsVision
    }
}

/// Tiny registry of well-known Anthropic model IDs.
///
/// Anthropic does not expose a `models` list endpoint reachable from the
/// public API surface, so ``AnthropicGateway/availableModels()`` returns
/// the registry's keys. Pattern matching covers model names that include
/// a date suffix (e.g. `claude-3-5-sonnet-20241022`).
public struct AnthropicModelRegistry: Sendable {
    private let entries: [String: AnthropicModelCapabilities]
    private let patterns: [String]

    /// Shared registry initialised with the default model set.
    public static let shared = AnthropicModelRegistry()

    /// Construct the registry with the default known model set.
    public init() {
        let known = AnthropicModelCapabilities()
        let models = [
            "claude-3-haiku-20240307", "claude-3-5-haiku-20241022", "claude-3-5-haiku-latest",
            "claude-3-5-sonnet-20240620", "claude-3-5-sonnet-20241022", "claude-3-5-sonnet-latest",
            "claude-3-opus-20240229", "claude-3-opus-latest", "claude-3-7-sonnet-latest",
            "claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-7",
        ]
        entries = Dictionary(uniqueKeysWithValues: models.map { ($0, known) })
        patterns = [
            "opus-4", "sonnet-4", "haiku-4", "3-7-sonnet", "3-5-sonnet", "3-5-haiku", "3-opus", "3-haiku",
        ]
    }

    /// Capabilities for `model`, falling back to coarse pattern matching.
    public func capabilities(for model: String) -> AnthropicModelCapabilities {
        if let direct = entries[model] {
            return direct
        }
        let lowered = model.lowercased()
        // An unrecognised name keeps a conservative text-only default.
        return AnthropicModelCapabilities(supportsVision: patterns.contains { lowered.contains($0) })
    }

    /// Documented maximum output for an exact registered ID or alias.
    ///
    /// Capability pattern matching does not establish an output limit.
    /// Unregistered output metadata is absent so the gateway uses 4096.
    public func maxOutputTokens(for model: String) -> Int? {
        // https://platform.claude.com/docs/en/models/sonnet-4-5/overview
        // https://platform.claude.com/docs/en/models/haiku-4-5/overview
        // https://platform.claude.com/docs/en/models/opus-4-7/overview
        // Legacy model limits: https://docs.anthropic.com/en/docs/about-claude/models/all-models
        let limits = [
            "claude-3-haiku-20240307": 4096,
            "claude-3-5-haiku-20241022": 8192, "claude-3-5-haiku-latest": 8192,
            "claude-3-5-sonnet-20240620": 8192, "claude-3-5-sonnet-20241022": 8192,
            "claude-3-5-sonnet-latest": 8192,
            "claude-3-opus-20240229": 4096, "claude-3-opus-latest": 4096,
            "claude-3-7-sonnet-latest": 64000, "claude-3-7-sonnet-20250219": 64000,
            "claude-opus-4-7": 128000,
            "claude-sonnet-4-5": 64000, "claude-sonnet-4-5-20250929": 64000,
            "claude-haiku-4-5": 64000, "claude-haiku-4-5-20251001": 64000,
        ]
        return limits[model]
    }

    /// Sorted list of registered model identifiers.
    public func registeredModels() -> [String] {
        entries.keys.sorted()
    }
}
