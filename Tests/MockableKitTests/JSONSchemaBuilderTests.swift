import XCTest
@testable import MockableKit

final class JSONSchemaBuilderTests: XCTestCase {

    func testSingleObjectSchema() {
        let fields = SchemaExtractor.extract(from: User.self)
        let schema = JSONSchemaBuilder.build(fields: fields, count: 1, includePropertyOrdering: false)

        XCTAssertEqual(schema["type"] as? String, "object")
        let properties = schema["properties"] as? [String: Any]
        XCTAssertNotNil(properties)
        XCTAssertEqual((properties?["id"] as? [String: Any])?["type"] as? String, "integer")
        XCTAssertEqual((properties?["name"] as? [String: Any])?["type"] as? [String], ["string", "null"])
        XCTAssertEqual((properties?["isActive"] as? [String: Any])?["type"] as? [String], ["boolean", "null"])
    }

    func testArrayResponseSchema() {
        let fields = SchemaExtractor.extract(from: User.self)
        let schema = JSONSchemaBuilder.build(fields: fields, count: 3, includePropertyOrdering: false)

        XCTAssertEqual(schema["type"] as? String, "array")
        XCTAssertEqual(schema["minItems"] as? Int, 3)
        XCTAssertEqual(schema["maxItems"] as? Int, 3)

        let items = schema["items"] as? [String: Any]
        XCTAssertEqual(items?["type"] as? String, "object")
    }

    func testNestedArrayItemsUseObjectSchema() {
        let fields = SchemaExtractor.extract(from: ComplexStruct.self)
        let itemsField = fields.first { $0.name == "items" }
        XCTAssertFalse(itemsField?.nestedFields.isEmpty ?? true)

        let schema = JSONSchemaBuilder.build(fields: fields, count: 1, includePropertyOrdering: false)
        let properties = schema["properties"] as? [String: Any]
        let items = properties?["items"] as? [String: Any]
        let itemSchema = items?["items"] as? [String: Any]
        let itemProperties = itemSchema?["properties"] as? [String: Any]

        XCTAssertEqual(items?["type"] as? String, "array")
        XCTAssertEqual(itemSchema?["type"] as? String, "object")
        XCTAssertNotNil(itemProperties?["name"])
        XCTAssertNotNil(itemProperties?["age"])
    }
}
