// MockableKitTests.swift
// MockableKitTests

import XCTest
@testable import MockableKit

// MARK: - Test Models

struct User: Mockable {
    let id: Int
    let name: String?
    let email: String?
    let age: Int?
    let bio: String?
    let isActive: Bool?
    let address: Address?
    let basket: [Product]?
}

struct Product: Mockable {
    let id: String?
    let title: String?
    let price: Double?
    let category: String?
    let inStock: Bool?
    let rating: Double?
}

struct Address: Mockable {
    let street: String?
    let city: String?
    let country: String?
    let zipCode: String?
}

struct Article: Mockable {
    static var mockContext: String { "News article" }

    let headline: String
    let author: String
    let publishedAt: String
    let summary: String
    let tags: [String]
}

// MARK: - Schema Extraction Tests (no API key needed)

final class SchemaExtractionTests: XCTestCase {

    func testExtractsUserFields() {
        let schema = SchemaExtractor.extract(from: User.self)

        XCTAssertFalse(schema.isEmpty, "Schema should not be empty")

        let names = schema.map { $0.name }
        XCTAssertTrue(names.contains("id"), "Should extract 'id'")
        XCTAssertTrue(names.contains("name"), "Should extract 'name'")
        XCTAssertTrue(names.contains("email"), "Should extract 'email'")
        XCTAssertTrue(names.contains("age"), "Should extract 'age'")
    }

    func testExtractsCorrectTypes() {
        let schema = SchemaExtractor.extract(from: User.self)
        let typeMap = Dictionary(uniqueKeysWithValues: schema.map { ($0.name, $0.typeName) })

        XCTAssertEqual(typeMap["id"], "Int")
        XCTAssertEqual(typeMap["name"], "String")
        XCTAssertEqual(typeMap["isActive"], "Bool")
    }

    func testProductSchema() {
        let schema = SchemaExtractor.extract(from: Product.self)
        XCTAssertEqual(schema.count, 6)
    }
}

// MARK: - Live API Tests (requires API key)

final class MockableKitLiveTests: XCTestCase {

    /// Runs against the first provider whose key is set.
    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        let keys: [(MockableProvider, String)] = [
            (.gemini, "GEMINI_API_KEY"), (.claude, "ANTHROPIC_API_KEY"), (.openAI, "OPENAI_API_KEY")
        ]
        for (provider, name) in keys {
            guard let key = environment[name], !key.isEmpty else { continue }
            MockableConfiguration.shared = MockableConfiguration(provider: provider, apiKey: key, debugLogging: true)
            return
        }
        throw XCTSkip("Set GEMINI_API_KEY, ANTHROPIC_API_KEY or OPENAI_API_KEY")
    }

    func testGenerateSingleUser() async throws {
        let user = try await User.mock()

        XCTAssertTrue(user.name?.isEmpty == false, "Name should not be empty")
        XCTAssertTrue(user.email?.isEmpty == false, "Email should not be empty")
        XCTAssertNotNil(user.age)
        XCTAssertTrue(user.bio?.isEmpty == false, "Bio should not be empty")
        XCTAssertNotNil(user.isActive)
        XCTAssertNotNil(user.address)
        XCTAssertNotNil(user.basket)
        XCTAssertTrue(user.basket?.isEmpty == false)
        XCTAssertTrue(user.basket?.first?.id?.isEmpty == false)
    }

    func testGenerateMultipleProducts() async throws {
        let products = try await Product.mocks(count: 3)

        XCTAssertEqual(products.count, 3)
    }

    func testCustomMockContext() async throws {
        let article = try await Article.mock()
        XCTAssertFalse(article.headline.isEmpty)
    }

    func testEveryFieldTypeDecodes() async throws {
        let accounts = try await Account.mocks(count: 2, cacheEnabled: false)
        XCTAssertEqual(accounts.count, 2)
        XCTAssertFalse(accounts[0].last.isEmpty)

        let one = try await Account.mocks(count: 1, cacheEnabled: false)
        XCTAssertEqual(one.count, 1)
    }

    func testRecursiveTypeDecodes() async throws {
        let node = try await Node.mock(cacheEnabled: false)
        XCTAssertFalse(node.children.isEmpty)
    }

    func testNestedListsDecode() async throws {
        let orders = try await Order.mocks(count: 2, cacheEnabled: false)
        XCTAssertEqual(orders.count, 2)
        XCTAssertFalse(try XCTUnwrap(orders[0].parcels.first?.lines.first?.labels).isEmpty)
        XCTAssertFalse(try XCTUnwrap(orders[0].matrix.first).isEmpty)
    }
}
