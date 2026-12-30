import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// A text's values with their members sorted by name, and numbers as what they are: `1e+20` is `1e20`.
private func canonical(_ text: [UInt8]) throws -> String {
    func canonical(_ view: borrowing JSONView) -> String {
        switch view.kind {
        case .object:
            var members: [(String, String)] = [], rest = view.members
            while let member = rest.next() { members.append((member.name.string ?? "?", canonical(member.value))) }
            #expect(Set(members.map { Array($0.0.utf8) }).count == members.count, "a name twice")
            return "{" + members.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }.map { "\($0.0.debugDescription):\($0.1)" }.joined(separator: ",") + "}"
        case .array:
            var elements: [String] = [], rest = view.elements
            while let element = rest.next() { elements.append(canonical(element)) }
            return "[" + elements.joined(separator: ",") + "]"
        case .string: return (view.string ?? "?").debugDescription
        case .number:
            let literal = String(decoding: view.literal, as: UTF8.self)
            guard literal.contains(where: { ".eE".contains($0) }), let double = view.double else { return literal }
            return Int64(exactly: double).map { "\($0)" } ?? "\(double)"
        default: return String(decoding: view.literal, as: UTF8.self)
        }
    }
    var reader = JSONReader(maximumDepth: JSONReader.greatestDepth)
    return try canonical(reader.read(text.span.bytes))
}

/// What an encoder makes of a value: the text, or where the error is.
private enum Encoded: Equatable {
    case text(String)
    case invalid(path: [String])
    case other(String)

    init(_ encode: () throws -> [UInt8]) {
        do {
            self = try .text(canonical(encode()))
        } catch let EncodingError.invalidValue(_, context) {
            self = .invalid(path: context.codingPath.map { $0.intValue.map { "\($0)" } ?? $0.stringValue })
        } catch {
            self = .other("\(error)")
        }
    }
}

private func check(_ value: some Encodable, snakeCase: Bool = false, userInfo: [CodingUserInfoKey: any Sendable] = [:], _ location: SourceLocation = #_sourceLocation) {
    let foundation = JSONEncoder()
    var encoder = JSONTextEncoder()
    if snakeCase {
        foundation.keyEncodingStrategy = .convertToSnakeCase
        encoder.nameStyle = .toSnakeCase
    }
    foundation.userInfo = userInfo
    encoder.userInfo = userInfo
    let ours = Encoded { try encoder.encode(value) }, theirs = Encoded { try Array(foundation.encode(value)) }
    #expect(ours == theirs, sourceLocation: location)
}

private struct AnyKey: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init(stringLiteral value: String) { stringValue = value }
    init?(intValue _: Int) { nil }
}

/// A type that encodes itself as a test says.
private struct By: Encodable {
    let body: (any Encoder) throws -> Void
    init(_ body: @escaping (any Encoder) throws -> Void) { self.body = body }
    func encode(to encoder: any Encoder) throws { try body(encoder) }
}

private struct Failure: Error {}

@Suite struct JSONTextEncoderTests {
    private static func text(_ value: some Encodable, _ encoder: JSONTextEncoder = JSONTextEncoder()) throws -> String { try String(decoding: encoder.encode(value), as: UTF8.self) }

    private static func thereAndBack<T: Codable>(_ value: T, _ type: T.Type, _ encoder: JSONTextEncoder = JSONTextEncoder(), _ decoder: JSONTextDecoder = JSONTextDecoder()) throws -> T {
        // (A name for the text: Swift 6.4.4 makes invalid code of a span of what a call that throws has just returned.)
        let text = try encoder.encode(value)
        return try decoder.decode(type, from: text.span.bytes)
    }

    // MARK: Values

    @Test func numbers() throws {
        func check<T: FixedWidthInteger & Codable>(_ type: T.Type) throws {
            for value in [T.min, T.max, 0, 1, 42] {
                #expect(try Self.text(value) == "\(value)")
                #expect(try Self.text([value]) == "[\(value)]")
                #expect(try Self.text([value, nil]) == "[\(value),null]")
                #expect(try Self.text(["a": value]) == #"{"a":\#(value)}"#)
                let bytes = try JSONTextEncoder().encode(By { encoder in
                    var container = encoder.container(keyedBy: AnyKey.self)
                    try container.encode(value, forKey: "a")
                    var array = container.nestedUnkeyedContainer(forKey: "b")
                    try array.encode(value)
                })
                #expect(String(decoding: bytes, as: UTF8.self) == #"{"a":\#(value),"b":[\#(value)]}"#)
                #expect(try Self.thereAndBack([value, value], [T].self) == [value, value])
            }
        }
        try check(Int.self)
        try check(Int8.self)
        try check(Int16.self)
        try check(Int32.self)
        try check(Int64.self)
        try check(Int128.self)
        try check(UInt.self)
        try check(UInt8.self)
        try check(UInt16.self)
        try check(UInt32.self)
        try check(UInt64.self)
        try check(UInt128.self)
    }

    @Test func `floating point, to the bit`() throws {
        var doubles: [Double] = [0, 1, -1.5, 0.1, 1e20, 1e21, 1e-7, 1e100, .greatestFiniteMagnitude, .leastNonzeroMagnitude, .leastNormalMagnitude, 9_007_199_254_740_992]
        var random = SplitMix64(seed: 11)
        while doubles.count < 500 {
            let double = Double(bitPattern: random.next())
            if double.isFinite { doubles.append(double) }
        }
        let floats = doubles.map { Float($0) }.filter { $0.isFinite && $0.bitPattern != Float(-0.0).bitPattern }
        check(doubles)
        check(doubles.map(Optional.some))
        // (Without a sign, as the writer has it.)
        #expect(try Self.text([-0.0]) == "[0]")
        // (`JSONEncoder` rounds large ones' digits otherwise, to the same number.)
        #expect(try JSONDecoder().decode([Float].self, from: Data(JSONTextEncoder().encode(floats))) == floats)
        #expect(try Self.thereAndBack(doubles, [Double].self).map(\.bitPattern) == doubles.map(\.bitPattern))
        #expect(try Self.thereAndBack(floats, [Float].self).map(\.bitPattern) == floats.map(\.bitPattern))
    }

    static let strings = [
        "", "a", "a/b", "\"", "\\", "\u{0}\u{1}\u{1F}\u{7F}", "\n\r\t\u{8}\u{C}", "é", "e\u{301}", "日本語", "😀👨‍👩‍👧", "\u{2028}\u{FFFF}\u{10FFFF}", String(repeating: "long ", count: 40) + "\"",
        String(repeating: "x", count: 15), String(repeating: "x", count: 16), "0123456789abcd\"",
    ]

    @Test(arguments: strings) func `strings, as values and names`(_ string: String) throws {
        check(string)
        check([string])
        check([string, nil])
        check([string: [string: string]])
        check([string: 1], snakeCase: true)
        #expect(try Self.thereAndBack([string: [string]], [String: [String]].self) == [string: [string]])
    }

    @Test func `the text itself`() throws {
        #expect(try Self.text("a/b") == #""a/b""#)
        #expect(try Self.text([Int]()) == "[]")
        #expect(try Self.text([String: Int]()) == "{}")
        #expect(try Self.text(Int?.none) == "null")
        #expect(try Self.text(Post.example) == #"{"id":7,"text":"Hi 😀","tags":["a","b"],"author":{"name":"Zoë","isActive":true},"scores":{"x":0.5},"kind":{"image":{"_0":"u","width":3}}}"#)
    }

    // MARK: Types

    private enum Kind: Codable, Equatable, Sendable {
        case text
        case image(String, width: Int)
        indirect case both(Kind, Kind)
    }

    private enum Color: String, Codable, CodingKeyRepresentable { case red, darkBlue }

    private struct Author: Codable, Equatable, Sendable {
        var name: String
        var isActive: Bool
        var followerCount: Int64?
    }

    private struct Post: Codable, Equatable, Sendable {
        var id: Int
        var text: String?
        var tags: [String]
        var author: Author
        var scores: [String: Double]
        var kind: Kind
        var replies: [Post]?

        static let example = Post(id: 7, text: "Hi 😀", tags: ["a", "b"], author: Author(name: "Zoë", isActive: true), scores: ["x": 0.5], kind: .image("u", width: 3))
    }

    @Test func `structs and enums, there and back`() throws {
        var post = Post.example
        post.replies = [post, Post(id: .min, text: nil, tags: [], author: Author(name: "", isActive: false, followerCount: .max), scores: [:], kind: .both(.text, .both(.image("", width: -1), .text)), replies: [])]
        for snakeCase in [false, true] {
            check(post, snakeCase: snakeCase)
            check([post, nil], snakeCase: snakeCase)
            check(["oneTwo": post], snakeCase: snakeCase)
            var encoder = JSONTextEncoder(), decoder = JSONTextDecoder()
            encoder.nameStyle = snakeCase ? .toSnakeCase : .asWritten
            decoder.nameStyle = snakeCase ? .fromSnakeCase : .asWritten
            #expect(try Self.thereAndBack(post, Post.self, encoder, decoder) == post)
        }
    }

    @Test func dictionaries() {
        check(["a": 1, "b": 2])
        check(["oneTwo": ["threeFour": 1]], snakeCase: true)
        check([1: "a", -5: "b"])
        check([Color.red: 1, .darkBlue: 2])
        check([Color.red: 1, .darkBlue: 2], snakeCase: true)
        // (As an array of keys and values.)
        check([1.5: "a"])
        check([true: ["a": Color.red]])
        // More names than an object finds by going through them.
        check(Dictionary(uniqueKeysWithValues: (0..<3000).map { ("name \($0)\"", $0) }))
        check(Dictionary(uniqueKeysWithValues: (0..<3000).map { ($0, "\($0)") }))
    }

    @Test(arguments: [
        "oneTwoThree", "myURLProperty", "URL", "aURL", "one", "", "a", "A", "AB", "ABc", "aB", "one2Two", "_oneTwo", "oneTwo_", "__URLs__", "one_two", "ÉcoleÀVélo", "ßẞa", "ǅabc", "x日Y本z", "oneTWOthree",
        "ID", "userID", "HTTP2Server", "éÉ", "e\u{301}E\u{301}a", "ΑΒγ", "one Two", "👍Up", "ªBc", "aªB", "ⅠaB", "aⅠB", "ΟΔΟΣ",
    ]) func `snake case`(_ key: String) {
        check(By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode(1, forKey: AnyKey(stringValue: key))
        }, snakeCase: true)
    }

    private class Animal: Encodable {
        var name = "Rex"
        private enum CodingKeys: CodingKey { case name }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
        }
    }

    private final class Dog: Animal {
        enum Style { case superEncoder, namedSuperEncoder, shared, array }
        let style: Style
        var age = 3
        private enum CodingKeys: CodingKey { case age, base, name }

        init(_ style: Style) { self.style = style }

        override func encode(to encoder: any Encoder) throws {
            if style == .array {
                var container = encoder.unkeyedContainer()
                try container.encode(age)
                try super.encode(to: container.superEncoder())
                return try container.encode(age)
            }
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch style {
            case .superEncoder: try super.encode(to: container.superEncoder())
            case .namedSuperEncoder: try super.encode(to: container.superEncoder(forKey: .base))
            default:
                // Its own value for the name counts, which comes last.
                try super.encode(to: encoder)
                try container.encode("Bello", forKey: .name)
            }
            try container.encode(age, forKey: .age)
        }
    }

    @Test func inheritance() throws {
        for style in [Dog.Style.superEncoder, .namedSuperEncoder, .shared, .array] {
            check(Dog(style))
            check([Dog(style), Dog(style)])
        }
        #expect(try Self.text(Dog(.shared)) == #"{"name":"Bello","age":3}"#)
    }

    // MARK: Containers in any order

    @Test func `containers side by side`() throws {
        let value = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            var xs = container.nestedUnkeyedContainer(forKey: "x"), ys = container.nestedUnkeyedContainer(forKey: "y")
            var empty = container.nestedContainer(keyedBy: AnyKey.self, forKey: "empty")
            for index in 0..<4 {
                try xs.encode(index)
                try ys.encode("\(index)")
            }
            try container.encode(true, forKey: "z")
            var inner = xs.nestedContainer(keyedBy: AnyKey.self)
            try ys.encode([1.5])
            try inner.encode(1, forKey: "a")
            try xs.encodeNil()
            try inner.encode(2, forKey: "b")
            try empty.encode(1, forKey: "not")
            #expect(xs.count == 6 && ys.count == 5)
            #expect(inner.codingPath.map(\.stringValue) == ["x", "Index 4"])
        }
        check(value)
        #expect(try Self.text(value) == #"{"x":[0,1,2,3,{"a":1,"b":2},null],"y":["0","1","2","3",[1.5]],"empty":{"not":1},"z":true}"#)
    }

    @Test func `a container asked for twice`() throws {
        let value = By { encoder in
            var first = encoder.container(keyedBy: AnyKey.self), second = encoder.container(keyedBy: AnyKey.self)
            try first.encode(1, forKey: "a")
            try second.encode(2, forKey: "b")
            var one = first.nestedContainer(keyedBy: AnyKey.self, forKey: "c")
            try one.encode(1, forKey: "d")
            var two = second.nestedContainer(keyedBy: AnyKey.self, forKey: "c")
            try two.encode(2, forKey: "e")
            try one.encode(3, forKey: "d")
        }
        check(value)
        #expect(try Self.text(value) == #"{"a":1,"b":2,"c":{"e":2,"d":3}}"#)
        // And one that a type has made. (There `JSONEncoder` stops the program.)
        let more = By { encoder in
            var first = encoder.container(keyedBy: AnyKey.self)
            try first.encode(["f": 1], forKey: "g")
            var three = first.nestedContainer(keyedBy: AnyKey.self, forKey: "g")
            try three.encode(2, forKey: "h")
            try first.encode([1], forKey: "i")
            var four = first.nestedUnkeyedContainer(forKey: "i")
            try four.encode(2)
        }
        #expect(try Self.text(more) == #"{"g":{"f":1,"h":2},"i":[1,2]}"#)
    }

    @Test func `super encoders used late`() {
        check(By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            let late = container.superEncoder(), named = container.superEncoder(forKey: "named")
            _ = container.superEncoder(forKey: "unused")
            try container.encode(1, forKey: "a")
            try [1, 2].encode(to: late)
            try "b".encode(to: named)
        })
        check(By { encoder in
            var container = encoder.unkeyedContainer()
            let late = container.superEncoder()
            try container.encode(1)
            try ["a": 1].encode(to: late)
        })
    }

    @Test func `values that go on where another one was encoded`() {
        check(By { encoder in
            var single = encoder.singleValueContainer()
            try single.encode(["a": 1])
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode(2, forKey: "b")
        })
        check(By { encoder in
            try [1, 2].encode(to: encoder)
            var container = encoder.unkeyedContainer()
            try container.encode("3")
        })
    }

    @Test func `errors that are caught`() throws {
        let bad = By { encoder in
            var container = encoder.unkeyedContainer()
            try container.encode(1)
            try container.encode([Double.nan])
        }
        let value = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            try? container.encode(bad, forKey: "a")
            try container.encode(1, forKey: "b")
            try? container.encode(bad, forKey: "b")
            try? container.encode(Double.infinity, forKey: "b")
            var array = container.nestedUnkeyedContainer(forKey: "c")
            try? array.encode(bad)
            try array.encode(1)
            try? array.encode(bad)
            try array.encode(2)
            #expect(array.count == 2)
            try? container.encode(bad, forKey: "e")
        }
        check(value)
        #expect(try Self.text(value) == #"{"b":1,"c":[1,2]}"#)
    }

    /// (`JSONEncoder` has what the first value had encoded before its error, and nothing of the second.)
    @Test func `another value after an error`() throws {
        let bad = By { encoder in
            var container = encoder.unkeyedContainer()
            try container.encode(1)
            try container.encode([Double.nan])
        }
        let instead = By { encoder in
            var single = encoder.singleValueContainer()
            try? single.encode(bad)
            try single.encode(["a": 1])
        }
        #expect(try Self.text(instead) == #"{"a":1}"#)
        #expect(try Self.text(["b": [instead, instead]]) == #"{"b":[{"a":1},{"a":1}]}"#)
        // One that's made again in an element that goes itself.
        #expect(try Self.text(By { encoder in
            var array = encoder.unkeyedContainer()
            try? array.encode(By { encoder in
                try instead.encode(to: encoder)
                throw Failure()
            })
            try array.encode(instead)
        }) == #"[{"a":1}]"#)
    }

    /// Encodes what a seed says, into containers in any order.
    private struct Program: Encodable {
        let seed: UInt64
        let depth: Int
        var mayFail = true
        var late: Late?

        private final class Object {
            var container: KeyedEncodingContainer<AnyKey>
            var kinds: [String: Int] = [:]
            var nested: [String: Int] = [:]
            init(_ container: KeyedEncodingContainer<AnyKey>) { self.container = container }
        }

        func encode(to encoder: any Encoder) throws {
            var random = SplitMix64(seed: seed)
            func next(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
            func program() -> Program { Program(seed: random.next(), depth: depth + 1, late: late) }
            var objects: [Object] = [], arrays: [any UnkeyedEncodingContainer] = []
            switch next(depth > 3 ? 2 : 8) {
            case 0:
                var single = encoder.singleValueContainer()
                late?.finished.append(encoder)
                return try single.encode(next(1000))
            case 1:
                var single = encoder.singleValueContainer()
                return try single.encode(["b,\"]}": next(9)])
            case 2:
                var single = encoder.singleValueContainer()
                if late != nil {
                    for _ in 0..<next(3) {
                        if (try? single.encode(program())) != nil { return }
                    }
                    return try single.encode(program())
                }
                // (Whole: `JSONEncoder` would keep a part of it.)
                return try single.encode(Program(seed: random.next(), depth: depth + 1, mayFail: false))
            case 3, 4: arrays.append(encoder.unkeyedContainer())
            default: objects.append(Object(encoder.container(keyedBy: AnyKey.self)))
            }
            for _ in 0..<next(24) {
                late?.write()
                let place = next(objects.count + arrays.count)
                if place < objects.count {
                    let object = objects[place], name = ["a", "b", "ab", "\"", "é", "long name of a member", "g", "h"][next(8)], key = AnyKey(stringValue: name)
                    switch next(8) {
                    case 0, 1:
                        try object.container.encode(next(1000), forKey: key)
                        object.kinds[name] = 1
                    case 2:
                        try object.container.encode("}],{\"\\", forKey: key)
                        object.kinds[name] = 1
                    case 3, 4:
                        if (try? object.container.encode(program(), forKey: key)) != nil { object.kinds[name] = 1 }
                    case 5 where object.kinds[name] ?? 2 == 2:
                        object.kinds[name] = 2
                        let nested = Object(object.container.nestedContainer(keyedBy: AnyKey.self, forKey: key))
                        // (What it has already isn't known here if there was one.)
                        if object.nested[name] == nil { objects.append(nested) }
                        object.nested[name] = 1
                    case 6 where object.kinds[name] ?? 3 == 3:
                        object.kinds[name] = 3
                        arrays.append(object.container.nestedUnkeyedContainer(forKey: key))
                    case 7: try? object.container.encode(Double.nan, forKey: key)
                    default: break
                    }
                } else {
                    let place = place - objects.count
                    switch next(7) {
                    case 0, 1: try arrays[place].encode(next(1000))
                    case 2: try? arrays[place].encode(program())
                    case 3: objects.append(Object(arrays[place].nestedContainer(keyedBy: AnyKey.self)))
                    case 4: arrays.append(arrays[place].nestedUnkeyedContainer())
                    // (What this one leaves after an error is there to stay: it's nobody's value.)
                    case 5: try? Program(seed: random.next(), depth: depth + 1).encode(to: arrays[place].superEncoder())
                    default: try arrays[place].encodeNil()
                    }
                }
            }
            if mayFail, depth > 0, next(6) == 0 {
                late?.failed.append(encoder)
                late?.objects += objects.map(\.container)
                late?.arrays += arrays
                throw Failure()
            }
        }
    }

    @Test func `containers and errors in random order`() {
        for seed in 0..<3000 as Range<UInt64> { check(Program(seed: seed, depth: 0)) }
    }

    /// Containers and encoders of values that failed, and encoders of numbers that are done.
    private final class Late {
        var failed: [any Encoder] = [], finished: [any Encoder] = [], objects: [KeyedEncodingContainer<AnyKey>] = [], arrays: [any UnkeyedEncodingContainer] = []
        let isWriting: Bool
        var random = SplitMix64(seed: 5), count = 0

        init(isWriting: Bool) { self.isWriting = isWriting }

        /// Writes into one of them, or asks it where it is.
        func write() {
            guard isWriting else { return }
            func next(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
            count += 1
            switch next(8) {
            case 0 where !finished.isEmpty:
                var single = finished[next(finished.count)].singleValueContainer()
                try? single.encode("LATE")
                try? single.encode(["LATE": 1])
                _ = single.codingPath
            case 1 where !failed.isEmpty:
                var container = failed[next(failed.count)].singleValueContainer()
                try? container.encode(["LATE": "LATE"])
                _ = container.codingPath
            case 2, 3:
                let place = next(max(objects.count, 1))
                guard place < objects.count else { return }
                try? objects[place].encode("LATE", forKey: "LATE")
                try? objects[place].encode(["LATE": 1.5 as Float], forKey: "a")
                var nested = objects[place].nestedContainer(keyedBy: AnyKey.self, forKey: "nested")
                try? nested.encode("LATE", forKey: "a")
                objects.append(nested)
                _ = objects[place].codingPath
            case 4, 5:
                let place = next(max(arrays.count, 1))
                guard place < arrays.count else { return }
                try? arrays[place].encode("LATE")
                try? arrays[place].encode([Double.nan])
                arrays.append(arrays[place].nestedUnkeyedContainer())
                try? "LATE".encode(to: arrays[place].superEncoder())
                _ = arrays[place].count
            default: break
            }
        }
    }

    /// What's kept of values that are gone changes nothing.
    @Test func `writes into what's gone, in random order`() {
        var count = 0
        for seed in 0..<3000 as Range<UInt64> {
            let late = Late(isWriting: true)
            let without = Encoded { try JSONTextEncoder().encode(Program(seed: seed, depth: 0, late: Late(isWriting: false))) }
            let with = Encoded { try JSONTextEncoder().encode(Program(seed: seed, depth: 0, late: late)) }
            #expect(with == without, "seed \(seed)")
            for _ in 0..<5 { late.write() }
            count += late.objects.count + late.arrays.count + late.failed.count
        }
        #expect(count > 10000)
    }

    @Test func `encoders kept from values that are gone`() throws {
        var kept: [any Encoder] = [], paths: [[String]] = []
        let value = By { encoder in
            var array = encoder.unkeyedContainer()
            try array.encode(By { encoder in
                kept.append(encoder)
                var single = encoder.singleValueContainer()
                try single.encode(Float(1))
            })
            paths.append(kept[0].codingPath.map(\.stringValue))
            try array.encode(By { encoder in
                var object = encoder.container(keyedBy: AnyKey.self)
                try object.encode(1, forKey: "mine")
                paths.append(kept[0].codingPath.map(\.stringValue))
                var late = kept[0].container(keyedBy: AnyKey.self)
                try late.encode("LATE", forKey: "x")
            })
            try array.encode(By { encoder in
                var single = encoder.singleValueContainer()
                try? single.encode(By { encoder in
                    kept.append(encoder)
                    throw Failure()
                })
                try single.encode([1])
                var late = kept[1].container(keyedBy: AnyKey.self)
                try late.encode("LATE", forKey: "x")
            })
        }
        #expect(try Self.text(value) == #"[1,{"mine":1},[1]]"#)
        #expect(paths == [[], []])
    }

    @Test func `a single value container after a keyed one`() throws {
        let value = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode(1, forKey: "a")
            var single = encoder.singleValueContainer()
            try single.encode(Animal())
            try container.encode(2, forKey: "b")
        }
        // (`JSONEncoder` loses what the first container is given from here on.)
        #expect(try Self.text(value) == #"{"a":1,"name":"Rex","b":2}"#)
        // An error in it leaves what was there, and what it had added, as with `JSONEncoder`.
        let failing = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode(1, forKey: "a")
            var single = encoder.singleValueContainer()
            try? single.encode(By { encoder in
                var container = encoder.container(keyedBy: AnyKey.self)
                try container.encode(2, forKey: "b")
                throw Failure()
            })
            try container.encode(3, forKey: "c")
        }
        check(failing)
        #expect(try Self.text(failing) == #"{"a":1,"b":2,"c":3}"#)
        #expect(try Self.text(By { encoder in
            var container = encoder.unkeyedContainer(), single = encoder.singleValueContainer()
            try container.encode(1)
            try single.encode([2])
        }) == "[1,2]")
        // Anything else that's a second value throws.
        #expect(throws: EncodingError.self) {
            _ = try JSONTextEncoder().encode(By { encoder in
                var container = encoder.container(keyedBy: AnyKey.self), single = encoder.singleValueContainer()
                try container.encode(1, forKey: "a")
                try single.encode(1)
            })
        }
        #expect(throws: EncodingError.self) {
            _ = try JSONTextEncoder().encode([By { encoder in
                var single = encoder.singleValueContainer()
                try single.encode(1)
                try single.encode("2")
            }])
        }
        #expect(throws: EncodingError.self) {
            _ = try JSONTextEncoder().encode([By { encoder in
                var single = encoder.singleValueContainer()
                try single.encode(1)
                try single.encode(["a": 1])
            }])
        }
    }

    /// Each of these took a time that grew with the square of the count: hours of steps at this one.
    @Test(.timeLimit(.minutes(1))) func `as many steps as values`() throws {
        let count = 100_000
        // A name that's found past many that have gone.
        let rewritten = try JSONTextEncoder().encode(By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            for index in 0..<count {
                var array = container.nestedUnkeyedContainer(forKey: "a")
                try array.encode(index)
                try container.encode(index, forKey: "count")
            }
        })
        #expect(try canonical(rewritten).hasSuffix(#","count":\#(count - 1)}"#) || canonical(rewritten).contains(#""count":\#(count - 1)"#))
        // Errors after which a member has its value again.
        let caught = try JSONTextEncoder().encode(By { encoder in
            var array = encoder.unkeyedContainer()
            for _ in 0..<count {
                try array.encode(By { encoder in
                    var object = encoder.container(keyedBy: AnyKey.self)
                    try object.encode(1, forKey: "a")
                    try? object.encode(By { _ in throw Failure() }, forKey: "a")
                })
            }
        })
        #expect(caught.count == count * 8 + 1)
        // And in one single value container.
        let again = try JSONTextEncoder().encode(By { encoder in
            var single = encoder.singleValueContainer()
            for _ in 0..<count { try? single.encode(By { _ in throw Failure() }) }
            try single.encode([1])
        })
        #expect(again == Array("[1]".utf8))
    }

    #if canImport(ObjectiveC)
    /// A string whose characters come from code that encodes something itself.
    private final class CallingString: NSString, @unchecked Sendable {
        nonisolated(unsafe) var action: (() -> Void)?
        override var length: Int { 3000 }
        override func character(at index: Int) -> unichar {
            if index == 2500, let action {
                self.action = nil
                action()
            }
            return 0x61
        }

        override func copy(with _: NSZone? = nil) -> Any { self }
    }

    @Test func `strings of other types' code`() throws {
        let letters = String(repeating: "a", count: 3000), added = 500
        // As an element, in an array, by a type parameter, as a value, a name, and a dictionary's.
        for form in 0..<7 {
            let object = CallingString(), string = object as String
            var calls = 0
            let text = try JSONTextEncoder().encode(By { encoder in
                var array = encoder.unkeyedContainer()
                let other = array.nestedUnkeyedContainer()
                object.action = {
                    calls += 1
                    var other = other
                    for index in 0..<added { try? other.encode(index) }
                }
                switch form {
                case 0: try array.encode(string)
                case 1: try array.encode([string])
                case 2: try array.encode([string, nil])
                case 3: try array.encode(By { encoder in try string.encode(to: encoder) })
                case 4: try array.encode([string: 1])
                case 5: _ = try array.encode(By { encoder in
                        var object = encoder.container(keyedBy: AnyKey.self)
                        try object.encode(string, forKey: AnyKey(stringValue: string))
                    })
                default:
                    var object = array.nestedContainer(keyedBy: AnyKey.self)
                    _ = object.nestedUnkeyedContainer(forKey: AnyKey(stringValue: string))
                }
            })
            let value = [#""a""#, #"["a"]"#, #"["a",null]"#, #""a""#, #"{"a":1}"#, #"{"a":"a"}"#, #"{"a":[]}"#][form].replacing("a", with: letters)
            // (Making the string may have asked for its characters already.)
            #expect(calls <= 1)
            #expect(String(decoding: text, as: UTF8.self) == "[[" + (0..<(calls * added)).map(String.init).joined(separator: ",") + "]," + value + "]", "form \(form)")
        }
    }
    #endif

    // MARK: Errors

    /// (`JSONEncoder` leaves out the last index, and here and there more of the path.)
    @Test func `where errors are`() {
        func check(_ value: some Encodable, _ path: [String], _ encoder: JSONTextEncoder = JSONTextEncoder(), _ location: SourceLocation = #_sourceLocation) {
            #expect(Encoded { try encoder.encode(value) } == .invalid(path: path), sourceLocation: location)
            if case .invalid = Encoded({ try Array(JSONEncoder().encode(value)) }) {} else { Issue.record("JSONEncoder takes it", sourceLocation: location) }
        }
        check(Double.nan, [])
        check([1, .nan], ["1"])
        check([1, -Double.infinity] as [Double?], ["1"])
        check([Float.infinity], ["0"])
        check(["a": [1, 2, .nan]], ["a", "2"])
        check(["a": ["b": Float.nan]], ["a", "b"])
        check([["a": Double.nan]], ["0", "a"])
        let value = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            var array = container.nestedUnkeyedContainer(forKey: "oneTwo")
            try array.encode(1)
            try array.encode(Double.infinity)
        }
        check(value, ["oneTwo", "1"])
        // Keys as the types have them.
        var encoder = JSONTextEncoder()
        encoder.nameStyle = .toSnakeCase
        check(value, ["oneTwo", "1"], encoder)
    }

    @Test func `nothing encoded`() {
        check(By { _ in })
        check([By { _ in }])
        check(["a": By { _ in }])
        check(By { encoder in
            var container = encoder.singleValueContainer()
            try container.encode(By { _ in })
        })
        check(By { encoder in _ = encoder.container(keyedBy: AnyKey.self) })
        check(By { encoder in _ = encoder.unkeyedContainer() })
    }

    @Test func `the writer after an error, and between values`() throws {
        var writer = JSONTextWriter()
        writer.beginArray()
        writer.beginElement()
        try JSONTextEncoder().encode(["a": 1], into: &writer)
        #expect(throws: EncodingError.self) { try JSONTextEncoder().encode(["a": Double.nan], into: &writer) }
        writer.beginElement()
        try JSONTextEncoder().encode(By { encoder in
            var container = encoder.unkeyedContainer()
            var first = container.nestedUnkeyedContainer()
            try container.encode(2)
            try first.encode(1)
        }, into: &writer)
        writer.endArray()
        #expect(String(decoding: [UInt8](copying: writer.bytes), as: UTF8.self) == #"[{"a":1},[[1],2]]"#)
    }

    private final class Node: Encodable {
        var next: Node?
    }

    @Test func `too many inside each other`() throws {
        let loop = Node()
        loop.next = loop
        defer { loop.next = nil }
        #expect(throws: EncodingError.self) { try JSONTextEncoder().encode(loop) }
        func nested(_ count: Int) -> JSONTextEncoderTests.Nested { Nested(count: count) }
        var encoder = JSONTextEncoder()
        #expect(try encoder.encode(nested(128)) == Array((String(repeating: "[", count: 128) + String(repeating: "]", count: 128)).utf8))
        #expect(throws: EncodingError.self) { try encoder.encode(nested(129)) }
        encoder.maximumDepth = 2
        #expect(try Self.text([[1]], encoder) == "[[1]]")
        #expect(throws: EncodingError.self) { try encoder.encode([[[1]]]) }
        // The path is the way to the one that's too many.
        #expect {
            _ = try encoder.encode(["a": [["b": 1]]])
        } throws: { error in
            guard case let EncodingError.invalidValue(_, context) = error else { return false }
            return context.codingPath.map(\.stringValue) == ["a", "Index 0"]
        }
    }

    private struct Nested: Encodable {
        let count: Int
        func encode(to encoder: any Encoder) throws {
            var container = encoder.unkeyedContainer()
            if count > 1 { try container.encode(Nested(count: count - 1)) }
        }
    }

    // MARK: Options

    @Test func `conversions and user info`() throws {
        var encoder = JSONTextEncoder()
        encoder.conversion = { value, encoder in
            if let color = value as? Color { return color == .red ? JSONValue.object(["r": 255]) : nil }
            if value is Author {
                var container = encoder.singleValueContainer()
                try container.encode(encoder.codingPath.map(\.stringValue))
            }
            return nil
        }
        #expect(try Self.text([Color.red, nil, .darkBlue], encoder) == #"[{"r":255},null,"darkBlue"]"#)
        #expect(try Self.text(Color.red, encoder) == #"{"r":255}"#)
        #expect(try Self.text(["a": [Post.example.author]], encoder) == #"{"a":[["a","Index 0"]]}"#)
        // For arrays of all kinds too, but not for what's in those that it leaves alone.
        var asked: [String] = []
        encoder.conversion = { value, _ in
            asked.append("\(type(of: value))")
            return (value as? [Int]).map { "\($0.count) numbers" }
        }
        #expect(try Self.text(["a": [1, 2]], encoder) == #"{"a":"2 numbers"}"#)
        #expect(try Self.text([[1.5], [2.5]], encoder) == "[[1.5],[2.5]]")
        #expect(try Self.text([["b"]], encoder) == #"[["b"]]"#)
        #expect(asked == ["Dictionary<String, Array<Int>>", "Array<Int>", "Array<Array<Double>>", "Array<Double>", "Array<Double>", "Array<Array<String>>", "Array<String>"])
        // One that goes on with an object that's there.
        encoder.conversion = { value, encoder in
            guard value is Animal else { return nil }
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode("converted", forKey: "b")
            return nil
        }
        #expect(try Self.text(By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self), single = encoder.singleValueContainer()
            try container.encode(1, forKey: "a")
            try single.encode(Animal())
        }, encoder) == #"{"a":1,"b":"converted"}"#)
        let key = try #require(CodingUserInfoKey(rawValue: "key"))
        check([By { encoder in try "\(encoder.userInfo)".encode(to: encoder) }], userInfo: [key: 5])
    }

    /// Containers that are kept write nowhere, and touch no memory of the text's.
    @Test func `containers kept after the end`() throws {
        var kept: [KeyedEncodingContainer<AnyKey>] = []
        let value = By { encoder in
            var container = encoder.container(keyedBy: AnyKey.self)
            try container.encode(1, forKey: "a")
            kept = [container, container.nestedContainer(keyedBy: AnyKey.self, forKey: "b")]
        }
        #expect(try Self.text(value) == #"{"a":1,"b":{}}"#)
        for index in kept.indices {
            for name in ["a", "b", "c", "a"] { try kept[index].encode("late", forKey: AnyKey(stringValue: name)) }
        }
        #expect(throws: EncodingError.self) {
            _ = try JSONTextEncoder().encode(By { encoder in
                try value.encode(to: encoder)
                throw EncodingError.invalidValue(0, EncodingError.Context(codingPath: [], debugDescription: ""))
            })
        }
        for name in ["a", "b", "c", "a"] { try kept[0].encode("late", forKey: AnyKey(stringValue: name)) }
    }
}
