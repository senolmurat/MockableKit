// MockableConfiguration.swift
// MockableKit

import Foundation

/// Settings for MockableKit: which LLM to use and how to generate mocks.
///
/// Set it once at app start:
/// ```swift
/// MockableConfiguration.shared = MockableConfiguration(provider: .claude, apiKey: "YOUR_ANTHROPIC_API_KEY")
/// ```
/// Or pass a different one to a single `mock(configuration:)` / `mocks(count:configuration:)` call.
public struct MockableConfiguration: Equatable, Sendable {

    /// The configuration used when a call doesn't pass its own.
    public static var shared = MockableConfiguration()

    /// The LLM service that `apiKey` belongs to.
    public var provider: MockableProvider

    /// The API key of `provider`. See `MockableProvider` for where to get one.
    public var apiKey: String

    /// The model that generates the data. Follows `provider.defaultModel` until you set it.
    public var model: String {
        get { customModel ?? provider.defaultModel }
        set { customModel = newValue }
    }
    private var customModel: String?

    /// Maximum tokens for the LLM response, including any thinking the model does first.
    /// Raise it when a large `count` or deeply nested lists are cut off.
    public var maxTokens: Int

    /// The locale hint sent to the LLM (e.g. "Turkish", "American English", "German").
    /// This affects generated names, addresses, phone numbers, etc.
    public var locale: String

    /// If true, prints the generated JSON to the console. Useful during development.
    public var debugLogging: Bool

    /// If true (default), successful responses are cached to disk and returned
    /// on subsequent calls with the same type, schema, count, locale, and model,
    /// without hitting the API again.
    /// Set to `false` to always request fresh data.
    public var cacheEnabled: Bool

    /// - Parameter model: `nil` uses the provider's default model.
    public init(
        provider: MockableProvider = .gemini,
        apiKey: String = "",
        model: String? = nil,
        maxTokens: Int = 8192,
        locale: String = "English",
        debugLogging: Bool = false,
        cacheEnabled: Bool = true
    ) {
        self.provider = provider
        self.apiKey = apiKey
        self.customModel = model
        self.maxTokens = maxTokens
        self.locale = locale
        self.debugLogging = debugLogging
        self.cacheEnabled = cacheEnabled
    }

    // MARK: - Cache Management

    /// Removes all cached mock responses from disk.
    /// Call this when you want to force fresh data on the next `mock()` / `mocks()` call.
    public static func clearCache() {
        Task {
            await MockCache.shared.clear()
        }
    }
}
