import Bytes
import BytesTestSupport
import HTTPBytes
import Testing

/// Keys given more than once, in dictionaries, parameters, and `Content-Disposition`: what's found by sorting has to be what's found by comparing each key with all others.
@Suite struct RepeatedKeyTests {
    typealias Encoder = HTTPStructuredFieldEncoder

    /// What's written of `field`, or why nothing is.
    static func written(_ field: [UInt8], capacity: Int? = nil, _ write: (RawSpan, inout AlignedBytesWriter) throws(HTTPStructuredFieldError) -> Void) -> Result<String, HTTPStructuredFieldError> {
        var output = [UInt8](repeating: 0, count: capacity ?? field.count * 2 + 16), count = 0
        do throws(HTTPStructuredFieldError) {
            var span = output.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try write(field.span.bytes, &writer)
            count = writer.byteCount
        } catch { return .failure(error) }
        return .success(String(decoding: output[..<count], as: UTF8.self))
    }

    // MARK: By comparing (as until 2027-01-02)

    static func comparedDictionary(_ field: RawSpan, _ writer: inout AlignedBytesWriter) throws(HTTPStructuredFieldError) {
        let dictionary = HTTPStructuredDictionary(field)
        var members = dictionary, index = 0, first = true
        while let member = try members.next() {
            defer { index += 1 }
            var earlier = dictionary, seen = false
            for _ in 0..<index {
                if let other = try earlier.next(), other.key.bytesEqual(member.key) { seen = true }
            }
            if seen { continue }
            if !first { try Encoder.writeMemberSeparator(to: &writer) }
            first = false
            var later = members, last = member
            while let other = try later.next() {
                if other.key.bytesEqual(member.key) { last = other }
            }
            switch last.value {
            case let .item(item):
                try Encoder.writeDictionaryMember(key: member.key, value: item.bareItem, to: &writer)
                try comparedParameters(item.parameters, &writer)
            case let .innerList(list):
                try Encoder.writeDictionaryKey(member.key, to: &writer)
                try Encoder.writeInnerListStart(to: &writer)
                var items = list, isFirst = true
                while let item = items.next() {
                    if !isFirst { try Encoder.writeInnerListSeparator(to: &writer) }
                    isFirst = false
                    try Encoder.writeBareItem(item.bareItem, to: &writer)
                    try comparedParameters(item.parameters, &writer)
                }
                try Encoder.writeInnerListEnd(to: &writer)
                try comparedParameters(list.parameters, &writer)
            }
        }
    }

    static func comparedParameters(_ all: HTTPStructuredParameters, _ writer: inout AlignedBytesWriter) throws(HTTPStructuredFieldError) {
        var current = all, index = 0
        while let parameter = current.next() {
            defer { index += 1 }
            var earlier = all, seen = false
            for _ in 0..<index {
                if let other = earlier.next(), other.key.bytesEqual(parameter.key) { seen = true }
            }
            if seen { continue }
            var later = current, last = parameter
            while let other = later.next() {
                if other.key.bytesEqual(parameter.key) { last = other }
            }
            try Encoder.writeParameter(key: parameter.key, value: last.value, to: &writer)
        }
    }

    /// As `HTTPContentDisposition.init(parsing:)` checked them.
    static func comparedNames(_ parameters: RawSpan) throws(HTTPFieldValueError) {
        var outer = HTTPParameters(parameters), index = 0
        while let parameter = try outer.next() {
            var inner = HTTPParameters(parameters), earlier = 0
            while earlier < index, let previous = try inner.next() {
                guard !parameter.name.equalsIgnoringASCIICase(previous.name) else { throw .invalidParameter }
                earlier += 1
            }
            index += 1
        }
    }

    // MARK: Fields

    /// A field of `count` members whose keys are some of `keyCount`, with parameters and inner lists that have many of their own now and then, and sometimes something wrong.
    struct Maker {
        var random: SplitMix64

        mutating func below(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
        mutating func key(of keyCount: Int) -> String {
            let number = below(keyCount)
            return ["a", "*b", "k_1", "a-long-key.that-many-have-in-common-"][number % 4] + String(number / 4, radix: 36)
        }

        mutating func value() -> String { ["1", "?0", "?1", "tok/en", "\"s, t;r\"", "1.50", ":YWI=:", "@12", "%\"%c3%bc\""][below(9)] }

        mutating func parameters(_ count: Int, of keyCount: Int) -> String {
            (0..<count).map { _ in ";" + (below(3) == 0 ? "  " : "") + key(of: keyCount) + (below(4) == 0 ? "" : "=" + value()) }.joined()
        }

        /// How many parameters something has: none, a few, or as many as need sorting.
        mutating func parameterCount(_ most: Int) -> Int { below(4) == 0 ? below(most + 1) : 0 }

        mutating func member(_ most: Int) -> String {
            switch below(5) {
            case 0: parameters(parameterCount(most), of: 12)
            case 1: "=(" + (0..<below(4)).map { _ in value() + parameters(parameterCount(most), of: 12) }.joined(separator: " ") + ")" + parameters(parameterCount(most), of: 12)
            default: "=" + value() + parameters(parameterCount(most), of: 12)
            }
        }

        mutating func dictionary(_ count: Int, of keyCount: Int, mostParameters: Int) -> [UInt8] {
            Array((0..<count).map { _ in key(of: keyCount) + member(mostParameters) }.joined(separator: below(2) == 0 ? "," : " ,\t ").utf8)
        }

        mutating func damage(_ field: inout [UInt8]) {
            guard !field.isEmpty else { return }
            field[below(field.count)] = Array(",;=()\"A ".utf8)[below(8)]
        }
    }

    @Test func dictionaries() {
        var maker = Maker(random: SplitMix64(seed: 52))
        var repeated = 0, refused = 0
        for count in 0...40 {
            for round in 0..<8 {
                var field = maker.dictionary(count, of: [1, 4, 20, 400][round % 4], mostParameters: 24)
                if round >= 6 { maker.damage(&field) }
                let found = Self.written(field) { field, writer throws(HTTPStructuredFieldError) in try Encoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) }
                let expected = Self.written(field, Self.comparedDictionary)
                #expect(found == expected, "\(String(decoding: field, as: UTF8.self))")
                // With too little room too.
                let room = maker.below(field.count + 1)
                #expect(Self.written(field, capacity: room) { field, writer throws(HTTPStructuredFieldError) in try Encoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) }
                    == Self.written(field, capacity: room, Self.comparedDictionary))
                if case .failure = expected { refused += 1 } else if count > 16, round % 4 < 3 { repeated += 1 }
            }
        }
        #expect(refused > 20 && repeated > 100)
    }

    @Test func parameters() throws {
        var maker = Maker(random: SplitMix64(seed: 9651))
        for count in 0...40 {
            for keyCount in [1, 4, 20, 400] {
                let field = Array(("1" + maker.parameters(count, of: keyCount)).utf8)
                let found = Self.written(field) { field, writer throws(HTTPStructuredFieldError) in try Encoder.write(HTTPStructuredItem(parsing: field).parameters, to: &writer) }
                #expect(found == Self.written(field) { field, writer throws(HTTPStructuredFieldError) in try Self.comparedParameters(HTTPStructuredItem(parsing: field).parameters, &writer) })
                #expect(try !found.get().isEmpty || count == 0)
            }
        }
    }

    /// The rest of a dictionary that's been read in part, and one whose line follows another.
    @Test func partsOfDictionaries() {
        let members = (0..<40).map { "k\($0 % 30)=\($0)" }, field = Array(members.joined(separator: ", ").utf8)
        let rest = Self.written(field) { field, writer throws(HTTPStructuredFieldError) in
            var dictionary = HTTPStructuredDictionary(field)
            for _ in 0..<5 { _ = try dictionary.next() }
            try Encoder.writeDictionary(dictionary, to: &writer)
        }
        // (0 to 4 come once more, at their only places: after 29.)
        let expected = (5..<30).map { "k\($0)=\($0 < 10 ? $0 + 30 : $0)" } + (0..<5).map { "k\($0)=\($0 + 30)" }
        #expect(rest == .success(expected.joined(separator: ", ")))
        let second = Self.written(field) { field, writer throws(HTTPStructuredFieldError) in
            let line: [UInt8] = [0x61]
            var dictionary = HTTPStructuredDictionary(line.span.bytes)
            while try dictionary.next() != nil {}
            try dictionary.appendFieldLine(field)
            try Encoder.writeDictionary(dictionary, to: &writer)
        }
        #expect(second == .success((0..<30).map { "k\($0)=\($0 < 10 ? $0 + 30 : $0)" }.joined(separator: ", ")))
    }

    @Test func contentDisposition() {
        var maker = Maker(random: SplitMix64(seed: 6266))
        func outcome(_ body: () throws(HTTPFieldValueError) -> Void) -> HTTPFieldValueError? { do throws(HTTPFieldValueError) { try body(); return nil } catch { return error } }
        var refused = 0, taken = 0
        for count in 0...40 {
            for round in 0..<15 {
                // (Few are repeated, and then in capitals: most fields have none, so that later ones are looked at too. `^` and `~` differ by a letter's bit.)
                var names = (0..<count).map { "n\($0)^" }
                if round % 2 == 0, count > 1 { names[maker.below(count)] = ["N0^", "N\(count - 1)^", "n1~", "N\(maker.below(count))^"][maker.below(4)] }
                var parameters = Array(names.map { "; \($0)=" + ["a", "\"b;c\""][maker.below(2)] }.joined().utf8)
                if round % 5 == 0 { maker.damage(&parameters) }
                let value = Array("attachment".utf8) + parameters
                let found = outcome { () throws(HTTPFieldValueError) in _ = try HTTPContentDisposition(parsing: value.span.bytes) }
                // (What's wrong right after the type may be part of it.)
                let type = value.prefix { HTTPMethod([$0].span.bytes) != nil }.count
                let expected = outcome { () throws(HTTPFieldValueError) in try Self.comparedNames(value.span.bytes.extracting(type...)) }
                #expect(found == expected, "\(String(decoding: value, as: UTF8.self))")
                if expected == nil { taken += 1 } else { refused += 1 }
            }
        }
        #expect(refused > 150 && taken > 150)
    }

    /// Thousands: what a peer may send in one field. (By comparing, a dictionary of 8,000 took half a second in a release build.)
    @Test func manyMembers() {
        let count = 2000
        let members = (0..<count).map { "key\($0 % (count - 100))=\($0)" }
        let field = Array(members.joined(separator: ", ").utf8)
        let found = Self.written(field) { field, writer throws(HTTPStructuredFieldError) in try Encoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) }
        #expect(found == .success((0..<count - 100).map { "key\($0)=\($0 < 100 ? $0 + count - 100 : $0)" }.joined(separator: ", ")))
        let parameters = Array(("1;" + members.joined(separator: ";")).utf8)
        let item = Self.written(parameters) { field, writer throws(HTTPStructuredFieldError) in try Encoder.write(HTTPStructuredItem(parsing: field), to: &writer) }
        #expect(item == .success("1" + (0..<count - 100).map { ";key\($0)=\($0 < 100 ? $0 + count - 100 : $0)" }.joined()))
        let names = (0..<count).map { "; name\($0)=a" }.joined()
        #expect(throws: Never.self) { _ = try HTTPContentDisposition(parsing: Array(("inline" + names).utf8).span.bytes) }
        #expect(throws: HTTPFieldValueError.invalidParameter) { _ = try HTTPContentDisposition(parsing: Array(("inline" + names + "; NAME7=a").utf8).span.bytes) }
    }
}
