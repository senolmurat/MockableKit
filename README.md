# MockableKit, AI-powered mock data generator for Swift

> Generate mocks in seconds, not minutes.

MockableKit is a Swift package that lets any `Decodable` struct generate realistic mock data using Gemini, Claude, or OpenAI. It reads your struct's field names and types automatically via the `Decodable` protocol, no manual setup per struct, no hand-written JSON fixtures, no maintenance overhead.

[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsenolmurat%2FMockableKit%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/senolmurat/MockableKit)
[![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-orange.svg)](https://swift.org)
[![SPM Compatible](https://img.shields.io/badge/SPM-compatible-brightgreen.svg)](https://swift.org/package-manager)
[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsenolmurat%2FMockableKit%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/senolmurat/MockableKit)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

---

## Why MockableKit?

Writing mock data by hand is slow and brittle, fields change, fixtures go stale, and boilerplate piles up. MockableKit eliminates that by generating context-aware, realistic test data directly from your Swift types using a large language model. Drop it into any XCTest target or SwiftUI Preview and get meaningful data with a single line of code.

---

## Requirements

| Platform | Minimum Version |
|----------|----------------|
| iOS      | 13.0+          |
| macOS    | 13.0+          |
| watchOS  | 9.0+           |
| tvOS     | 16.0+          |

Requires **Swift 5.9+** and **Xcode 15+**.

---

## How It Works

MockableKit uses a **probe decoder**, a fake `Decoder` that intercepts all `decode(...)` calls when Swift tries to decode your struct. This captures every field name and its Swift type without needing a real JSON payload or a live instance. That schema is sent to the LLM you configured, which returns fitting JSON, and the result is decoded back into your type.

Responses are **cached to disk** by default so repeated calls with the same type, schema, count, locale, and model never hit the API again, making tests and previews fast after the first run.

---

## Installation

### Swift Package Manager

MockableKit is distributed exclusively via Swift Package Manager (SPM). CocoaPods and Carthage are not supported.

1. In Xcode: **File → Add Package Dependencies**
2. Enter `https://github.com/senolmurat/MockableKit`
3. Add `MockableKit` to your **test target**. To use it in SwiftUI previews, also add it to the target that contains them, and keep the calls inside `#if DEBUG`

Or add to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/senolmurat/MockableKit", from: "2.0.0")
],
targets: [
    .testTarget(
        name: "YourAppTests",
        dependencies: ["MockableKit"]
    )
]
```

---

## Setup

Pick a provider and set its API key once, best done in your test `setUp()` or `AppDelegate`:

```swift
import MockableKit

MockableConfiguration.shared = MockableConfiguration(provider: .claude, apiKey: "YOUR_ANTHROPIC_API_KEY")
```

| Provider  | Default model           | Get a key |
|-----------|-------------------------|-----------|
| `.gemini` (default) | `gemini-3.5-flash-lite` | [aistudio.google.com](https://aistudio.google.com/app/apikey) |
| `.claude` | `claude-haiku-5-5`      | [platform.claude.com](https://platform.claude.com/settings/keys) |
| `.openAI` | `gpt-6-luna`            | [platform.openai.com](https://platform.openai.com/api-keys) |

### Optional settings

`MockableConfiguration` is a struct. Every setting has a default, and you can change any of them later:

```swift
MockableConfiguration.shared.model        = "claude-opus-5-6"  // default: the provider's default model
MockableConfiguration.shared.locale       = "Turkish"          // default "English"; affects names, addresses
MockableConfiguration.shared.maxTokens    = 16_000             // default 8192; raise it if the JSON is cut off
MockableConfiguration.shared.debugLogging = true               // default false; prints generated JSON
MockableConfiguration.shared.cacheEnabled = false              // default true; disk cache
```

To use another provider for a single call, pass a configuration to it:

```swift
let settings = MockableConfiguration(provider: .openAI, apiKey: "YOUR_OPENAI_API_KEY")
let user = try await User.mock(configuration: settings)
```

---

## Usage

### 1. Conform your struct

```swift
import MockableKit

struct User: Mockable {
    let id: Int
    let name: String
    let email: String
    let age: Int
    let isActive: Bool
}
```

That's it. No extra code needed.

### 2. Generate mocks, async/await

```swift
// Single instance
let user = try await User.mock()
print(user.name)   // "John Doe"
print(user.email)  // "john.doe@example.com"
print(user.age)    // 28

// Multiple instances
let users = try await User.mocks(count: 5)
```

### 3. Generate mocks, completion handlers (iOS 13+)

Use the completion-based overloads when you're in a synchronous context or targeting iOS 13 where structured concurrency may not be available in all call sites:

```swift
// Single instance, completion receives Result<User, Error>
User.mock { result in
    switch result {
    case .success(let user): self.currentUser = user
    case .failure(let error): print(error.localizedDescription)
    }
}

// Multiple instances, completion receives Result<[User], Error>
User.mocks(count: 5) { result in
    self.userList = (try? result.get()) ?? []
}
```

> **Note:** The completion is called on the main thread.

### 4. Use in SwiftUI Previews

```swift
#if DEBUG
private struct UserCardPreview: View {
    @State private var user: User?

    var body: some View {
        Group {
            if let user { UserCard(user: user) } else { ProgressView() }
        }
        .task { user = try? await User.mock() }   // iOS 15+
    }
}

#Preview { UserCardPreview() }
#endif
```

### 5. Use in XCTest

```swift
final class UserTests: XCTestCase {
    func testUserDisplayName() async throws {
        let user = try await User.mock()
        XCTAssertFalse(user.name.isEmpty)
    }
}
```

---

## Cache

MockableKit includes a **disk-backed cache** that stores LLM responses in the system caches directory under `MockableKit/`. Cache keys are a stable FNV-1a hash of the type name, schema, count, locale, and model, so the key changes automatically whenever any of those inputs change.

### Behaviour

- Cache is **enabled by default** (`cacheEnabled = true` on `MockableConfiguration.shared`).
- A cache hit skips the network call entirely and returns the stored JSON immediately.
- Cache entries **never expire** and persist across app/test process launches.
- When `debugLogging` is on, cache hits are logged: `[MockableKit] Cache hit for key: mock_<hash>`.

### Disabling the cache globally

```swift
MockableConfiguration.shared.cacheEnabled = false
```

### Disabling the cache per call

```swift
let freshUser = try await User.mock(cacheEnabled: false)

User.mock(cacheEnabled: false) { result in
    self.currentUser = try? result.get()
}
```

### Clearing the cache

```swift
// Deletes all cached responses from disk
MockableConfiguration.clearCache()
```

---

## Recorded Mocks

The cache lives on one machine. To give your whole team and CI the same data without an API key, save the responses in your project and commit them:

```swift
// In Tests/YourAppTests/SomeTests.swift: saves to Tests/MockRecordings
MockableConfiguration.shared.recordingsDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("MockRecordings")
```

- Run once with a key to create the files, such as `User_1_mock_<hash>.json`. Later runs read them and need no key or network.
- The LLM is called again only when the type, `mockContext`, count, or locale changes. The provider and model don't matter.
- Delete a file to record it again. `clearCache()` doesn't touch recordings, and `cacheEnabled: false` skips them.
- This works on macOS and in simulators. A physical device can't reach your project folder.

---

## Custom Context

Override `mockContext` to give the LLM more hints about what your type represents:

```swift
struct Article: Mockable {
    static var mockContext: String { "Tech news article" }

    let headline: String
    let author: String
    let publishedAt: String  // LLM will generate a date string
    let readTimeMinutes: Int
}
```

---

## Supported Types

MockableKit automatically handles:

| Swift Type          | Generated Example         |
|---------------------|---------------------------|
| `String`            | Context-aware text        |
| `Int` / `Double` / `Float` | Realistic numbers  |
| `Bool`              | `true` or `false`         |
| `Decimal`           | Realistic numbers         |
| `Date`              | ISO 8601 date-time        |
| `UUID` / `URL` / `Data` | Valid UUID, URL, Base64 |
| `CaseIterable` enum with raw values | One of its cases |
| `[T]` / `[[T]]`     | Array of any supported type, including lists of objects inside lists |
| `[String: T]`       | JSON object               |
| Nested `Decodable`  | Nested JSON object        |
| `Optional<T>`       | A value; Gemini may also return `null` |

Enums must be `CaseIterable`, because Swift offers no other way to discover their values. A required field with an unreadable type throws `MockableError.unsupportedField`; an optional one is left out and decodes as `nil`. Recursive types such as a tree stop after one level.

Every provider receives a JSON schema of your type. Claude and OpenAI can't enforce one for dictionaries or recursive types, so those types are described in the prompt only.

---

## Error Handling

Requests that hit a rate limit or an overloaded service (429, 503, 529) are retried up to two times.

```swift
do {
    let user = try await User.mock()
} catch MockableError.missingAPIKey {
    print("Set MockableConfiguration.shared.apiKey first")
} catch MockableError.apiError(let code, let body) {
    print("API error \(code): \(body)")
} catch MockableError.invalidResponse(let message) {
    print(message) // e.g. the JSON was cut off: raise maxTokens
} catch MockableError.unsupportedField(let field) {
    print("Can't read \(field)")
} catch MockableError.decodingFailed(let json, let error) {
    print("Bad JSON: \(json)")
    print("Decode error: \(error)")
} catch {
    print(error.localizedDescription)
}
```

---

## Project Structure

```
MockableKit/
├── Package.swift
├── Sources/
│   └── MockableKit/
│       ├── MockableKit.swift            # Public protocol + extensions (async & completion)
│       ├── MockableConfiguration.swift  # Settings struct: provider, API key, model, locale, cache
│       ├── MockableProvider.swift       # Gemini, Claude, and OpenAI requests and responses
│       ├── MockEngine.swift             # LLM call, prompt building, cache integration
│       ├── MockCache.swift              # Disk-backed FNV-1a keyed cache
│       ├── SchemaExtractor.swift        # Probe decoder + field extraction
│       └── MockableError.swift          # Error types
└── Tests/
    └── MockableKitTests/
        └── MockableKitTests.swift
```

---

## Important Notes

- **Debug only**, Don't ship MockableKit calls or your API key in a release build. Use it in tests and previews.
- **API key security**, Never hardcode your key. Read it from the environment in CI, e.g. `ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]`.
- **Async**, All `async throws` overloads require iOS 13+ with Swift Concurrency back-deployment or a wrapping `Task {}`.
- **Completion handlers**, The `(Result<Self, Error>) -> Void` overloads are available for all supported platforms and require no concurrency runtime support at the call site.
- **Thread safety**, `MockCache` is an `actor`; all reads and writes are safe from any thread or task.

---

## License

MockableKit is available under the MIT license.

---

*Keywords: Swift mock data generator, Decodable mock Swift, XCTest mock data, SwiftUI preview mock data, AI test data Swift, Gemini Swift package, Swift Package Manager testing tools*
