import Bytes
public import BytesJSONMacros
import BytesMacrosPlugin
import Foundation
import MacroTesting
import SnapshotTesting
import SwiftSyntaxBuilder
import SwiftSyntaxMacroExpansion
import Testing

@Suite(.macros(["JSONRecord": MacroSpec(type: JSONRecordMacro.self, conformances: ["JSONReadable"]), "JSONName": MacroSpec(type: FieldMarkerMacro.self)], record: .missing))
struct JSONRecordExpansionTests {
    @Test func structure() {
        assertMacro {
            """
            @JSONRecord(names: .snakeCase, unknownMembers: .refused)
            public struct Status {
                static let shared = 1
                let version = 1
                public var id: Int
                @JSONName("created_at_time") var createdAt: String
                var inReplyTo: Int?
                var tags: [String] = []
                var isNew: Bool { id > 0 }
            }
            """
        } expansion: {
            #"""
            public struct Status {
                static let shared = 1
                let version = 1
                public var id: Int
                var createdAt: String
                var inReplyTo: Int?
                var tags: [String] = []
                var isNew: Bool { id > 0 }
            }

            extension Status: JSONReadable {
                public static func read(from _source: inout JSONScanner) -> Self? {
                    var _scanner = _source
                    let _start = _scanner._offset
                    var _member0: (Int)? = nil
                    var _member1: (String)? = nil
                    var _member2: (Int?)? = nil
                    var _member3: ([String])? = nil
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0x6C45D188D81FF7F, bits: 2) {
                            case 0 where _scanner._takeName("in_reply_to\u{22}"):
                                2
                            case 1 where _scanner._takeName("created_at_time\u{22}"):
                                1
                            case 2 where _scanner._takeName("tags\u{22}"):
                                3
                            case 3 where _scanner._takeName("id\u{22}"):
                                0
                            default:
                                _scanner._otherName(in: "id\u{0}created_at_time\u{0}in_reply_to\u{0}tags", isRefused: true)
                            }
                            switch _index {
                            case 0 where _member0 == nil:
                                guard let _value = _scanner.read((Int).self) else {
                                    _scanner._fail(in: "id")
                                    break members
                                }
                                _member0 = _value
                            case 1 where _member1 == nil:
                                guard let _value = _scanner.read((String).self) else {
                                    _scanner._fail(in: "created_at_time")
                                    break members
                                }
                                _member1 = _value
                            case 2 where _member2 == nil:
                                guard let _value = _scanner.read((Int?).self) else {
                                    _scanner._fail(in: "in_reply_to")
                                    break members
                                }
                                _member2 = _value
                            case 3 where _member3 == nil:
                                guard let _value = _scanner.read(([String]).self) else {
                                    _scanner._fail(in: "tags")
                                    break members
                                }
                                _member3 = _value
                            default:
                                guard _scanner.skipValue() else {
                                    break members
                                }
                            }
                        } while _scanner.nextMember()
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    guard let _value0 = _member0 ?? (Int).valueIfMissing else {
                        _scanner._failMissing("id", at: _start)
                        _source._resume(at: -1)
                        return nil
                    }
                    guard let _value1 = _member1 ?? (String).valueIfMissing else {
                        _scanner._failMissing("created_at_time", at: _start)
                        _source._resume(at: -1)
                        return nil
                    }
                    let _value2: Int? = _member2 ?? (nil)
                    let _value3: [String] = _member3 ?? ([])
                    return Self(_json: (_value0, _value1, _value2, _value3))
                }

                @inline(always) private init(_json members: (Int, String, Int?, [String])) {
                    self.id = members.0
                    self.createdAt = members.1
                    self.inReplyTo = members.2
                    self.tags = members.3
                }
            }
            """#
        }
    }

    @Test func `structure without members`() {
        assertMacro {
            """
            @JSONRecord struct Empty {}
            """
        } expansion: {
            """
            struct Empty {}

            extension Empty: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    var _scanner = _source
                    if _scanner.beginObject() {
                        members: repeat {
                            _ = _scanner.memberName()
                            guard _scanner.skipValue() else {
                                break
                            }
                        } while _scanner.nextMember()
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    return Self(_json: ())
                }

                @inline(always) private init(_json members: ()) {
                }
            }
            """
        }
    }

    @Test func enumeration() {
        assertMacro {
            """
            @JSONRecord
            enum Kind: String {
                case none, user, page = "a page"
                case `default`
            }
            """
        } expansion: {
            #"""
            enum Kind: String {
                case none, user, page = "a page"
                case `default`
            }

            extension Kind: JSONReadable {
                static func read(from scanner: inout JSONScanner) -> Self? {
                    switch scanner._slot(0x8621A03EECF89B07, bits: 2) {
                    case 0 where scanner._takeString("user\u{22}"):
                        return Self.user
                    case 1 where scanner._takeString("none\u{22}"):
                        return Self.none
                    case 2 where scanner._takeString("default\u{22}"):
                        return Self.`default`
                    case 3 where scanner._takeString("a page\u{22}"):
                        return Self.page
                    default:
                        let _token = scanner._string()
                        switch scanner._index(of: _token, in: "none\u{0}user\u{0}a page\u{0}default") {
                        case 0:
                            return Self.none
                        case 1:
                            return Self.user
                        case 2:
                            return Self.page
                        case 3:
                            return Self.`default`
                        default:
                            scanner._failCase(_token, of: "Kind")
                            return nil
                        }
                    }
                }
            }
            """#
        }
    }

    @Test func `enumeration of numbers`() {
        assertMacro {
            """
            @JSONRecord
            package enum Level: Int { case low = 1, high }
            """
        } expansion: {
            #"""
            package enum Level: Int { case low = 1, high 
            }

            extension Level: JSONReadable {
                package static func read(from scanner: inout JSONScanner) -> Self? {
                    let start = scanner._offset
                    guard let value = Int.read(from: &scanner) else {
                        return nil
                    }
                    if let result = Self(rawValue: value) {
                        return result
                    }
                    scanner._resume(at: start)
                    return scanner.refuse("no Level is \(value)")
                }
            }
            """#
        }
    }

    @Test func generic() {
        assertMacro {
            """
            @JSONRecord
            struct Page<Item, Next> {
                var items: [Item]
                let next: Next?
            }
            """
        } expansion: {
            #"""
            struct Page<Item, Next> {
                var items: [Item]
                let next: Next?
            }

            extension Page: JSONReadable where Item: JSONReadable, Next: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    var _scanner = _source
                    let _start = _scanner._offset
                    var _member0: ([Item])? = nil
                    var _member1: (Next?)? = nil
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0x6E789E6A7D485921, bits: 1) {
                            case 0 where _scanner._takeName("next\u{22}"):
                                1
                            case 1 where _scanner._takeName("items\u{22}"):
                                0
                            default:
                                _scanner._otherName(in: "items\u{0}next")
                            }
                            switch _index {
                            case 0 where _member0 == nil:
                                guard let _value = _scanner.read(([Item]).self) else {
                                    _scanner._fail(in: "items")
                                    break members
                                }
                                _member0 = _value
                            case 1 where _member1 == nil:
                                guard let _value = _scanner.read((Next?).self) else {
                                    _scanner._fail(in: "next")
                                    break members
                                }
                                _member1 = _value
                            default:
                                guard _scanner.skipValue() else {
                                    break members
                                }
                            }
                        } while _scanner.nextMember()
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    guard let _value0 = _member0 ?? ([Item]).valueIfMissing else {
                        _scanner._failMissing("items", at: _start)
                        _source._resume(at: -1)
                        return nil
                    }
                    guard let _value1 = _member1 ?? (Next?).valueIfMissing else {
                        _scanner._failMissing("next", at: _start)
                        _source._resume(at: -1)
                        return nil
                    }
                    return Self(_json: (_value0, _value1))
                }

                @inline(always) private init(_json members: ([Item], Next?)) {
                    self.items = members.0
                    self.next = members.1
                }
            }
            """#
        }
    }

    @Test func `values and types that aren't simple`() throws {
        #expect(try Unusual(json: Array(#"{"flag":true}"#.utf8)) == Unusual(flag: true) && Unusual(json: Array(#"{"flag":false}"#.utf8)) == Unusual(flag: false) && Unusual(json: Array("{}".utf8)).flag)
        #expect(String(decoding: Unusual().json(), as: UTF8.self) == "{\"flag\":true,\"a\u{7f}\u{e9}\":0}")
        let full = Unusual(flag: false, numbers: [1], counts: ["a": 2], number: 3, delete: 4)
        #expect(try Unusual(json: full.json()) == full)
    }

    @Test func `a type of sixty members`() throws {
        let needed = (0..<60).filter { $0 % 5 < 2 }.map { "\"m\($0)\":" + ($0 % 5 == 0 ? "\($0)" : "\"a string that isn't short, \($0)\"") }
        let sixty = try read(Sixty.self, "{" + needed.reversed().joined(separator: ",") + "}")
        #expect(sixty.m55 == 55 && sixty.m56 == "a string that isn't short, 56" && sixty.m57 == nil && sixty.m58 == [7])
        #expect(try Sixty(json: sixty.json()) == sixty)
        let full = needed + ["\"m2\":2", "\"m58\":[1,2]", "\"other\":[{}]", "\"m0\":-1"]
        let other = try read(Sixty.self, "{" + full.joined(separator: ",") + "}")
        // (The first of two counts.)
        #expect(other.m2 == 2 && other.m58 == [1, 2] && other.m0 == 0)
        #expect(error(Sixty.self, "{" + needed.dropLast().joined(separator: ",") + "}") == failure(.missing(name: "m56"), 0))
        #expect(error(Sixty.self, "{\"m0\":1,\"m58\":[1,true]}") == failure(.mismatch(expected: "number"), 17, [.name("m58"), .index(1)]))
        #expect(error(Sixty.self, "{\"m0\":1,\"other\":[1,tru]}") == failure(.text(.invalidValue), 22, [.name("other"), .index(1)]))
    }

    @Test func `what can't be seen or reached`() {
        assertMacro {
            """
            @JSONRecord struct Conditional {
                var a: Int
                #if DEBUG
                var b: Int
                #endif
            }
            """
        } diagnostics: {
            """
            @JSONRecord struct Conditional {
                var a: Int
                #if DEBUG
                ╰─ 🛑 @JSONRecord can't see which of the members in an #if there are
                var b: Int
                #endif
            }
            """
        }
        assertMacro {
            """
            enum Outer {
                @JSONRecord private struct Inner { var x: Int }
            }
            """
        } diagnostics: {
            """
            enum Outer {
                @JSONRecord private struct Inner { var x: Int }
                ┬──────────
                ╰─ 🛑 @JSONRecord can't extend a private type inside another: make it fileprivate
            }
            """
        }
        assertMacro {
            """
            @JSONRecord @MainActor struct Isolated { var x: Int }
            """
        } diagnostics: {
            """
            @JSONRecord @MainActor struct Isolated { var x: Int }
            ┬──────────
            ╰─ 🛑 @JSONRecord types are read anywhere, not only on the main actor
            """
        }
    }

    @Test func `in a private type`() {
        assertMacro {
            """
            private enum Outer {
                @JSONRecord struct Inner { var x: Int = 1 }
            }
            """
        } expansion: {
            #"""
            private enum Outer {
                struct Inner { var x: Int = 1 
            }
            }

            extension Outer.Inner: JSONReadable {
                fileprivate static func read(from _source: inout JSONScanner) -> Self? {
                    var _scanner = _source
                    var _member0: (Int)? = nil
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                            case 0 where _scanner._takeName("x\u{22}"):
                                0
                            default:
                                _scanner._otherName(in: "x")
                            }
                            switch _index {
                            case 0 where _member0 == nil:
                                guard let _value = _scanner.read((Int).self) else {
                                    _scanner._fail(in: "x")
                                    break members
                                }
                                _member0 = _value
                            default:
                                guard _scanner.skipValue() else {
                                    break members
                                }
                            }
                        } while _scanner.nextMember()
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    let _value0: Int = _member0 ?? (1)
                    return Self(_json: (_value0))
                }

                @inline(always) private init(_json members: (Int)) {
                    self.x = members
                }
            }
            """#
        }
    }

    @Test func `what it isn't for`() {
        assertMacro {
            """
            @JSONRecord class Status {}
            """
        } diagnostics: {
            """
            @JSONRecord class Status {}
            ┬──────────
            ╰─ 🛑 @JSONRecord is for structs and enums
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind { case user }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { case user }
                             ┬───
                             ╰─ 🛑 @JSONRecord enums have raw values
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind: Equatable { case user }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind: Equatable { case user }
                             ┬───
                             ╰─ 🛑 @JSONRecord enums have raw values
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind { case user(Int) }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { case user(Int) }
                                    ┬─────────────
                                    ╰─ 🛑 'user': @JSONRecord can't read a case with associated values
            """
        }
    }

    @Test func `properties it can't read`() {
        assertMacro {
            """
            @JSONRecord struct Status { var id = 1 }
            """
        } diagnostics: {
            """
            @JSONRecord struct Status { var id = 1 }
                                        ┬─────────
                                        ╰─ 🛑 'id' needs a type annotation
            """
        }
        assertMacro {
            """
            @JSONRecord struct Status { var (x, y): (Int, Int) }
            """
        } diagnostics: {
            """
            @JSONRecord struct Status { var (x, y): (Int, Int) }
                                        ┬─────────────────────
                                        ╰─ 🛑 @JSONRecord's properties are declared one by one
            """
        }
        assertMacro {
            """
            @JSONRecord struct Status { lazy var id: Int = 1 }
            """
        } diagnostics: {
            """
            @JSONRecord struct Status { lazy var id: Int = 1 }
                                        ┬───────────────────
                                        ╰─ 🛑 'id': @JSONRecord can't read a lazy property
            """
        }
    }

    @Test func `names it can't use`() {
        assertMacro {
            """
            @JSONRecord struct Status { @JSONName("a\\(1)") var id: Int }
            """
        } diagnostics: {
            #"""
            @JSONRecord struct Status { @JSONName("a\(1)") var id: Int }
                                        ┬─────────────────────────────
                                        ╰─ 🛑 'id': @JSONName takes a string literal without NULs
            """#
        }
        assertMacro {
            #"""
            @JSONRecord struct Status { @JSONName("a\0") var id: Int }
            """#
        } diagnostics: {
            #"""
            @JSONRecord struct Status { @JSONName("a\0") var id: Int }
                                        ┬───────────────────────────
                                        ╰─ 🛑 'id': @JSONName takes a string literal without NULs
            """#
        }
        assertMacro {
            """
            @JSONRecord struct Status {
                var id: Int
                @JSONName("id") var other: Int
            }
            """
        } diagnostics: {
            """
            @JSONRecord struct Status {
                var id: Int
                @JSONName("id") var other: Int
                ┬─────────────────────────────
                ╰─ 🛑 'other' and 'id' are both "id"
            }
            """
        }
        assertMacro {
            """
            @JSONRecord(names: .snakeCase) struct Status {
                var userName: Int
                var user_name: Int
            }
            """
        } diagnostics: {
            """
            @JSONRecord(names: .snakeCase) struct Status {
                var userName: Int
                var user_name: Int
                ┬─────────────────
                ╰─ 🛑 'user_name' and 'userName' are both "user_name"
            }
            """
        }
    }
}

// MARK: - Types

@JSONRecord struct Author: Equatable {
    var name: String
    var age: Int?
}

@JSONRecord enum Sort: String { case none, some, user, page, longerThanEight, `default`, spaced = "a \"page\"", accented = "é", empty = "" }

@JSONRecord enum Level: Int { case low = 1, high = 300 }

@JSONRecord struct Message: Equatable {
    static let shared = 1
    let version = 1
    var id: Int
    @JSONName("created_at") var createdAt: String
    var inReplyTo: Int?
    var tags: [String] = ["none"]
    var limit: Int? = 7
    let author: Author
    var kind: Sort? { didSet { _ = 0 } }
    var isReply: Bool { inReplyTo != nil }
}

@JSONRecord(unknownMembers: .refused) struct Strict: Equatable {
    var a: Int
    var b: Int?
}

@JSONRecord struct Nothing: Equatable {}
@JSONRecord(unknownMembers: .refused) struct NothingAtAll: Equatable {}
@JSONRecord struct One: Equatable { var value: [Double] }
@JSONRecord struct Defaults: Equatable { var a: Int = 1, b: String = "b" }

/// Names of every length around 8, 16, 24 and 32, some of which differ in one byte only.
@JSONRecord(unknownMembers: .refused) struct Names: Equatable {
    var a: Int?
    var b: Int?
    var abcdefg: Int?
    var abcdefh: Int?
    var abcdefgh: Int?
    var bbcdefgh: Int?
    var abcdefghi: Int?
    var abcdefgxi: Int?
    var abcdefghijklmno: Int?
    var abcdefghijklmnop: Int?
    var abcdefgXijklmnop: Int?
    var abcdefghXjklmnop: Int?
    var abcdefghijklmnopq: Int?
    var abcdefgh_jklmnopq: Int?
    var abcdefghijklmnopqrstuvwxyzABCDEF: Int?
    var abcdefghijklmnopXrstuvwxyzABCDEF: Int?
    var abcdefghijklmnopqrstuvwxyzABCDEFG: Int?
    var abcdefghijklmnopqrstuvwxyzABCDEXG: Int?
    var abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ: Int?
    @JSONName("") var nameless: Int?
    @JSONName("é") var composed: Int?
    @JSONName("e\u{301}") var decomposed: Int?
    @JSONName("größe 😀") var größe: Int?
    @JSONName("quote\" back\\slash\n/") var punctuated: Int?
    var `default`: Int?
    var `init`: Int?
}

/// Names of which Foundation's `convertToSnakeCase` makes the same as the macro. (Not of all: `URLString` is `u_rl_string` to it, `aB2c` is `a_b_2c`, and `x_Y` is `x__y`.)
@JSONRecord(names: .snakeCase, unknownMembers: .refused) struct Snakes: Codable, Equatable {
    var plain: Int = 1
    var createdAt: Int = 2
    var imageURL: Int = 3
    var myURLProperty: Int = 5
    var userID2Name: Int = 6
    var sha256Hash: Int = 7
    var utf8: Int = 8
    var already_snake: Int = 9
    var aBC: Int = 10
    var iOSVersion: Int = 11
    var my2DArray: Int = 12
    var vitaminB12Dose: Int = 13
    var a1b: Int = 14
    var _leading: Int = 17
    var größeÄnderung: Int = 18
    var aB: Int = 20

    enum CodingKeys: String, CodingKey, CaseIterable {
        case plain, createdAt, imageURL, myURLProperty, userID2Name, sha256Hash, utf8, already_snake, aBC, iOSVersion, my2DArray, vitaminB12Dose, a1b, _leading, größeÄnderung, aB
    }
}

@JSONRecord(names: .snakeCase) struct Address: Equatable {
    var URLString: Int
    var imageURL: Int
}

@JSONRecord struct Page<Item, Next> {
    var items: [Item]
    let next: Next?
    var pages: [String: [Item]] = [:]
}

@JSONRecord struct Tree: Equatable {
    var value: Int
    var children: [Tree] = []
}

@JSONRecord public struct Visible: Equatable {
    public internal(set) var id: Int
    private var secret: String = "none"

    public init(id: Int) { self.id = id }
}

/// Names that the generated code has as well.
@JSONRecord struct Reused: Equatable {
    var members: Int
    var source: Int
    var _scanner: Int
    var _start: Int
    var _name: Int
    var _index: Int
    var _value: Int
    var value0: Int
    var scanner: Int
}

private enum Outer {
    @JSONRecord struct Inner: Equatable {
        @JSONRecord fileprivate struct Innermost: Equatable { var x: Int }

        fileprivate var innermost: Innermost
        fileprivate var level: Level?
    }
}

@JSONRecord private struct Hidden: Equatable { private(set) var x: Int }

private let isUpsideDown = true

/// Values that aren't one operand, types that aren't what they look like, and a name with a control character.
@JSONRecord struct Unusual: Equatable {
    var flag: Bool = !isUpsideDown ? false : true
    var numbers: [Int]?
    var counts: [String: Int]?
    var number: Int!
    @JSONName("a\u{7f}\u{e9}") var delete: Int = 0
}

typealias MaybeInt = Int?

@JSONRecord struct Missing: Equatable {
    var a: Optional<Int>
    let b: MaybeInt
    let c: Int?
    var d: Int??
}

@JSONRecord struct Forty: Equatable {
    var m0: Int
    var m1: Int
    var m2: Int
    var m3: Int
    var m4: Int
    var m5: Int
    var m6: Int
    var m7: Int
    var m8: Int
    var m9: Int
    var m10: Int
    var m11: Int
    var m12: Int
    var m13: Int
    var m14: Int
    var m15: Int
    var m16: Int
    var m17: Int
    var m18: Int
    var m19: Int
    var m20: Int
    var m21: Int
    var m22: Int
    var m23: Int
    var m24: Int
    var m25: Int
    var m26: Int
    var m27: Int
    var m28: Int
    var m29: Int
    var m30: Int
    var m31: Int
    var m32: Int
    var m33: Int
    var m34: Int
    var m35: Int
    var m36: Int
    var m37: Int
    var m38: Int
    var m39: Int

    var values: [Int] { [m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39] }
}

private func read<Value: JSONReadable>(_: Value.Type = Value.self, _ text: String) throws(JSONReadingError) -> Value { try Value(json: Array(text.utf8)) }

private func error<Value: JSONReadable>(_: Value.Type, _ text: String) -> String? {
    do throws(JSONReadingError) {
        _ = try read(Value.self, text)
        return nil
    } catch { return "\(error.reason) \(error.offset) \(error.path)" }
}

/// What `error` should be, written alike.
private func failure(_ reason: JSONReadingError.Reason, _ offset: Int, _ path: [JSONPathComponent] = []) -> String { "\(reason) \(offset) \(path)" }

@Suite struct JSONRecordTests {
    @Test func `members in any order, with others between them`() throws {
        let members = [#""id":1"#, #""created_at":"now""#, #""inReplyTo":5"#, #""tags":["a","b"]"#, #""author":{"name":"n","age":3}"#, #""kind":"page""#, #""limit":9"#]
        var expected = Message(id: 1, createdAt: "now", author: Author(name: "n", age: 3))
        expected.inReplyTo = 5
        expected.tags = ["a", "b"]
        expected.kind = .page
        expected.limit = 9
        for start in members.indices {
            let turned = Array(members[start...] + members[..<start])
            for order in [turned, turned.reversed()] {
                #expect(try read(Message.self, "{\(order.joined(separator: ","))}") == expected)
                #expect(try read(Message.self, " { \(order.joined(separator: " ,\n\t ")) } ") == expected)
                for other in [#""x":[1,{"id":2}]"#, #""ID":2"#, #""version":"x""#, #""idx":null"#, #""created_aT":{}"#, #""createdAt":0"#, #""shared":0"#, #""isReply":0"#, #""id\n":0"#] {
                    #expect(try read(Message.self, "{\(other),\(order.joined(separator: ",\(other),")),\(other)}") == expected)
                }
            }
        }
    }

    @Test func `missing and null members`() throws {
        let text = #"{"id":1,"created_at":"now","author":{"name":"n"}}"#, message = try read(Message.self, text)
        #expect(message == Message(id: 1, createdAt: "now", author: Author(name: "n")) && message.tags == ["none"] && message.limit == 7 && message.kind == nil)
        // (A null isn't a missing member.)
        let nulls = try read(Message.self, #"{"id":1,"created_at":"now","author":{"name":"n","age":null},"limit":null,"inReplyTo":null,"kind":null}"#)
        #expect(nulls.limit == nil && nulls.inReplyTo == nil && nulls.author.age == nil)
        #expect(error(Message.self, #"{"id":1,"created_at":"now","author":{"name":"n"},"tags":null}"#) == failure(.mismatch(expected: "array"), 56, [.name("tags")]))
        #expect(error(Message.self, #"{"id":null}"#) == failure(.mismatch(expected: "number"), 6, [.name("id")]))
        #expect(error(Message.self, #"{"id":1,"created_at":"now","author":{}}"#) == failure(.missing(name: "name"), 36, [.name("author")]))
        #expect(error([Message].self, #"[{"id":1, "author":{"name":"n"}}]"#) == failure(.missing(name: "created_at"), 1, [.index(0)]))
        #expect(error(Message.self, " {}") == failure(.missing(name: "id"), 1))
        for text in ["{}", #"{"a":null,"b":null,"c":null}"#] {
            let missing = try read(Missing.self, text)
            #expect(missing.a == nil && missing.b == nil && missing.c == nil)
        }
        #expect(try read(Missing.self, #"{"a":1,"b":2,"c":3,"d":4}"#) == Missing(a: 1, b: 2, c: 3, d: 4))
        #expect(try read(Defaults.self, "{}") == Defaults())
        #expect(try read(Defaults.self, #"{"b":"x"}"#) == Defaults(a: 1, b: "x"))
    }

    @Test func `the first of two members counts`() throws {
        #expect(try read(Strict.self, #"{"a":1,"a":2}"#) == Strict(a: 1))
        #expect(try read(Strict.self, #"{"a":1,"\u0061":"another type","b":null,"b":3}"#) == Strict(a: 1))
        #expect(try read(Author.self, #"{"name":"n","name":[{}]}"#) == Author(name: "n"))
        #expect(error(Strict.self, #"{"a":1,"a":tru}"#) == failure(.text(.invalidValue), 14, [.name("a")]))
        #expect(error(Strict.self, #"{"a":"x","a":1}"#) == failure(.mismatch(expected: "number"), 5, [.name("a")]))
    }

    @Test func `unknown members`() {
        #expect(error(Strict.self, #"{"a":1,"c":2}"#) == failure(.unknown(name: "c"), 8))
        #expect(error([Strict].self, #"[{"a":1,"\u0063\n":2}]"#) == failure(.unknown(name: "c\n"), 9, [.index(0)]))
        #expect(error(Strict.self, #"{"":1}"#) == failure(.unknown(name: ""), 2))
        #expect(error(Strict.self, #"{"a\u0000b":1}"#) == failure(.unknown(name: "a\0b"), 2))
        // What's gone past is checked too.
        for text in [#"{"a":1,"c":[1,]}"#, #"{"a":1,"c":tru}"#, #"{"a":1,"c":"\x"}"#, #"{"a":1,"c"}"#, #"{"a":1,"c":}"#, #"{"a":1,}"#, #"{"a":1"b":2}"#, #"{"a":1]"#, #"{"a":1"#, #"{"a":1}}"#, #"{"a":01}"#, #"{a:1}"#, "{,}"] {
            #expect(error(Author.self, text.replacing("\"a\":", with: "\"name\":\"n\",\"b\":")) != nil, "\(text)")
            #expect(error(Nothing.self, text) != nil, "\(text)")
            #expect(error(Strict.self, text) != nil, "\(text)")
        }
    }

    @Test func `names with escapes, and at the text's end`() throws {
        for blanks in ["", String(repeating: " ", count: 20)] {
            for name in ["a", #"\u0061"#] { #expect(try read(Strict.self, "{\"\(name)\"\(blanks):\(blanks)1}") == Strict(a: 1)) }
            #expect(try read(Message.self, #"{"i\u0064":1,"created\u005fat":"","author":{"\u006e\u0061\u006d\u0065":"n"},"\u006bind":"\u0070age"\#(blanks)}"#).kind == .page)
        }
    }

    /// Each name in the last bytes of a text and before, whole, written as escapes, and with a byte more, less, or another.
    @Test func `names of every length`() throws {
        let names: [(String, WritableKeyPath<Names, Int?>)] = [
            ("a", \.a), ("b", \.b), ("abcdefg", \.abcdefg), ("abcdefh", \.abcdefh), ("abcdefgh", \.abcdefgh), ("bbcdefgh", \.bbcdefgh), ("abcdefghi", \.abcdefghi), ("abcdefgxi", \.abcdefgxi),
            ("abcdefghijklmno", \.abcdefghijklmno), ("abcdefghijklmnop", \.abcdefghijklmnop), ("abcdefgXijklmnop", \.abcdefgXijklmnop), ("abcdefghXjklmnop", \.abcdefghXjklmnop),
            ("abcdefghijklmnopq", \.abcdefghijklmnopq), ("abcdefgh_jklmnopq", \.abcdefgh_jklmnopq), ("abcdefghijklmnopqrstuvwxyzABCDEF", \.abcdefghijklmnopqrstuvwxyzABCDEF),
            ("abcdefghijklmnopXrstuvwxyzABCDEF", \.abcdefghijklmnopXrstuvwxyzABCDEF), ("abcdefghijklmnopqrstuvwxyzABCDEFG", \.abcdefghijklmnopqrstuvwxyzABCDEFG),
            ("abcdefghijklmnopqrstuvwxyzABCDEXG", \.abcdefghijklmnopqrstuvwxyzABCDEXG), ("abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ", \.abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ),
            ("", \.nameless), ("é", \.composed), ("e\u{301}", \.decomposed), ("größe 😀", \.größe), ("quote\" back\\slash\n/", \.punctuated), ("default", \.default), ("init", \.`init`),
        ]
        let known = Set(names.map { Array($0.0.utf8) })
        func written(_ name: String) -> String {
            name.unicodeScalars.map { $0 == "\"" ? "\\\"" : $0 == "\\" ? "\\\\" : $0 == "\n" ? "\\n" : String($0) }.joined()
        }
        func escaped(_ name: String) -> String { name.utf16.map { "\\u" + String(repeating: "0", count: 4 - String($0, radix: 16).count) + String($0, radix: 16) }.joined() }
        for (index, (name, path)) in names.enumerated() {
            var expected = Names()
            expected[keyPath: path] = index
            for text in [written(name), escaped(name)] {
                for tail in ["", "          ", ",\"\(text)\":[\"skipped, and more bytes\"]"] { #expect(try read(Names.self, "{\"\(text)\":\(index)\(tail)}") == expected, "\(name)") }
            }
            let bytes = Array(name.utf8)
            guard name.utf8.allSatisfy({ $0 < 0x80 && $0 > 0x22 && $0 != 0x5C }) else { continue }
            var others = [bytes + [0x7A], Array(bytes.dropLast())]
            for place in bytes.indices { others.append(bytes[..<place] + [bytes[place] ^ 1] + bytes[(place + 1)...]) }
            for other in others where !known.contains(other) {
                let other = String(decoding: other, as: UTF8.self)
                for tail in ["", ",\"a\":1000000000000"] { #expect(error(Names.self, "{\"\(other)\":0\(tail)}") == failure(.unknown(name: other), 2), "\(other)") }
            }
        }
    }

    @Test func `names in snake case`() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var snakes = Snakes()
        snakes.plain = 0
        for (offset, path) in ([\.createdAt, \.imageURL, \.myURLProperty, \.userID2Name, \.sha256Hash, \.utf8, \.already_snake, \.aBC, \.iOSVersion, \.my2DArray, \.vitaminB12Dose, \.a1b,
                                \._leading, \.größeÄnderung, \.aB] as [WritableKeyPath<Snakes, Int>]).enumerated() { snakes[keyPath: path] = 100 + offset }
        let text = try encoder.encode(snakes)
        #expect(error(Snakes.self, String(decoding: text, as: UTF8.self)) == nil, "\(String(decoding: text, as: UTF8.self))")
        #expect(try Snakes(json: Array(text)) == snakes)
        // (The documentation's.)
        #expect(try read(Address.self, #"{"url_string":1,"image_url":2}"#) == Address(URLString: 1, imageURL: 2))
    }

    @Test func `structs without members and with one`() throws {
        for text in ["{}", #"{"a":1,"b":[{}]}"#, "{ }"] { #expect(try read(Nothing.self, text) == Nothing()) }
        #expect(try read([Nothing].self, "[{},{}]").count == 2)
        #expect(try read(NothingAtAll.self, "{}") == NothingAtAll())
        #expect(error(NothingAtAll.self, #"{"a":1}"#) == failure(.unknown(name: "a"), 2))
        #expect(error(Nothing.self, "[]") == failure(.mismatch(expected: "object"), 0))
        #expect(try read(One.self, #"{"value":[1,2.5]}"#) == One(value: [1, 2.5]))
        #expect(error(One.self, #"{"value":[1,true]}"#) == failure(.mismatch(expected: "number"), 12, [.name("value"), .index(1)]))
    }

    @Test func `forty members`() throws {
        let names = (0..<40).map { "m\($0)" }
        func text(_ order: [Int]) -> String { "{\(order.map { "\"\(names[$0])\":\($0 * $0)" }.joined(separator: ","))}" }
        for order in [Array(0..<40), (0..<40).reversed(), (0..<40).map { $0 * 7 % 40 }] {
            let forty = try read(Forty.self, text(order))
            #expect(forty.values == (0..<40).map { $0 * $0 })
        }
        for missing in [0, 20, 39] { #expect(error(Forty.self, text((0..<40).filter { $0 != missing })) == failure(.missing(name: names[missing]), 0)) }
    }

    @Test func `generic, recursive, nested, and private types`() throws {
        let page = try read(Page<Author, Int>.self, #"{"items":[{"name":"a"},{"name":"b","age":2}],"pages":{"x":[{"name":"c"}]}}"#)
        #expect(page.items == [Author(name: "a"), Author(name: "b", age: 2)] && page.next == nil && page.pages == ["x": [Author(name: "c")]])
        #expect(error(Page<Int, Int>.self, #"{"items":[1],"next":"x"}"#) == failure(.mismatch(expected: "number"), 20, [.name("next")]))
        #expect(try read(Tree.self, #"{"value":1,"children":[{"value":2},{"children":[{"value":4}],"value":3}]}"#)
            == Tree(value: 1, children: [Tree(value: 2), Tree(value: 3, children: [Tree(value: 4)])]))
        #expect(try read(Outer.Inner.self, #"{"innermost":{"x":1},"level":300}"#) == Outer.Inner(innermost: Outer.Inner.Innermost(x: 1), level: .high))
        #expect(try read(Hidden.self, #"{"x":1}"#) == Hidden(x: 1))
        #expect(try read(Visible.self, #"{"id":1}"#) == Visible(id: 1))
        #expect(try read(Visible.self, #"{"id":1,"secret":"x"}"#) != Visible(id: 1))
        #expect(try read(Reused.self, #"{"members":1,"source":2,"_scanner":3,"_start":4,"_name":5,"_index":6,"_value":7,"value0":8,"scanner":9}"#)
            == Reused(members: 1, source: 2, _scanner: 3, _start: 4, _name: 5, _index: 6, _value: 7, value0: 8, scanner: 9))
    }

    /// Members in their order, without those that are `nil`, but with a null where reading would otherwise make it a default.
    @Test func `written members`() throws {
        func text(_ value: some JSONWritable) -> String { String(decoding: value.json(), as: UTF8.self) }
        var message = Message(id: 1, createdAt: "now", author: Author(name: "n"))
        #expect(text(message) == #"{"id":1,"created_at":"now","tags":["none"],"limit":7,"author":{"name":"n"}}"#)
        message = Message(id: 1, createdAt: "now", author: Author(name: "n", age: 3))
        message.limit = nil
        message.inReplyTo = 5
        message.kind = .page
        #expect(try read(Message.self, text(message)) == message)
        #expect(text(message).contains(#""limit":null"#))
        #expect(text(NothingAtAll()) == "{}" && text([NothingAtAll(), NothingAtAll()]) == "[{},{}]")
        #expect(text(One(value: [1, 2.5])) == #"{"value":[1,2.5]}"#)
        #expect(text([Level.low, .high]) == "[1,300]")
    }

    /// What's written is read as it was, and is what `JSONValue` reads too: every kind of record and name.
    @Test func `written and read`() throws {
        func check(_ value: some JSONReadable & JSONWritable & Equatable) throws {
            let text = value.json()
            #expect(try type(of: value).init(json: text) == value)
            #expect(try JSONValue(json: text.span.bytes).json() == text)
        }
        var names = Names()
        try check(names)
        for (index, path) in ([\.a, \.abcdefgh, \.abcdefghijklmnopq, \.abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ, \.nameless, \.composed, \.decomposed, \.größe, \.punctuated, \.default] as [WritableKeyPath<Names, Int?>]).enumerated() {
            names[keyPath: path] = index
            try check(names)
        }
        try check(Snakes())
        try check(Tree(value: 1, children: [Tree(value: 2), Tree(value: 3, children: [Tree(value: 4)])]))
        try check(Outer.Inner(innermost: Outer.Inner.Innermost(x: 1), level: .high))
        try check(Hidden(x: 1))
        try check(Visible(id: 1))
        try check(Missing(a: 1, b: nil, c: 3, d: 4))
        try check(Reused(members: 1, source: 2, _scanner: 3, _start: 4, _name: 5, _index: 6, _value: 7, value0: 8, scanner: 9))
        for kind in [.user, .none, .longerThanEight, .default, .spaced, .accented, .empty] as [Sort] { try check([kind, kind]) }
        let page = try read(Page<Author, Int>.self, #"{"items":[{"name":"a"}],"next":2,"pages":{"x":[{"name":"c"}]}}"#)
        #expect(String(decoding: page.json(), as: UTF8.self) == #"{"items":[{"name":"a"}],"next":2,"pages":{"x":[{"name":"c"}]}}"#)
    }

    @Test func enumerations() throws {
        for tail in ["", "                    "] {
            for (text, kind) in [("user", .user), ("none", .none), ("some", .some), ("page", .page), ("longerThanEight", .longerThanEight), ("default", .default), (#"a \"page\""#, .spaced), ("é", .accented), ("", .empty), (#"\u00e9"#, .accented),
                                 (#"us\u0065r"#, .user)] as [(String, Sort)] {
                #expect(try read([Sort].self, "[\"\(text)\"\(tail)]") == [kind])
                #expect(try read(Sort.self, "\"\(text)\"\(tail)") == kind)
            }
            #expect(error([Sort].self, "[ \"usex\"\(tail)]") == failure(.refused(#"no Sort is "usex""#), 2, [.index(0)]))
            #expect(error([Sort].self, "[\"us\\ner\"\(tail)]") == failure(.refused("no Sort is \"us\ner\""), 1, [.index(0)]))
            #expect(error([Sort].self, "[1\(tail)]") == failure(.mismatch(expected: "string"), 1, [.index(0)]))
        }
        #expect(error([Sort].self, "[\"user]") == failure(.text(.insufficientData), 7, [.index(0)]))
        #expect(try read([Level].self, "[1,300,1.0,3e2]") == [.low, .high, .low, .high])
        #expect(error([Level].self, "[1,2]") == failure(.refused("no Level is 2"), 3, [.index(1)]))
        #expect(error([Level].self, "[\"low\"]") == failure(.mismatch(expected: "number"), 1, [.index(0)]))
    }
}

/// More members than are read in one function.
@JSONRecord struct Sixty: Equatable {
    var m0: Int
    var m1: String
    var m2: Int?
    var m3: [Int] = [7]
    var m4: Level??
    var m5: Int
    var m6: String
    var m7: Int?
    var m8: [Int] = [7]
    var m9: Level??
    var m10: Int
    var m11: String
    var m12: Int?
    var m13: [Int] = [7]
    var m14: Level??
    var m15: Int
    var m16: String
    var m17: Int?
    var m18: [Int] = [7]
    var m19: Level??
    var m20: Int
    var m21: String
    var m22: Int?
    var m23: [Int] = [7]
    var m24: Level??
    var m25: Int
    var m26: String
    var m27: Int?
    var m28: [Int] = [7]
    var m29: Level??
    var m30: Int
    var m31: String
    var m32: Int?
    var m33: [Int] = [7]
    var m34: Level??
    var m35: Int
    var m36: String
    var m37: Int?
    var m38: [Int] = [7]
    var m39: Level??
    var m40: Int
    var m41: String
    var m42: Int?
    var m43: [Int] = [7]
    var m44: Level??
    var m45: Int
    var m46: String
    var m47: Int?
    var m48: [Int] = [7]
    var m49: Level??
    var m50: Int
    var m51: String
    var m52: Int?
    var m53: [Int] = [7]
    var m54: Level??
    var m55: Int
    var m56: String
    var m57: Int?
    var m58: [Int] = [7]
    var m59: Level??
}
