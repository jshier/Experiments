import Bytes
import BytesTestSupport
import HTTPBytes
import Testing

func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

func text(_ span: RawSpan) -> String {
    String(decoding: (0..<span.byteCount).map { span.load(fromByteOffset: $0, as: UInt8.self) }, as: UTF8.self)
}

@Suite struct FieldNameTests {
    /// Every known name is found from its lowercase, canonical, and uppercase spellings, and spells itself back.
    @Test func everyNameIsFoundInAnyCase() {
        for index in 0..<HTTPFieldName.knownCount {
            let name = HTTPFieldName(index: index)!
            let lower = text(name.lowercaseBytes), canonical = text(name.canonicalBytes)
            #expect(lower == canonical.lowercased())
            for spelling in [lower, canonical, canonical.uppercased()] {
                #expect(HTTPFieldName(caseInsensitive: bytes(spelling).span.bytes) == name, "\(spelling)")
            }
            #expect(name.description == canonical)
        }
        #expect(HTTPFieldName.contentType.description == "Content-Type")
        #expect(HTTPFieldName.eTag.description == "ETag")
        #expect(HTTPFieldName.pseudoPath.isPseudoHeader && !HTTPFieldName.host.isPseudoHeader)
    }

    /// Names one edit away from a known name, and random tokens, aren't taken for known names.
    @Test func nearMissesAreUnknown() {
        for index in 0..<HTTPFieldName.knownCount {
            let name = Array(text(HTTPFieldName(index: index)!.lowercaseBytes).utf8)
            var longer = name; longer.append(0x78)
            var shorter = name; shorter.removeLast()
            var changed = name; changed[changed.count / 2] = changed[changed.count / 2] == 0x7A ? 0x79 : 0x7A
            for variant in [longer, shorter, changed] where !variant.isEmpty {
                let found = HTTPFieldName(caseInsensitive: variant.span.bytes)
                #expect(found == nil || text(found!.lowercaseBytes) == String(decoding: variant, as: UTF8.self))
            }
        }
        var generator = SplitMix64(seed: 9)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz-0123456789".utf8)
        for _ in 0..<20_000 {
            let length = Int(generator.next() % 30) + 1
            let token = (0..<length).map { _ in alphabet[Int(generator.next() % UInt64(alphabet.count))] }
            if let found = HTTPFieldName(caseInsensitive: token.span.bytes) {
                #expect(text(found.lowercaseBytes) == String(decoding: token, as: UTF8.self))
            }
        }
    }

    @Test func staticTableIndexes() {
        #expect(HTTPFieldName.pseudoAuthority.hpackStaticIndex == 1 && HTTPFieldName.pseudoAuthority.qpackStaticIndex == 0)
        #expect(HTTPFieldName.wwwAuthenticate.hpackStaticIndex == 61)
        #expect(HTTPFieldName.xFrameOptions.qpackStaticIndex == 97 && HTTPFieldName.xFrameOptions.hpackStaticIndex == nil)
        #expect(HTTPFieldName.connection.hpackStaticIndex == nil && HTTPFieldName.connection.qpackStaticIndex == nil)
    }
}

@Suite struct MethodTests {
    @Test func methods() {
        for (method, spelling) in [(HTTPMethod.get, "GET"), (.head, "HEAD"), (.post, "POST"), (.put, "PUT"), (.delete, "DELETE"),
                                   (.connect, "CONNECT"), (.options, "OPTIONS"), (.trace, "TRACE"), (.patch, "PATCH")] {
            #expect(HTTPMethod(bytes(spelling).span.bytes) == method)
            #expect(method.description == spelling && method.byteCount == spelling.utf8.count)
        }
        #expect(HTTPMethod(bytes("get").span.bytes) != .get)
        let long = HTTPMethod(bytes("VERSION-CONTROL!").span.bytes)
        #expect(long?.description == "VERSION-CONTROL!" && long?.byteCount == 16)
        #expect(HTTPMethod(bytes("UPDATEREDIRECTREF").span.bytes) == nil)
        #expect(HTTPMethod(bytes("").span.bytes) == nil)
        #expect(HTTPMethod(bytes("GE T").span.bytes) == nil)
    }
}

/// The character classes' literal tables, checked against the characters they're written from.
@Suite struct CharacterClassTests {
    static let tchar = "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    static let uri = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?%[]"

    @Test func literalsMatchTheirMembers() {
        #expect(HTTPCharacters.token == ASCIISet(members: Self.tchar.utf8))
        #expect(StructuredFieldScan.tokenCharacters == ASCIISet(members: (Self.tchar + ":/").utf8))
        #expect(HTTPRequestTarget.uriCharacters == ASCIISet(members: Self.uri.utf8))
        #expect(HTTPRequestTarget.ipLiteralStop == ASCIISet(members: "[]/?@%".utf8))
        #expect(HTTPRequestTarget.registeredNameStop == ASCIISet(members: "/?@[]:".utf8))
        #expect(HTTPHost.registeredNameCharacters == ASCIISet(members: Self.uri.utf8.filter { !":@/?[]".utf8.contains($0) }))
    }

    /// The lane tests match exactly the bytes outside their sets, every byte from 0 to 255 included.
    @Test func laneTestsAreComplements() {
        for block in 0..<16 {
            let lanes = ByteLanes((0..<16).reduce(into: SIMD16<UInt8>()) { $0[$1] = UInt8(block * 16 + $1) })
            let nonToken = HTTPCharacters.nonToken(lanes).highBits, nonURI = HTTPRequestTarget.nonURIByte(lanes).highBits
            for lane in 0..<16 {
                let byte = UInt8(block * 16 + lane)
                #expect((nonToken[lane] & 0x80 != 0) == !Self.tchar.utf8.contains(byte), "\(byte)")
                #expect((nonURI[lane] & 0x80 != 0) == !Self.uri.utf8.contains(byte), "\(byte)")
            }
        }
    }

    /// `HTTPToken.decimal` against the standard library: digits up to `Int.max`, nothing else.
    @Test func decimals() {
        func reference(_ text: String) -> Int? {
            guard text.utf8.allSatisfy({ $0 &- 0x30 < 10 }) else { return nil }
            return Int(text)
        }
        var generator = SplitMix64(seed: 18)
        var cases = ["", "0", "00", "007", "123456789012345678", "999999999999999999", "1234567890123456789", "9223372036854775807", "9223372036854775808", "99999999999999999999", "12a", "-1", "+1", " 1", "1 "]
        for length in 1...20 {
            cases.append(String((0..<length).map { _ in Character(UnicodeScalar(0x30 + UInt8(generator.next() % 10))) }))
        }
        for text in cases {
            #expect(HTTPToken.decimal(bytes(text).span.bytes) == reference(text), "\(text)")
        }
    }
}

@Suite struct FieldStoreTests {
    @Test func appendFindAndReuse() throws {
        var store = HTTPFieldStore()
        for round in 0..<3 {
            try store.append(.host, value: bytes("example.com").span.bytes)
            try store.append(name: bytes("X-Custom").span.bytes, value: bytes("one").span.bytes)
            try store.append(name: bytes("content-TYPE").span.bytes, value: bytes("text/plain").span.bytes, flags: HTTPFieldStore.neverIndexed)
            for index in 0..<20 {
                try store.append(name: bytes("X-\(index)").span.bytes, value: bytes("\(index)").span.bytes)
            }
            try store.append(.setCookie, value: bytes("a=1").span.bytes)
            try store.append(.setCookie, value: bytes("b=2").span.bytes)
            #expect(store.count == 25)
            // `Optional.map` doesn't take `~Escapable` values: unwrap with `if let`.
            if let host = store.firstValue(of: .host) { #expect(text(host) == "example.com") } else { Issue.record("no host") }
            if let type = store.firstValue(of: .contentType) { #expect(text(type) == "text/plain") } else { Issue.record("no type") }
            #expect(store.firstIndex(of: .setCookie) == 23 && store.firstIndex(of: .setCookie, from: 24) == 24)
            #expect(store.firstIndex(of: .age) == nil)
            do {
                // `#expect` can't capture a view: compare first.
                let custom = store.field(at: 1)
                // (Nor can `&&`'s autoclosure.)
                let name = text(custom.name), value = text(custom.value), known = custom.knownName
                #expect(name == "X-Custom" && value == "one" && known == nil)
            }
            #expect(store.field(at: 2).knownName == .contentType && store.flags(at: 2) == HTTPFieldStore.neverIndexed)
            if round < 2 { store.removeAll() }
        }
    }

    /// Fields with a secret among them are written over, and the memory is used again.
    @Test func clearedFields() throws {
        var store = HTTPFieldStore(byteCapacity: 256, fieldCapacity: 4)
        try store.append(.accept, value: bytes("*/*").span.bytes)
        #expect(!store.hasNeverIndexed)
        try store.append(.authorization, value: bytes("Bearer secret").span.bytes, flags: HTTPFieldStore.neverIndexed)
        #expect(store.hasNeverIndexed)
        // (An address that outlives its span: the store keeps its memory.)
        let secret = store.field(at: 1).value.withUnsafeBytes { $0 }
        #expect(secret.elementsEqual("Bearer secret".utf8))
        store.clear()
        #expect(secret.allSatisfy { $0 == 0 })
        #expect(store.isEmpty && store.byteCount == 0 && !store.hasNeverIndexed)
        try store.append(.host, value: bytes("a").span.bytes)
        #expect(store.count == 1 && store.flags(at: 0) == 0)
    }

    /// Strings are what their bytes are.
    @Test func fieldsFromStrings() throws {
        var store = HTTPFieldStore(), expected = HTTPFieldStore()
        try store.append(name: "Accept", value: "*/*")
        try store.append(name: "x-\(1)", value: "grüße", flags: HTTPFieldStore.neverIndexed)
        try store.append(.userAgent, value: "a")
        try expected.append(name: bytes("Accept").span.bytes, value: bytes("*/*").span.bytes)
        try expected.append(name: bytes("x-1").span.bytes, value: bytes("grüße").span.bytes, flags: HTTPFieldStore.neverIndexed)
        try expected.append(.userAgent, value: bytes("a").span.bytes)
        #expect(store.count == 3)
        for index in 0..<3 {
            #expect([UInt8](copying: store.field(at: index).name) == [UInt8](copying: expected.field(at: index).name))
            #expect([UInt8](copying: store.field(at: index).value) == [UInt8](copying: expected.field(at: index).value))
            #expect(store.field(at: index).knownName == expected.field(at: index).knownName && store.flags(at: index) == expected.flags(at: index))
        }
        #expect(throws: HTTPFieldError.invalidName) { try store.append(name: "a b", value: "a") }
        #expect(throws: HTTPFieldError.invalidValue) { try store.append(name: "a", value: "a\r\nb") }
        #expect(store.count == 3)
    }

    @Test func invalidFieldsAreRejected() {
        var store = HTTPFieldStore()
        #expect(throws: HTTPFieldError.invalidName) { try store.append(name: bytes("").span.bytes, value: bytes("a").span.bytes) }
        #expect(throws: HTTPFieldError.invalidName) { try store.append(name: bytes("a b").span.bytes, value: bytes("a").span.bytes) }
        #expect(throws: HTTPFieldError.invalidValue) { try store.append(.host, value: bytes(" a").span.bytes) }
        #expect(throws: HTTPFieldError.invalidValue) { try store.append(.host, value: bytes("a\r\nb").span.bytes) }
        #expect(throws: HTTPFieldError.invalidValue) { try store.append(.host, value: bytes("a\u{7F}").span.bytes) }
        #expect(store.isEmpty)
    }
}
