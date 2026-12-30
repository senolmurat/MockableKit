// MockableProvider.swift
// MockableKit

import Foundation

/// The LLM services MockableKit can call.
public enum MockableProvider: String, CaseIterable, Sendable {
    /// Google Gemini. Keys: https://aistudio.google.com/app/apikey
    case gemini
    /// Anthropic Claude. Keys: https://platform.claude.com/settings/keys
    case claude
    /// OpenAI. Keys: https://platform.openai.com/api-keys
    case openAI

    /// The model used when `MockableConfiguration.model` isn't set.
    public var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash-lite"
        case .claude: return "claude-haiku-5-5"
        case .openAI: return "gpt-6-luna"
        }
    }
}

// MARK: - Request

extension MockableProvider {

    /// Claude and OpenAI only accept an object at the root, so lists travel inside `{"items": [...]}`.
    var wrapsLists: Bool { self != .gemini }

    func request(
        system: String,
        prompt: String,
        fields: [FieldDescriptor],
        count: Int,
        configuration: MockableConfiguration
    ) throws -> URLRequest {
        let model = configuration.model
        let endpoint: String
        let headers: [String: String]
        let body: [String: Any]

        let schema = JSONSchemaBuilder.build(
            fields: fields,
            count: count,
            includePropertyOrdering: self == .gemini && model.contains("2.0")
        )

        switch self {
        case .gemini:
            endpoint = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
            headers = ["x-goog-api-key": configuration.apiKey]
            body = [
                "contents": [["parts": [["text": system + "\n\n" + prompt]]]],
                "generationConfig": [
                    "maxOutputTokens": configuration.maxTokens,
                    "temperature": 0.8,        // Some variation so mocks aren't identical
                    // Google marks this pair as deprecated in favour of `responseFormat`, but
                    // gemini-2.5-flash-lite (our default) ignores the schema there (checked 2026-12-30).
                    "responseMimeType": "application/json",
                    "responseJsonSchema": schema
                ] as [String: Any]
            ]

        case .claude:
            endpoint = "https://api.anthropic.com/v1/messages"
            headers = ["x-api-key": configuration.apiKey, "anthropic-version": "2026-10-21"]
            var claudeBody: [String: Any] = [
                "model": model,
                "max_tokens": configuration.maxTokens,
                "system": system,
                "messages": [["role": "user", "content": prompt]]
            ]
            // Without a schema (dictionaries, recursive types) the prompt alone describes the fields.
            if let strict = JSONSchemaBuilder.strict(schema, keepArrayBounds: false) {
                claudeBody["output_config"] = ["format": ["type": "json_schema", "schema": strict] as [String: Any]]
            }
            body = claudeBody

        case .openAI:
            endpoint = "https://api.openai.com/v1/responses"
            headers = ["Authorization": "Bearer \(configuration.apiKey)"]
            let format: [String: Any]
            if let strict = JSONSchemaBuilder.strict(schema, keepArrayBounds: true) {
                format = ["type": "json_schema", "name": "mock", "schema": strict, "strict": true]
            } else {
                format = ["type": "json_object"]
            }
            body = [
                "model": model,
                "max_output_tokens": configuration.maxTokens,
                "instructions": system,
                "input": prompt,
                "text": ["format": format]
            ]
        }

        guard let url = URL(string: endpoint) else {
            throw MockableError.networkError("Invalid model name: \(model)")
        }
        // Models that think first can take longer than the default 60 seconds.
        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // Sorted keys keep the schema identical between calls, so providers can reuse the compiled one.
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return request
    }
}

// MARK: - Response

extension MockableProvider {

    /// The generated text, or an error when the model stopped before finishing it.
    func text(from data: Data) throws -> String {
        let text: String?
        let stopReason: String?
        do {
            let decoder = JSONDecoder()
            switch self {
            case .gemini:
                let candidate = try decoder.decode(GeminiResponse.self, from: data).candidates?.first
                text = candidate?.content?.parts?.compactMap(\.text).joined()
                stopReason = candidate?.finishReason == "STOP" ? nil : candidate?.finishReason
            case .claude:
                let response = try decoder.decode(ClaudeResponse.self, from: data)
                text = response.content.last { $0.type == "text" }?.text
                stopReason = response.stop_reason == "end_turn" ? nil : response.stop_reason
            case .openAI:
                let response = try decoder.decode(OpenAIResponse.self, from: data)
                let parts = response.output.flatMap { $0.content ?? [] }
                text = parts.last { $0.type == "output_text" }?.text
                let refusal = parts.contains { $0.type == "refusal" } ? "refusal" : nil
                stopReason = response.incomplete_details?.reason ?? refusal
            }
        } catch {
            throw MockableError.invalidResponse("Unexpected \(rawValue) response: \(String(decoding: data, as: UTF8.self))")
        }

        switch stopReason {
        case nil:
            break
        case "MAX_TOKENS", "max_tokens", "max_output_tokens":
            throw MockableError.invalidResponse("The JSON was cut off. Raise MockableConfiguration.maxTokens or ask for fewer items.")
        case let reason?:
            throw MockableError.invalidResponse("\(rawValue) stopped early: \(reason)")
        }
        guard let text, !text.isEmpty else {
            throw MockableError.invalidResponse("Empty content from \(rawValue)")
        }
        return text
    }
}

private struct GeminiResponse: Decodable {
    struct Candidate: Decodable { let content: Content?; let finishReason: String? }
    struct Content: Decodable { let parts: [Part]? }
    struct Part: Decodable { let text: String? }
    let candidates: [Candidate]?
}

private struct ClaudeResponse: Decodable {
    struct Block: Decodable { let type: String; let text: String? }
    let content: [Block]
    let stop_reason: String?
}

private struct OpenAIResponse: Decodable {
    struct Item: Decodable { let content: [Part]? }
    struct Part: Decodable { let type: String; let text: String? }
    struct Incomplete: Decodable { let reason: String? }
    let output: [Item]
    let incomplete_details: Incomplete?
}
