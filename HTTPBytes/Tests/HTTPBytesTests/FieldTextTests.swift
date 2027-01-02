import Bytes
import BytesTestSupport
import HTTPBytes
import Testing

/// Fields and URLs as text, and fields replaced and removed.
@Suite struct FieldTextTests {
    @Test func textOfFields() throws {
        var fields = HTTPFieldStore()
        try fields.append(.contentType, value: "text/plain")
        try fields.append(name: "X-Id", value: "")
        try fields.append(name: "Set-Cookie", value: "a=1")
        try fields.append(name: "x-id", value: "grüße")
        try fields.append(.setCookie, value: "b=2")
        #expect(fields.text(of: .contentType) == "text/plain" && fields.text(of: "content-TYPE") == "text/plain")
        #expect(fields.text(of: "X-ID") == "" && fields.texts(of: "X-ID") == ["", "grüße"])
        #expect(fields.texts(of: .setCookie) == ["a=1", "b=2"] && fields.texts(of: "SET-cookie") == ["a=1", "b=2"])
        #expect(fields.text(of: .age) == nil && fields.text(of: "x-i") == nil && fields.text(of: "") == nil && fields.texts(of: "x-none").isEmpty)
        #expect(fields.field(at: 3).nameText == "x-id" && fields.field(at: 3).valueText == "grüße")
        // What isn't UTF-8 is repaired, not cut off (a Latin-1 file name).
        try fields.append(name: Array("x-latin".utf8).span.bytes, value: ([0x61, 0xFC, 0x62] as [UInt8]).span.bytes)
        #expect(fields.text(of: "x-latin") == "a\u{FFFD}b" && fields.field(at: 5).valueText == "a\u{FFFD}b")
    }

    @Test func textOfURLs() throws {
        let full = try HTTPURL("https://u:p@[fe80::1%25en0]:8443/a%20b/c?q=1&r#top")
        #expect(full.hostText == "fe80::1" && full.pathText == "/a%20b/c" && full.queryText == "q=1&r" && full.fragmentText == "top")
        let short = try HTTPURL("http://example.com"), empty = try HTTPURL("http://example.com/?#")
        #expect(short.hostText == "example.com" && short.pathText == "/" && short.queryText == nil && short.fragmentText == nil)
        #expect(empty.queryText == "" && empty.fragmentText == "")
    }

    /// A store's fields, as they were appended.
    struct Field: Equatable { var name: String, value: String, flags: UInt8 = 0 }

    static func contents(_ fields: borrowing HTTPFieldStore) -> [Field] {
        (0..<fields.count).map { Field(name: fields.field(at: $0).nameText, value: fields.field(at: $0).valueText, flags: fields.flags(at: $0)) }
    }

    @Test func replacedAndRemoved() throws {
        var fields = HTTPFieldStore()
        for (name, value) in [("A", "1"), ("Accept", "one"), ("x-b", "2"), ("accept", "two"), ("X-B", "3"), ("C", "4")] { try fields.append(name: name, value: value) }
        // In the first one's place, longer and shorter; the others go.
        try fields.set(.accept, "text/html, */*")
        #expect(Self.contents(fields) == [Field(name: "A", value: "1"), Field(name: "accept", value: "text/html, */*"), Field(name: "x-b", value: "2"), Field(name: "X-B", value: "3"), Field(name: "C", value: "4")])
        try fields.set("X-b", "")
        #expect(Self.contents(fields) == [Field(name: "A", value: "1"), Field(name: "accept", value: "text/html, */*"), Field(name: "X-b", value: ""), Field(name: "C", value: "4")])
        // New ones are last.
        try fields.set(.host, "a")
        try fields.set("D", "5")
        #expect(Self.contents(fields).suffix(2) == [Field(name: "host", value: "a"), Field(name: "D", value: "5")])
        #expect(fields.byteCount == 1 + 1 + 6 + 14 + 3 + 0 + 1 + 1 + 4 + 1 + 1 + 1)
        #expect(fields.firstIndex(of: .host) == 4 && fields.firstIndex(of: .accept) == 1)
        let hadAccept = fields.remove(.accept), hasAccept = fields.remove("ACCEPT"), hadC = fields.remove("c"), hadNone = fields.remove("x-none")
        #expect(hadAccept && !hasAccept && hadC && !hadNone)
        #expect(Self.contents(fields) == [Field(name: "A", value: "1"), Field(name: "X-b", value: ""), Field(name: "host", value: "a"), Field(name: "D", value: "5")])
        // On an error nothing has changed.
        let before = Self.contents(fields)
        #expect(throws: HTTPFieldError.invalidValue) { try fields.set("A", "a\r\nb: c") }
        #expect(throws: HTTPFieldError.invalidValue) { try fields.set(.host, " a") }
        #expect(throws: HTTPFieldError.invalidName) { try fields.set("A b", "a") }
        #expect(throws: HTTPFieldError.invalidName) { try fields.set("", "a") }
        #expect(throws: HTTPFieldError.invalidName) { try fields.set(":path", "/") }
        #expect(Self.contents(fields) == before)
        #expect(fields.text(of: "A") == "1")
    }

    /// Whether a request's fields need a look isn't forgotten, and isn't asked of a store with nothing in it.
    @Test func requestCheck() throws {
        var fields = HTTPFieldStore()
        try fields.set(.accept, "a")
        #expect(!fields.needsRequestCheck)
        try fields.set("Host", "a")
        #expect(fields.needsRequestCheck)
        fields.remove(.accept)
        #expect(fields.needsRequestCheck)
        fields.remove(.host)
        #expect(!fields.needsRequestCheck && fields.isEmpty && fields.byteCount == 0)
        try fields.set(.pseudoPath, "/")
        #expect(fields.needsRequestCheck)
    }

    /// Any order of calls gives what an array of names and values gives.
    @Test func sameAsAnArray() throws {
        let names = ["accept", "Accept", "host", "cookie", "X-A", "x-a", "x-ab", "authorization"], values = ["", "a", "abc", "a longer value than the others", "grüße"]
        var random = SplitMix64(seed: 47)
        for _ in 0..<400 {
            var fields = HTTPFieldStore(), expected: [Field] = []
            for _ in 0..<30 {
                let name = names[Int(random.next() % 8)], value = values[Int(random.next() % 5)], flags: UInt8 = random.next() % 8 == 0 ? HTTPFieldStore.neverIndexed : 0
                let known = HTTPFieldName(caseInsensitive: Array(name.utf8).span.bytes)
                let places = expected.indices.filter { expected[$0].name.lowercased() == name.lowercased() }
                switch random.next() % 4 {
                case 0, 1:
                    try fields.append(name: name, value: value, flags: flags)
                    expected.append(Field(name: name, value: value, flags: flags))
                case 2:
                    let isKnown = random.next() % 2 == 0 && known != nil
                    if isKnown { try fields.set(known!, value, flags: flags) } else { try fields.set(name, value, flags: flags) }
                    let new = Field(name: isKnown ? name.lowercased() : name, value: value, flags: places.reduce(flags) { $0 | expected[$1].flags })
                    if let first = places.first { expected[first] = new } else { expected.append(new) }
                    for place in places.dropFirst().reversed() { expected.remove(at: place) }
                default:
                    let had = fields.remove(name)
                    #expect(had == !places.isEmpty)
                    for place in places.reversed() { expected.remove(at: place) }
                }
                #expect(Self.contents(fields) == expected)
                #expect(fields.byteCount == expected.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count })
                #expect(fields.hasNeverIndexed == expected.contains { $0.flags != 0 })
                #expect(fields.needsRequestCheck || !expected.contains { $0.name.lowercased() == "host" })
                for name in names { #expect(fields.texts(of: name) == expected.filter { $0.name.lowercased() == name.lowercased() }.map(\.value)) }
            }
        }
    }

    /// A secret that's removed or replaced isn't left behind, nor is the copy of one that was moved.
    @Test func secretsAreWrittenOver() throws {
        func make() throws -> HTTPFieldStore {
            var fields = HTTPFieldStore(byteCapacity: 256, fieldCapacity: 8)
            try fields.append(.accept, value: "*/* and more than that")
            try fields.append(.authorization, value: "Bearer SECRET-SECRET", flags: HTTPFieldStore.neverIndexed)
            try fields.append(name: "x", value: "y")
            return fields
        }
        func memory(_ fields: borrowing HTTPFieldStore, _ count: Int) -> [UInt8] {
            // (An address that outlives its span: the store keeps its memory, which had `count` bytes in it.)
            let start = fields.field(at: 0).name.withUnsafeBytes { $0.baseAddress! }
            return Array(UnsafeRawBufferPointer(start: start, count: count))
        }
        func has(_ text: String, _ bytes: [UInt8]) -> Int { bytes.indices.count { bytes[$0...].starts(with: text.utf8) } }
        for change in 0..<4 {
            var fields = try make()
            let count = fields.byteCount
            #expect(has("SECRET", memory(fields, count)) == 2)
            switch change {
            case 0: fields.remove(.authorization)
            case 1: try fields.set(.authorization, "none")
            // The secret is moved: there's one of it, at its new place.
            case 2: fields.remove(.accept)
            default: try fields.set(.accept, "")
            }
            let left = memory(fields, count)
            #expect(has("SECRET", left) == (change < 2 ? 0 : 2), "\(change)")
            #expect(left[fields.byteCount...].allSatisfy { $0 == 0 }, "\(change)")
            #expect(fields.hasNeverIndexed == (change != 0))
        }
    }
}
