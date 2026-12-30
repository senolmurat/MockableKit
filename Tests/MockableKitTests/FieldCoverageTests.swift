import XCTest
@testable import MockableKit

enum Status: String, Decodable, CaseIterable { case active, blocked }
enum Level: Int, Decodable, CaseIterable { case low = 1, high = 2 }
enum Hidden: String, Decodable { case a, b }   // not CaseIterable: its values can't be discovered

struct Account: Mockable {
    let id: UUID
    let website: URL
    let status: Status
    let level: Level
    let created: Date
    let balance: Decimal
    let avatar: Data
    let history: [Status]
    let links: [URL]
    let scores: [String: Int]
    let nickname: String?
    let backup: URL?
    let previous: Status?
    let last: String
}
struct D5: Decodable { let id: UUID; let end: String }
struct D4: Decodable { let d5: D5; let end: String }
struct D3: Decodable { let d4: D4; let end: String }
struct D2: Decodable { let d3: D3; let end: String }
struct D1: Mockable { let d2: D2; let end: String }
struct Node: Mockable { let name: String; let children: [Node]; let end: String }
struct Grid: Mockable { let rows: [[Int]]; let end: String }
struct Loose: Mockable { let id: Int; let hidden: Hidden?; let end: String }
/// Reads its array by hand instead of relying on `Array`'s own decoder.
struct Manual: Mockable {
    var tags: [String] = []
    let end: String
    enum CodingKeys: String, CodingKey { case tags, end }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .tags)
        while !list.isAtEnd { tags.append(try list.decode(String.self)) }
        end = try c.decode(String.self, forKey: .end)
    }
}

final class FieldCoverageTests: XCTestCase {

    private func names<T: Decodable>(_ type: T.Type) -> [String] { SchemaExtractor.extract(from: type).map(\.name) }
    private func properties<T: Decodable>(_ type: T.Type) -> [String: [String: Any]] {
        let schema = JSONSchemaBuilder.build(fields: SchemaExtractor.extract(from: type), count: 1, includePropertyOrdering: false)
        return schema["properties"] as? [String: [String: Any]] ?? [:]
    }

    func testEveryFieldIsFound() {
        XCTAssertEqual(names(Account.self), ["id", "website", "status", "level", "created", "balance", "avatar",
                                             "history", "links", "scores", "nickname", "backup", "previous", "last"])
    }

    func testFoundationTypesAreNotObjects() {
        let p = properties(Account.self)
        for name in ["id", "website", "created", "avatar"] { XCTAssertEqual(p[name]?["type"] as? String, "string", name) }
        XCTAssertEqual(p["balance"]?["type"] as? String, "number")
        XCTAssertEqual((p["links"]?["items"] as? [String: Any])?["type"] as? String, "string")
        XCTAssertNotEqual(p["scores"]?["additionalProperties"] as? Bool, false, "a dictionary must accept keys")
    }

    func testEnumsListTheirValues() {
        let p = properties(Account.self)
        XCTAssertEqual(p["status"]?["enum"] as? [String], ["active", "blocked"])
        XCTAssertEqual(p["level"]?["enum"] as? [Int], [1, 2])
        XCTAssertEqual((p["history"]?["items"] as? [String: Any])?["enum"] as? [String], ["active", "blocked"])
    }

    func testOptionalsKeepTheirType() {
        let fields = SchemaExtractor.extract(from: Account.self)
        let nickname = fields.first { $0.name == "nickname" }
        XCTAssertEqual(nickname?.typeName, "String")
        XCTAssertEqual(nickname?.isOptional, true)
        XCTAssertEqual(properties(Account.self)["nickname"]?["type"] as? [String], ["string", "null"])
        XCTAssertEqual(properties(User.self)["basket"]?["type"] as? [String], ["array", "null"])
    }

    func testDeepNestingDoesNotStopTheProbe() {
        XCTAssertEqual(names(D1.self), ["d2", "end"])
        var field = SchemaExtractor.extract(from: D1.self)[0]
        for name in ["d3", "d4", "d5", "id"] {
            guard let next = field.nestedFields.first else { return XCTFail("\(name) missing") }
            XCTAssertEqual(next.name, name)
            field = next
        }
    }

    func testRecursiveTypeEnds() { XCTAssertEqual(names(Node.self), ["name", "children", "end"]) }

    func testArrayOfArrays() {
        XCTAssertEqual(names(Grid.self), ["rows", "end"])
        let row = properties(Grid.self)["rows"]?["items"] as? [String: Any]
        XCTAssertEqual(row?["type"] as? String, "array")
        XCTAssertEqual((row?["items"] as? [String: Any])?["type"] as? String, "integer")
    }

    func testUnreadableOptionalIsLeftOut() { XCTAssertEqual(names(Loose.self), ["id", "end"]) }

    func testHandWrittenInitIsRead() {
        XCTAssertEqual(names(Manual.self), ["tags", "end"])
        XCTAssertEqual((properties(Manual.self)["tags"]?["items"] as? [String: Any])?["type"] as? String, "string")
    }

    func testRequiredUnreadableFieldIsReported() {
        struct Broken: Mockable { let id: Int; let hidden: Hidden; let end: String }
        XCTAssertThrowsError(try SchemaExtractor.completeSchema(of: Broken.self)) { error in
            guard case MockableError.unsupportedField(let field) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(field, "Broken.hidden (Hidden)")
        }
        XCTAssertNoThrow(try SchemaExtractor.completeSchema(of: Account.self))
    }

    func testRequestMatchesGeminiFormat() throws {
        let schema = JSONSchemaBuilder.build(fields: SchemaExtractor.extract(from: Account.self), count: 2, includePropertyOrdering: false)
        let body = MockEngine.requestBody(prompt: "Hi", responseSchema: schema, maxTokens: 10)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
        let contents = body["contents"] as? [[String: Any]]
        XCTAssertEqual((contents?.first?["parts"] as? [[String: String]])?.first?["text"], "Hi")
        let config = body["generationConfig"] as? [String: Any]
        XCTAssertEqual(config?["responseMimeType"] as? String, "application/json")
        XCTAssertEqual((config?["responseJsonSchema"] as? [String: Any])?["type"] as? String, "array")
    }

    func testDatesDecodeFromTextAndNumbers() throws {
        let dates = try MockEngine.decode([Date].self, from: #"["2026-01-31T09:30:00Z","2026-01-31T09:30:00.000Z","2026-01-31",0]"#)
        XCTAssertEqual(dates[0], dates[1])
        XCTAssertEqual(dates[0].timeIntervalSince(dates[2]), 9.5 * 3600)
        XCTAssertEqual(dates[3], Date(timeIntervalSinceReferenceDate: 0))
    }

    func testCacheKeyFollowsNestedChanges() {
        func key(_ nested: String) -> String {
            let field = FieldDescriptor(name: "a", typeName: "A", isOptional: false,
                                        nestedFields: [FieldDescriptor(name: nested, typeName: "Int", isOptional: false)])
            return MockCache.buildKey(typeName: "T", schema: [field], count: 1, locale: "en", model: "m")
        }
        XCTAssertNotEqual(key("x"), key("y"))
    }
}
