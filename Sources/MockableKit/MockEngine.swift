// MockEngine.swift
// MockableKit

import Foundation

/// Internal engine that uses Mirror reflection to extract field metadata
/// and calls the configured LLM to generate realistic JSON mock data.
internal class MockEngine {

    static let shared = MockEngine()
    private init() {}

    // MARK: - Public Interface

    func generate<T: Mockable>(
        for type: T.Type,
        configuration: MockableConfiguration,
        cacheEnabled: Bool? = nil
    ) async throws -> T {
        try await produce(T.self, for: type, count: 1, configuration: configuration, cacheEnabled: cacheEnabled)
    }

    func generateArray<T: Mockable>(
        for type: T.Type,
        count: Int,
        configuration: MockableConfiguration,
        cacheEnabled: Bool? = nil
    ) async throws -> [T] {
        guard count > 0 else { return [] }
        // A count of 1 asks the LLM for a bare object, not an array.
        if count == 1 {
            return [try await generate(for: type, configuration: configuration, cacheEnabled: cacheEnabled)]
        }
        return try await produce([T].self, for: type, count: count, configuration: configuration, cacheEnabled: cacheEnabled)
    }

    // MARK: - Cache-aware Generation

    private func produce<T: Mockable, Output: Decodable>(
        _ output: Output.Type,
        for type: T.Type,
        count: Int,
        configuration: MockableConfiguration,
        cacheEnabled: Bool?
    ) async throws -> Output {
        let schema = try SchemaExtractor.completeSchema(of: type)
        let shouldCache = cacheEnabled ?? configuration.cacheEnabled
        let recordings = configuration.recordingsDirectory
        var key = MockCache.buildKey(
            typeName: type.mockContext,
            schema: schema,
            count: count,
            locale: configuration.locale,
            // Recordings must match on machines that use another provider or none.
            model: recordings == nil ? configuration.model : ""
        )
        if recordings != nil {
            // A readable name, so a recording is easy to find and delete.
            let name = String(describing: type).filter { $0.isLetter || $0.isNumber }
            key = "\(name)_\(count)_\(key)"
        }

        // A cached response that no longer decodes is ignored and replaced.
        if shouldCache, let cached = await MockCache.shared.get(key: key, in: recordings),
           let value = try? Self.decode(output, from: cached) {
            if configuration.debugLogging {
                print("[MockableKit] Cache hit for key: \(key)")
            }
            return value
        }

        let json = try await callLLM(
            typeName: type.mockContext,
            schema: schema,
            count: count,
            configuration: configuration
        )
        if configuration.debugLogging {
            print("[MockableKit] Generated JSON:\n\(json)")
        }

        let value = try Self.decode(output, from: json)
        // Cache only what decoded, so one bad response can't fail every later call.
        if shouldCache {
            do {
                try await MockCache.shared.set(key: key, value: json, in: recordings)
            } catch where recordings == nil {
                // The system cache is only a shortcut; a recording that can't be saved must be reported.
            }
        }
        return value
    }

    // MARK: - Decoding

    static func decode<Output: Decodable>(_ type: Output.Type, from json: String) throws -> Output {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            // JSONDecoder's own default format
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            let formats: [ISO8601DateFormatter.Options] = [
                .withInternetDateTime, [.withInternetDateTime, .withFractionalSeconds], .withFullDate
            ]
            for format in formats {
                formatter.formatOptions = format
                if let date = formatter.date(from: text) { return date }
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
        }

        do {
            return try decoder.decode(type, from: Data(json.utf8))
        } catch {
            throw MockableError.decodingFailed(json, error)
        }
    }

    // MARK: - LLM Call

    private func callLLM(
        typeName: String,
        schema: [FieldDescriptor],
        count: Int,
        configuration: MockableConfiguration
    ) async throws -> String {
        guard !configuration.apiKey.isEmpty else {
            throw MockableError.missingAPIKey
        }

        let provider = configuration.provider
        let request = try provider.request(
            system: systemPrompt,
            prompt: buildPrompt(
                typeName: typeName,
                schema: schema,
                count: count,
                locale: configuration.locale,
                wrapsList: provider.wrapsLists
            ),
            fields: schema,
            count: count,
            configuration: configuration
        )

        let (data, httpResponse) = try await Self.send(request)

        guard httpResponse.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw MockableError.apiError(httpResponse.statusCode, body)
        }

        let text = try provider.text(from: data)
        return count == 1 ? stripMarkdown(from: text) : Self.listJSON(in: text)
    }

    /// Sends `request`, and again up to two times while the service is rate limited or overloaded.
    private static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw MockableError.networkError("Invalid response type")
            }
            guard attempt < 2, let delay = retryDelay(
                status: httpResponse.statusCode,
                retryAfter: httpResponse.value(forHTTPHeaderField: "Retry-After"),
                attempt: attempt
            ) else {
                return (data, httpResponse)
            }
            attempt += 1
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Seconds to wait before trying again, or `nil` when it wouldn't help soon.
    static func retryDelay(status: Int, retryAfter: String?, attempt: Int) -> Double? {
        guard [429, 503, 529].contains(status) else { return nil }
        guard let seconds = retryAfter.flatMap(Double.init) else { return Double(1 << attempt) }
        return (0...10).contains(seconds) ? seconds : nil
    }

    /// The outermost JSON array in `text`, which drops an `{"items": ...}` wrapper or a code fence.
    static func listJSON(in text: String) -> String {
        guard let start = text.firstIndex(of: "["), let end = text.lastIndex(of: "]"), start < end else { return text }
        return String(text[start...end])
    }

    // MARK: - Prompt Building

    private var systemPrompt: String {
        """
        You are a mock data generator. Your only job is to return valid JSON.
        - Never include explanations, markdown, or code fences.
        - Never add fields that weren't asked for.
        - Generate realistic, varied data that fits the field names and types.
        - For arrays, generate 3 items unless a count is specified.
        - For arrays of objects, each item must match the nested schema exactly.
        - For single objects, return a JSON object.
        - Match the exact field names provided (case-sensitive).
        - Output numeric types (Int, Double, Float, Decimal) as JSON numbers, not strings.
        """
    }

    private func buildPrompt(typeName: String, schema: [FieldDescriptor], count: Int, locale: String, wrapsList: Bool) -> String {
        let fieldsDescription = renderFields(schema, indent: "  ")

        if count == 1 {
            return """
            Generate a single mock JSON object for a Swift struct called "\(typeName)".
            Use \(locale) locale for names, addresses, and locale-specific content.

            Schema:
            \(fieldsDescription)

            Return only the JSON object.
            """
        } else {
            return """
            Generate \(count) mock JSON objects for a Swift struct called "\(typeName)".
            Use \(locale) locale for names, addresses, and locale-specific content.
            Make each object distinct and varied.

            Schema:
            \(fieldsDescription)

            \(wrapsList
                ? "Return only a JSON object whose \"items\" array holds the \(count) objects."
                : "Return only a JSON array of \(count) objects.")
            """
        }
    }
    
    private func stripMarkdown(from text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("```json") {
            result = String(result.dropFirst(7))
        } else if result.hasPrefix("```") {
            result = String(result.dropFirst(3))
        }
        if result.hasSuffix("```") {
            result = String(result.dropLast(3))
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// Recursively renders fields with indentation for nested types.
    ///
    /// Output example:
    /// ```
    ///   - items: [Item]
    ///     - name: String? (optional)
    ///     - count: Int? (optional)
    ///   - title: String
    /// ```
    private func renderFields(_ fields: [FieldDescriptor], indent: String) -> String {
        fields.map { field in
            let optional = field.isOptional ? " (optional)" : ""
            var line = "\(indent)- \(field.name): \(field.typeName)\(optional)"

            let value = field.element.first ?? field
            if !value.allowedValues.isEmpty {
                line += " (one of: \(value.allowedValues.map { "\($0)" }.joined(separator: ", ")))"
            } else if let hint = value.hint {
                line += " (\(hint))"
            } else if field.isArray, field.element.isEmpty {
                line += " (always an empty array)"
            }

            if !field.nestedFields.isEmpty {
                let childIndent = indent + "  "
                let childLines = renderFields(field.nestedFields, indent: childIndent)
                line += "\n\(childLines)"
            }

            return line
        }.joined(separator: "\n")
    }

}

// MARK: - JSON Schema Builder

/// Builds a JSON Schema from extracted `FieldDescriptor`s.
internal enum JSONSchemaBuilder {

    static func build(fields: [FieldDescriptor], count: Int, includePropertyOrdering: Bool) -> [String: Any] {
        let objectSchema = objectSchema(
            fields: fields,
            includePropertyOrdering: includePropertyOrdering
        )

        if count == 1 {
            return objectSchema
        }

        return [
            "type": "array",
            "items": objectSchema,
            "minItems": count,
            "maxItems": count
        ]
    }

    /// Rewrites `schema` for Claude and OpenAI, whose strict modes need an object root and every field required.
    /// Optional fields lose `null` and always get a value: Claude caps nullable fields at 16 on some models.
    /// Returns `nil` for what strict mode can't express: dictionaries and arrays that must stay empty.
    static func strict(_ schema: [String: Any], keepArrayBounds: Bool) -> [String: Any]? {
        guard schema["type"] as? String == "array" else {
            return strictValue(schema, keepArrayBounds: keepArrayBounds)
        }
        return strictValue(
            ["type": "object", "properties": ["items": schema]],
            keepArrayBounds: keepArrayBounds
        )
    }

    private static func strictValue(_ schema: [String: Any], keepArrayBounds: Bool) -> [String: Any]? {
        var result = schema
        if let types = schema["type"] as? [String] { result["type"] = types.first }
        if let values = schema["enum"] as? [Any] { result["enum"] = values.filter { !($0 is NSNull) } }

        switch result["type"] as? String {
        case "array":
            guard schema["maxItems"] as? Int != 0,
                  let items = schema["items"] as? [String: Any],
                  let strictItems = strictValue(items, keepArrayBounds: keepArrayBounds) else { return nil }
            result["items"] = strictItems
            if !keepArrayBounds {
                result["minItems"] = nil
                result["maxItems"] = nil
            }
        case "object":
            guard let properties = schema["properties"] as? [String: [String: Any]] else { return nil }
            var strictProperties: [String: Any] = [:]
            for (name, property) in properties {
                guard let value = strictValue(property, keepArrayBounds: keepArrayBounds) else { return nil }
                strictProperties[name] = value
            }
            result["properties"] = strictProperties
            result["required"] = properties.keys.sorted()
            result["additionalProperties"] = false
        default:
            break
        }
        return result
    }

    private static func objectSchema(
        fields: [FieldDescriptor],
        includePropertyOrdering: Bool
    ) -> [String: Any] {
        var properties: [String: Any] = [:]
        var required: [String] = []

        for field in fields {
            properties[field.name] = propertySchema(for: field, includePropertyOrdering: includePropertyOrdering)
            if !field.isOptional {
                required.append(field.name)
            }
        }

        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false
        ]

        if !required.isEmpty {
            schema["required"] = required
        }

        if includePropertyOrdering {
            schema["propertyOrdering"] = fields.map(\.name)
        }

        return schema
    }

    private static func propertySchema(
        for field: FieldDescriptor,
        includePropertyOrdering: Bool
    ) -> [String: Any] {
        var schema = valueSchema(for: field, includePropertyOrdering: includePropertyOrdering)
        let hint = (field.element.first ?? field).hint.map { ", \($0)" } ?? ""
        schema["description"] = "Swift \(field.typeName) field named \(field.name)\(hint)"
        return nullableIfNeeded(schema, isOptional: field.isOptional)
    }

    private static func valueSchema(
        for field: FieldDescriptor,
        includePropertyOrdering: Bool
    ) -> [String: Any] {
        if field.isArray {
            guard let element = field.element.first else {
                return ["type": "array", "items": ["type": "object"], "maxItems": 0]
            }
            var schema: [String: Any] = [
                "type": "array",
                "items": valueSchema(for: element, includePropertyOrdering: includePropertyOrdering)
            ]
            if element.typeName == "String", field.name.lowercased().contains("tag") {
                schema["minItems"] = 3
                schema["maxItems"] = 5
            } else if !element.nestedFields.isEmpty {
                schema["minItems"] = 3
                schema["maxItems"] = 3
            }
            return schema
        }

        if let value = field.nestedFields.first, value.name == FieldDescriptor.anyKey {
            return [
                "type": "object",
                "additionalProperties": valueSchema(for: value, includePropertyOrdering: includePropertyOrdering)
            ]
        }
        if !field.nestedFields.isEmpty {
            return objectSchema(fields: field.nestedFields, includePropertyOrdering: includePropertyOrdering)
        }

        guard let type = primitiveJSONType(for: field.wireType ?? field.typeName) else { return ["type": "object"] }
        var schema: [String: Any] = ["type": type]
        if !field.allowedValues.isEmpty { schema["enum"] = field.allowedValues }
        return schema
    }

    private static func nullableIfNeeded(_ schema: [String: Any], isOptional: Bool) -> [String: Any] {
        guard isOptional, let type = schema["type"] as? String else { return schema }
        var copy = schema
        copy["type"] = [type, "null"]
        if let values = schema["enum"] as? [Any] { copy["enum"] = values + [NSNull()] }
        return copy
    }

    private static func primitiveJSONType(for typeName: String) -> String? {
        switch typeName {
        case "Bool": return "boolean"
        case "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64":
            return "integer"
        case "Double", "Float", "Decimal":
            return "number"
        case "String":
            return "string"
        default:
            return nil
        }
    }
}
