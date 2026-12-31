// SchemaExtractor.swift
// MockableKit

import Foundation

/// Describes a single field of a struct, optionally with nested fields.
public struct FieldDescriptor {
    public let name: String
    public let typeName: String
    public internal(set) var isOptional: Bool
    public let nestedFields: [FieldDescriptor]  // populated for nested Decodable types

    /// True when the JSON value is an array (`[T]`, `Set<T>`, ...).
    var isArray = false
    /// The array's element. Empty when the array must stay empty (recursive types).
    var element: [FieldDescriptor] = []
    /// The primitive that appears in the JSON when it differs from `typeName`, e.g. "String" for `UUID`.
    var wireType: String?
    /// Every raw value of a `CaseIterable` enum.
    var allowedValues: [Any] = []
    /// Extra guidance for the LLM, e.g. the date format.
    var hint: String?

    /// The name used for the sample entry that describes a dictionary's values.
    static let anyKey = "<any key>"

    public init(name: String, typeName: String, isOptional: Bool, nestedFields: [FieldDescriptor] = []) {
        self.name = name
        self.typeName = typeName
        self.isOptional = isOptional
        self.nestedFields = nestedFields
    }
}

/// Extracts field names and types from a `Decodable` type without needing
/// a live instance. Uses a probe decoder that intercepts all decode() calls.
internal enum SchemaExtractor {

    /// The fields found before the first unreadable one.
    static func extract<T: Decodable>(from type: T.Type) -> [FieldDescriptor] {
        let probe = CodingKeyProbeDecoder(ancestors: [ObjectIdentifier(type)])
        _ = try? T(from: probe)
        return probe.collectedKeys
    }

    /// Like `extract`, but throws when a required field stops the probe: every field
    /// after it would be missing, so the generated JSON could never be decoded.
    static func completeSchema<T: Decodable>(of type: T.Type) throws -> [FieldDescriptor] {
        let probe = CodingKeyProbeDecoder(ancestors: [ObjectIdentifier(type)])
        do {
            _ = try T(from: probe)
        } catch let error as UnreadableField {
            throw MockableError.unsupportedField("\(type).\(error.path)")
        } catch {
            // A custom init may reject the placeholder values after asking for every field.
        }
        return probe.collectedKeys
    }

    /// Describes `type` and returns a placeholder, so the parent's init can carry on to its next field.
    fileprivate static func probe<T: Decodable>(
        _ type: T.Type,
        name: String,
        ancestors: [ObjectIdentifier]
    ) throws -> (field: FieldDescriptor, value: T) {
        let id = ObjectIdentifier(type)
        let typeName = friendlyTypeName(String(describing: type))

        if let leaf = foundationTypes[id], let value = leaf.placeholder as? T {
            var field = FieldDescriptor(name: name, typeName: typeName, isOptional: false)
            field.wireType = leaf.wireType
            field.hint = leaf.hint
            return (field, value)
        }

        if let enumType = type as? any CaseIterable.Type,
           case let cases = allCases(enumType), let value = cases.first as? T {
            let rawValues = cases.compactMap { item -> Any? in
                guard let item = item as? any RawRepresentable else { return nil }
                return rawValue(item)
            }
            if rawValues.count == cases.count, let first = rawValues.first {
                var field = FieldDescriptor(name: name, typeName: typeName, isOptional: false)
                field.wireType = String(describing: Swift.type(of: first))
                field.allowedValues = rawValues
                return (field, value)
            }
        }

        let isRepeat = ancestors.contains(id)
        var nested = CodingKeyProbeDecoder(ancestors: ancestors + [id], keepCollectionsEmpty: isRepeat)
        let value: T
        do {
            // Only a class that requires itself can get this deep.
            guard ancestors.count < 32 else { throw UnreadableField(path: typeName) }
            do {
                value = try T(from: nested)
            } catch where typeName.hasPrefix("Dictionary<") {
                // e.g. [Int: T], whose keys can't be made from the sample key.
                nested = CodingKeyProbeDecoder(ancestors: ancestors + [id], keepCollectionsEmpty: true)
                value = try T(from: nested)
            }
        } catch let error as UnreadableField {
            throw UnreadableField(path: "\(name).\(error.path)")
        } catch {
            throw UnreadableField(path: "\(name) (\(typeName))")
        }

        let inner = nested.standsFor
        let element = nested.element?() ?? inner?.element.first
        var field = FieldDescriptor(
            name: name,
            typeName: typeName,
            isOptional: false,
            nestedFields: element?.nestedFields ?? inner?.nestedFields ?? nested.collectedKeys
        )
        field.isArray = nested.isArray || inner?.isArray == true
        field.element = element.map { [$0] } ?? []
        field.wireType = inner.map { $0.wireType ?? $0.typeName }
        field.allowedValues = inner?.allowedValues ?? []
        field.hint = inner?.hint
        return (field, value)
    }

    /// Types whose JSON form can't be learned from their own `init(from:)`.
    private static let foundationTypes: [ObjectIdentifier: (placeholder: Any, wireType: String, hint: String?)] = [
        ObjectIdentifier(UUID.self): (UUID(), "String", "RFC 4122 UUID"),
        ObjectIdentifier(URL.self): (URL(fileURLWithPath: "/"), "String", "absolute https URL"),
        ObjectIdentifier(Date.self): (Date(), "String", "ISO 8601 date-time such as 2026-01-31T09:30:00Z"),
        ObjectIdentifier(Data.self): (Data(), "String", "short Base64 text"),
        ObjectIdentifier(Decimal.self): (Decimal(), "Decimal", nil)
    ]

    private static func allCases<E: CaseIterable>(_ type: E.Type) -> [Any] { Array(type.allCases) }
    private static func rawValue<R: RawRepresentable>(_ value: R) -> Any { value.rawValue }

    private static func friendlyTypeName(_ raw: String) -> String {
        if raw.hasPrefix("Optional<"), raw.hasSuffix(">") {
            return friendlyTypeName(String(raw.dropFirst(9).dropLast())) + "?"
        }
        if raw.hasPrefix("Array<"), raw.hasSuffix(">") {
            return "[" + friendlyTypeName(String(raw.dropFirst(6).dropLast())) + "]"
        }
        return raw
    }
}

/// A required field whose placeholder can't be created, so the probe can't continue past it.
private struct UnreadableField: Error { let path: String }

// MARK: - Probe Decoder

internal class CodingKeyProbeDecoder: Decoder {

    /// Types being probed above this one, used to stop at recursive types.
    let ancestors: [ObjectIdentifier]
    let keepCollectionsEmpty: Bool

    private var entries: [(name: String, describe: () -> FieldDescriptor)] = []
    private var optionalNames: Set<String> = []

    fileprivate(set) var isArray = false
    /// Describes the element when the value is an array.
    fileprivate(set) var element: (() -> FieldDescriptor)?
    /// The value this type is encoded as when it uses a single value container.
    fileprivate(set) var standsFor: FieldDescriptor?

    var codingPath: [CodingKey] = []
    var userInfo: [CodingUserInfoKey: Any] = [:]

    init(ancestors: [ObjectIdentifier], keepCollectionsEmpty: Bool = false) {
        self.ancestors = ancestors
        self.keepCollectionsEmpty = keepCollectionsEmpty
    }

    var collectedKeys: [FieldDescriptor] {
        entries.map { entry in
            var field = entry.describe()
            field.isOptional = field.isOptional || optionalNames.contains(entry.name)
            return field
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(ProbeKeyedContainer<Key>(probe: self))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        isArray = true
        return ProbeUnkeyedContainer(probe: self)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        ProbeSingleValueContainer(probe: self)
    }

    fileprivate func record(_ key: CodingKey, _ describe: @escaping () -> FieldDescriptor) {
        guard !entries.contains(where: { $0.name == key.stringValue }) else { return }
        entries.append((key.stringValue, describe))
    }

    fileprivate func record(_ key: CodingKey, _ typeName: String) {
        record(key) { FieldDescriptor(name: key.stringValue, typeName: typeName, isOptional: false) }
    }

    fileprivate func markOptional(_ key: CodingKey) { optionalNames.insert(key.stringValue) }

    /// A probe for a container that a custom `init(from:)` opens inside this one.
    fileprivate func child() -> CodingKeyProbeDecoder {
        CodingKeyProbeDecoder(ancestors: ancestors, keepCollectionsEmpty: keepCollectionsEmpty)
    }

    fileprivate func describeContainer(named name: String) -> FieldDescriptor {
        let element = self.element?()
        var field = FieldDescriptor(
            name: name,
            typeName: isArray ? "Array" : "Object",
            isOptional: false,
            nestedFields: element?.nestedFields ?? collectedKeys
        )
        field.isArray = isArray
        field.element = element.map { [$0] } ?? []
        return field
    }
}

// MARK: - Probe Keyed Container

private struct ProbeKeyedContainer<K: CodingKey>: KeyedDecodingContainerProtocol {
    typealias Key = K

    let probe: CodingKeyProbeDecoder
    var codingPath: [CodingKey] = []

    /// Dictionaries loop over the keys, so offer one sample to learn the value type.
    var allKeys: [K] { probe.keepCollectionsEmpty ? [] : [K(stringValue: FieldDescriptor.anyKey)].compactMap { $0 } }

    func contains(_ key: K) -> Bool { true }

    func decodeNil(forKey key: K) throws -> Bool {
        // nil check means optional: remember it, but let decoding continue to learn the type
        probe.markOptional(key)
        return false
    }

    func decode(_ type: Bool.Type, forKey key: K) throws -> Bool { probe.record(key, "Bool"); return false }
    func decode(_ type: String.Type, forKey key: K) throws -> String { probe.record(key, "String"); return "" }
    func decode(_ type: Double.Type, forKey key: K) throws -> Double { probe.record(key, "Double"); return 0 }
    func decode(_ type: Float.Type, forKey key: K) throws -> Float { probe.record(key, "Float"); return 0 }
    func decode(_ type: Int.Type, forKey key: K) throws -> Int { probe.record(key, "Int"); return 0 }
    func decode(_ type: Int8.Type, forKey key: K) throws -> Int8 { probe.record(key, "Int8"); return 0 }
    func decode(_ type: Int16.Type, forKey key: K) throws -> Int16 { probe.record(key, "Int16"); return 0 }
    func decode(_ type: Int32.Type, forKey key: K) throws -> Int32 { probe.record(key, "Int32"); return 0 }
    func decode(_ type: Int64.Type, forKey key: K) throws -> Int64 { probe.record(key, "Int64"); return 0 }
    func decode(_ type: UInt.Type, forKey key: K) throws -> UInt { probe.record(key, "UInt"); return 0 }
    func decode(_ type: UInt8.Type, forKey key: K) throws -> UInt8 { probe.record(key, "UInt8"); return 0 }
    func decode(_ type: UInt16.Type, forKey key: K) throws -> UInt16 { probe.record(key, "UInt16"); return 0 }
    func decode(_ type: UInt32.Type, forKey key: K) throws -> UInt32 { probe.record(key, "UInt32"); return 0 }
    func decode(_ type: UInt64.Type, forKey key: K) throws -> UInt64 { probe.record(key, "UInt64"); return 0 }

    func decode<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T {
        let result = try SchemaExtractor.probe(type, name: key.stringValue, ancestors: probe.ancestors)
        probe.record(key) { result.field }
        return result.value
    }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T? {
        // Leave out what can't be described (or would recurse forever); nil is always valid here.
        guard !probe.ancestors.contains(ObjectIdentifier(type)),
              let value = try? decode(type, forKey: key) else { return nil }
        probe.markOptional(key)
        return value
    }

    func nestedContainer<NK: CodingKey>(keyedBy type: NK.Type, forKey key: K) throws -> KeyedDecodingContainer<NK> {
        let child = probe.child()
        probe.record(key) { child.describeContainer(named: key.stringValue) }
        return try child.container(keyedBy: type)
    }
    func nestedUnkeyedContainer(forKey key: K) throws -> UnkeyedDecodingContainer {
        let child = probe.child()
        probe.record(key) { child.describeContainer(named: key.stringValue) }
        return try child.unkeyedContainer()
    }
    func superDecoder() throws -> Decoder { probe }
    func superDecoder(forKey key: K) throws -> Decoder { probe }
}

// MARK: - Probe Unkeyed Container

private struct ProbeUnkeyedContainer: UnkeyedDecodingContainer {
    let probe: CodingKeyProbeDecoder
    var codingPath: [CodingKey] = []
    /// Pretend one element exists so array decoders probe the element schema.
    var count: Int? { probe.keepCollectionsEmpty ? 0 : 1 }
    var isAtEnd: Bool { currentIndex >= (count ?? 0) }
    var currentIndex: Int = 0

    private mutating func advance(_ describe: @escaping () -> FieldDescriptor) {
        currentIndex += 1
        if probe.element == nil { probe.element = describe }
    }
    private mutating func advance(_ typeName: String) {
        advance { FieldDescriptor(name: "", typeName: typeName, isOptional: false) }
    }

    mutating func decodeNil() throws -> Bool { false }
    mutating func decode(_ type: Bool.Type) throws -> Bool { advance("Bool"); return false }
    mutating func decode(_ type: String.Type) throws -> String { advance("String"); return "" }
    mutating func decode(_ type: Double.Type) throws -> Double { advance("Double"); return 0 }
    mutating func decode(_ type: Float.Type) throws -> Float { advance("Float"); return 0 }
    mutating func decode(_ type: Int.Type) throws -> Int { advance("Int"); return 0 }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { advance("Int8"); return 0 }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { advance("Int16"); return 0 }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { advance("Int32"); return 0 }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { advance("Int64"); return 0 }
    mutating func decode(_ type: UInt.Type) throws -> UInt { advance("UInt"); return 0 }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { advance("UInt8"); return 0 }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { advance("UInt16"); return 0 }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { advance("UInt32"); return 0 }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { advance("UInt64"); return 0 }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let result = try SchemaExtractor.probe(type, name: "element", ancestors: probe.ancestors)
        advance { result.field }
        return result.value
    }
    mutating func nestedContainer<K: CodingKey>(keyedBy type: K.Type) throws -> KeyedDecodingContainer<K> {
        let child = probe.child()
        advance { child.describeContainer(named: "") }
        return try child.container(keyedBy: type)
    }
    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        let child = probe.child()
        advance { child.describeContainer(named: "") }
        return try child.unkeyedContainer()
    }
    mutating func superDecoder() throws -> Decoder { probe }
}

// MARK: - Probe Single Value Container

private struct ProbeSingleValueContainer: SingleValueDecodingContainer {
    let probe: CodingKeyProbeDecoder
    var codingPath: [CodingKey] = []

    func decodeNil() -> Bool { false }
    func decode(_ type: Bool.Type) throws -> Bool { probe.standsFor = FieldDescriptor(name: "", typeName: "Bool", isOptional: false); return false }
    func decode(_ type: String.Type) throws -> String { probe.standsFor = FieldDescriptor(name: "", typeName: "String", isOptional: false); return "" }
    func decode(_ type: Double.Type) throws -> Double { probe.standsFor = FieldDescriptor(name: "", typeName: "Double", isOptional: false); return 0 }
    func decode(_ type: Float.Type) throws -> Float { probe.standsFor = FieldDescriptor(name: "", typeName: "Float", isOptional: false); return 0 }
    func decode(_ type: Int.Type) throws -> Int { probe.standsFor = FieldDescriptor(name: "", typeName: "Int", isOptional: false); return 0 }
    func decode(_ type: Int8.Type) throws -> Int8 { probe.standsFor = FieldDescriptor(name: "", typeName: "Int8", isOptional: false); return 0 }
    func decode(_ type: Int16.Type) throws -> Int16 { probe.standsFor = FieldDescriptor(name: "", typeName: "Int16", isOptional: false); return 0 }
    func decode(_ type: Int32.Type) throws -> Int32 { probe.standsFor = FieldDescriptor(name: "", typeName: "Int32", isOptional: false); return 0 }
    func decode(_ type: Int64.Type) throws -> Int64 { probe.standsFor = FieldDescriptor(name: "", typeName: "Int64", isOptional: false); return 0 }
    func decode(_ type: UInt.Type) throws -> UInt { probe.standsFor = FieldDescriptor(name: "", typeName: "UInt", isOptional: false); return 0 }
    func decode(_ type: UInt8.Type) throws -> UInt8 { probe.standsFor = FieldDescriptor(name: "", typeName: "UInt8", isOptional: false); return 0 }
    func decode(_ type: UInt16.Type) throws -> UInt16 { probe.standsFor = FieldDescriptor(name: "", typeName: "UInt16", isOptional: false); return 0 }
    func decode(_ type: UInt32.Type) throws -> UInt32 { probe.standsFor = FieldDescriptor(name: "", typeName: "UInt32", isOptional: false); return 0 }
    func decode(_ type: UInt64.Type) throws -> UInt64 { probe.standsFor = FieldDescriptor(name: "", typeName: "UInt64", isOptional: false); return 0 }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let result = try SchemaExtractor.probe(type, name: "value", ancestors: probe.ancestors)
        probe.standsFor = result.field
        return result.value
    }
}
