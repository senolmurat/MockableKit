import XCTest
@testable import MockableKit

struct Label: Decodable { let id: Int; let text: String }
struct Line: Decodable { let sku: String; let status: Status?; let labels: [Label] }
struct Parcel: Decodable { let code: String; let lines: [Line] }
/// Lists of objects inside lists of objects.
struct Order: Mockable { let id: Int; let parcels: [Parcel]; let matrix: [[Label]]; let note: String? }

final class ProviderTests: XCTestCase {

    private func send(_ provider: MockableProvider, _ fields: [FieldDescriptor], count: Int = 1) throws -> (URLRequest, [String: Any]) {
        let request = try provider.request(
            system: "S", prompt: "P", fields: fields, count: count,
            configuration: MockableConfiguration(provider: provider, apiKey: "secret", maxTokens: 10)
        )
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
        return (request, try XCTUnwrap(body as? [String: Any]))
    }

    /// Follows keys through nested dictionaries.
    private func dig(_ value: Any?, _ path: String...) -> Any? {
        path.reduce(value) { ($0 as? [String: Any])?[$1] }
    }

    func testModelFollowsProviderUntilSet() {
        var settings = MockableConfiguration()
        XCTAssertEqual(settings.model, MockableProvider.gemini.defaultModel)
        settings.provider = .claude
        XCTAssertEqual(settings.model, MockableProvider.claude.defaultModel)
        settings.model = "custom"
        settings.provider = .openAI
        XCTAssertEqual(settings.model, "custom")
    }

    func testGeminiRequest() throws {
        let (request, body) = try send(.gemini, SchemaExtractor.extract(from: Account.self), count: 2)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "secret")
        XCTAssertFalse(try XCTUnwrap(request.url?.absoluteString).contains("secret"))
        XCTAssertEqual(dig(body, "generationConfig", "responseMimeType") as? String, "application/json")
        XCTAssertEqual(dig(body, "generationConfig", "responseJsonSchema", "type") as? String, "array")
    }

    func testClaudeRequest() throws {
        let (request, body) = try send(.claude, SchemaExtractor.extract(from: Order.self), count: 2)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "secret")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "anthropic-version"))
        XCTAssertEqual(body["max_tokens"] as? Int, 10)
        XCTAssertNil(body["temperature"], "current Claude models reject it")

        let schema = dig(body, "output_config", "format", "schema")
        XCTAssertEqual(dig(schema, "type") as? String, "object")
        XCTAssertNil(dig(schema, "properties", "items", "minItems"), "Claude rejects bounds above 1")
        let order = dig(schema, "properties", "items", "items")
        XCTAssertEqual(dig(order, "required") as? [String], ["id", "matrix", "note", "parcels"])
        XCTAssertEqual(dig(order, "properties", "note", "type") as? String, "string")

        let line = dig(order, "properties", "parcels", "items", "properties", "lines", "items")
        XCTAssertEqual(dig(line, "properties", "status", "enum") as? [String], ["active", "blocked"])
        XCTAssertEqual(dig(line, "properties", "labels", "items", "properties", "text", "type") as? String, "string")
        XCTAssertEqual(dig(order, "properties", "matrix", "items", "items", "additionalProperties") as? Bool, false)
    }

    func testOpenAIRequest() throws {
        let (request, body) = try send(.openAI, SchemaExtractor.extract(from: Order.self), count: 2)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(dig(body, "text", "format", "strict") as? Bool, true)
        XCTAssertEqual(dig(body, "text", "format", "schema", "type") as? String, "object")
        XCTAssertEqual(dig(body, "text", "format", "schema", "properties", "items", "minItems") as? Int, 2)
    }

    func testTypesStrictModeCannotExpressSendNoSchema() throws {
        for fields in [SchemaExtractor.extract(from: Account.self), SchemaExtractor.extract(from: Node.self)] {
            XCTAssertNil(try send(.claude, fields).1["output_config"])
            XCTAssertEqual(dig(try send(.openAI, fields).1, "text", "format", "type") as? String, "json_object")
        }
    }

    func testResponsesAreRead() throws {
        let replies: [(MockableProvider, String)] = [
            (.gemini, #"{"candidates":[{"content":{"parts":[{"text":"{}"}]},"finishReason":"STOP"}]}"#),
            (.claude, #"{"content":[{"type":"thinking","thinking":""},{"type":"text","text":"{}"}],"stop_reason":"end_turn"}"#),
            (.openAI, #"{"status":"completed","incomplete_details":null,"output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"{}"}]}]}"#)
        ]
        for (provider, reply) in replies { XCTAssertEqual(try provider.text(from: Data(reply.utf8)), "{}") }
    }

    func testCutOffAndRefusedResponsesThrow() {
        let replies: [(MockableProvider, String, String)] = [
            (.gemini, #"{"candidates":[{"content":{"parts":[{"text":"{"}]},"finishReason":"MAX_TOKENS"}]}"#, "maxTokens"),
            (.gemini, #"{"candidates":[{"content":{},"finishReason":"SAFETY"}]}"#, "SAFETY"),
            (.claude, #"{"content":[{"type":"text","text":"{"}],"stop_reason":"max_tokens"}"#, "maxTokens"),
            (.claude, #"{"content":[],"stop_reason":"refusal"}"#, "refusal"),
            (.openAI, #"{"output":[],"incomplete_details":{"reason":"max_output_tokens"}}"#, "maxTokens"),
            (.openAI, #"{"output":[{"content":[{"type":"refusal","refusal":"no"}]}]}"#, "refusal")
        ]
        for (provider, reply, expected) in replies {
            XCTAssertThrowsError(try provider.text(from: Data(reply.utf8))) {
                XCTAssertTrue($0.localizedDescription.contains(expected), "\($0.localizedDescription)")
            }
        }
    }

    func testWrappedNestedListsDecode() throws {
        let label = #"{"id":1,"text":"a]"}"#
        let order = #"{"id":1,"parcels":[{"code":"c","lines":[{"sku":"s","status":"active","labels":[\#(label)]}]}],"matrix":[[\#(label)]],"note":"n"}"#
        for reply in [#"{"items":[\#(order),\#(order)]}"#, "```json\n[\(order),\(order)]\n```"] {
            let orders = try MockEngine.decode([Order].self, from: MockEngine.listJSON(in: reply))
            XCTAssertEqual(orders.count, 2)
            XCTAssertEqual(orders[1].parcels[0].lines[0].labels[0].text, "a]")
            XCTAssertEqual(orders[1].matrix[0][0].id, 1)
        }
    }
}
