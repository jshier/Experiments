import Bytes
import BytesTestSupport
import Comparing
import CxxReferences
import Foundation
import HTTPBytes
import RustReferences

// Dates, URLs, cookies, and Structured Fields. The values are those of the heads' corpora that every contestant reads, and reads alike: how many aren't
// is said on standard error.

/// Values one after another: value i is `bytes[starts[i] ..< ends[i]]`.
private struct Values {
    let bytes: Fixed<UInt8>, starts: Fixed<Int>, ends: Fixed<Int>

    init(_ values: [[UInt8]]) {
        var bytes: [UInt8] = [], starts: [Int] = [], ends: [Int] = []
        for value in values {
            starts.append(bytes.count)
            bytes += value
            ends.append(bytes.count)
        }
        (self.bytes, self.starts, self.ends) = (Fixed(bytes, padding: 64), Fixed(starts), Fixed(ends))
    }

    /// Folds what `read` gives for each; 0 if it gives `nil`.
    @inline(__always)
    func each(_ read: (RawSpan) -> UInt64?) -> UInt64 {
        let all = bytes.bytes
        var hash: UInt64 = 0
        for index in 0..<starts.count {
            // Both are below `count`.
            guard let value = unsafe read(all.extracting(starts.memory[index]..<ends.memory[index])) else { return 0 }
            hash = fold(hash, value)
        }
        return hash
    }
}

private typealias ValueFunction = (UnsafePointer<UInt8>?, UnsafePointer<Int>?, UnsafePointer<Int>?, Int) -> UInt64

/// A row over those of `values` that every reader gives the same for.
private func valueRow(_ name: String, per unit: String, count: Int, _ values: @escaping () -> [[UInt8]], own: @escaping (Values) -> UInt64, _ rivals: [(String, ValueFunction)]) -> Row {
    Row("Field values and URLs", name, per: unit, units: count) {
        func readers(_ values: Values) -> [(String, () -> UInt64)] {
            [("HTTPBytes", { own(values) })] + rivals.map { name, read in
                (name, { unsafe read(values.bytes.start, values.starts.start, values.ends.start, values.starts.count) })
            }
        }
        let all = values()
        var refused = [Int](repeating: 0, count: rivals.count + 1), differing = 0
        let agreed = all.filter { value in
            let answers = readers(Values([value])).map { $0.1() }
            for (index, answer) in answers.enumerated() where answer == 0 { refused[index] += 1 }
            if !answers.contains(0), Set(answers).count > 1 { differing += 1 }
            return answers[0] != 0 && Set(answers).count == 1
        }
        let refusals = zip(["HTTPBytes"] + rivals.map(\.0), refused).map { "\($0) refuses \($1)" }.joined(separator: ", ")
        fputs("\(name): \(agreed.count) of \(all.count) values; \(refusals), \(differing) read differently\n", stderr)
        precondition(agreed.count == count, "\(name): \(agreed.count) values, not \(count)")
        return readers(Values(agreed)).map { Contestant($0.0, run: $0.1) }
    }
}

/// The values of the fields named `names` in `corpora`' heads.
private func fieldValues(_ corpora: [HeadCorpus], _ names: [String]) -> [[UInt8]] {
    let names = names.map { Array($0.utf8) }
    var values: [[UInt8]] = []
    for corpus in corpora {
        for line in corpus.bytes.elements.split(separator: 0x0A) {
            guard let colon = line.firstIndex(of: 0x3A), colon - line.startIndex < 20 else { continue }
            let name = line[..<colon].map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
            guard names.contains(name) else { continue }
            values.append(Array(line[(colon + 1)...].drop { $0 == 0x20 }.reversed().drop { $0 == 0x0D || $0 == 0x20 }.reversed()))
        }
    }
    return values
}

/// `https://`, `Host`, and target of the corpora's requests.
private func urls() -> [[UInt8]] {
    var urls: [[UInt8]] = []
    for corpus in [requests.value, top1kRequests.value] {
        let bytes = corpus.bytes.elements, starts = corpus.offsets.elements
        for (start, end) in zip(starts, starts.dropFirst() + [bytes.count]) {
            let head = Array(bytes[start..<end]), words = head.prefix { $0 != 0x0D }.split(separator: 0x20)
            let host = fieldValues([HeadCorpus(head)], ["host"]).first ?? Array("example.com".utf8)
            if words[1].first == 0x2F { urls.append(Array("https://".utf8) + host + words[1]) }
        }
    }
    return urls
}

// MARK: - HTTPBytes

@inline(never)
private func readDates(_ values: Values) -> UInt64 {
    values.each { value in (try? HTTPDate(parsing: value)).map { UInt64(bitPattern: $0.secondsSince1970) } }
}

@inline(never)
private func writeDates(first: Int64, step: Int64, count: Int64) -> UInt64 {
    var hash: UInt64 = 0, output = [UInt8](repeating: 0, count: 29)
    for index in 0..<count {
        let date = HTTPDate(secondsSince1970: first &+ index &* step)
        let isWritten: Void? = try? output.withOutputRawSpan(overwritingFrom: 0) { span throws(BytesError) in
            try span.withAlignedBytesWriter { writer throws(BytesError) in try date.write(to: &writer) }
        }
        guard isWritten != nil else { return 0 }
        let written = output.span.bytes
        // Both lie in its 29 bytes.
        hash = unsafe fold(hash, written.unsafeLoadUnaligned(fromUncheckedByteOffset: 17, as: UInt64.self)
            ^ written.unsafeLoadUnaligned(fromUncheckedByteOffset: 4, as: UInt64.self))
    }
    return hash
}

@inline(never)
private func readURLs(_ values: Values) -> UInt64 {
    values.each { value in
        guard let url = try? HTTPURL(parsing: value) else { return nil }
        var query = 0
        if let text = url.query { query = text.byteCount + 1 }
        return UInt64(url.host.byteCount) | UInt64(url.path.byteCount) << 16 | UInt64(query) << 32 | UInt64(url.port) << 48
    }
}

@inline(never)
private func readCookies(_ values: Values) -> UInt64 {
    values.each { value in
        var cookies = HTTPCookies(value), hash: UInt64 = 1
        while let cookie = cookies.next() { hash = fold(hash, UInt64(cookie.name.byteCount) | UInt64(cookie.value.byteCount) << 32) }
        return hash
    }
}

@inline(__always)
private func weight(_ item: HTTPStructuredBareItem) -> Int {
    switch item {
    case let .integer(value): Int(value)
    case let .decimal(value): Int(value.thousandths)
    case let .string(value): value.byteCount
    case let .token(value): value.byteCount
    case .byteSequence: 1
    case let .boolean(value): value ? 1 : 0
    case let .date(value): Int(value)
    case let .displayString(value): value.byteCount
    }
}

@inline(__always)
private func weight(_ member: HTTPStructuredMember) -> Int {
    var total = 0
    switch member {
    case let .item(item):
        total &+= weight(item.bareItem)
        var parameters = item.parameters
        while let parameter = parameters.next() { total &+= parameter.key.byteCount }
    case var .innerList(list):
        while let item = list.next() { total &+= weight(item.bareItem) }
    }
    return total
}

@inline(never)
private func readDictionaries(_ value: Fixed<UInt8>, count: Int) -> UInt64 {
    var total = 0
    for _ in 0..<count {
        var dictionary = HTTPStructuredDictionary(value.bytes)
        do {
            while let member = try dictionary.next() { total &+= member.key.byteCount &+ weight(member.value) }
        } catch { return 0 }
    }
    return UInt64(total)
}

@inline(never)
private func readLists(_ value: Fixed<UInt8>, count: Int) -> UInt64 {
    var total = 0
    for _ in 0..<count {
        var list = HTTPStructuredList(value.bytes)
        do {
            while let member = try list.next() { total &+= weight(member) }
        } catch { return 0 }
    }
    return UInt64(total)
}

// MARK: - Rows

private func structuredRow(_ name: String, _ text: String, own: @escaping (Fixed<UInt8>, Int) -> UInt64, _ other: @escaping (UnsafePointer<UInt8>?, Int, Int) -> UInt64) -> Row {
    Row("Field values and URLs", name, per: "field", units: 1_000) {
        let value = Fixed(Array(text.utf8), padding: 64)
        return [Contestant("HTTPBytes") { own(value, 1_000) }, Contestant("sfv") { unsafe other(value.start, value.count, 1_000) }]
    }
}

var valueRows: [Row] { [
    valueRow("dates read (Date, Last-Modified)", per: "date", count: 3_343, {
        fieldValues([responses.value, top1kResponses.value], ["date", "last-modified"])
    }, own: readDates, [("httpdate", httpdate_parse)]),
    Row("Field values and URLs", "dates written", per: "date", units: 1_000) {
        [
            Contestant("HTTPBytes") { writeDates(first: 1_700_000_000, step: 86_413, count: 1_000) },
            Contestant("httpdate") { httpdate_write(1_700_000_000, 86_413, 1_000) },
        ]
    },
    valueRow("URLs of requests (ada and url normalize by WHATWG; HTTPURL follows curl's rules, and doesn't)", per: "URL", count: 3_934, urls, own: readURLs, [("ada", ada_urls), ("url", url_parse)]),
    valueRow("cookies (Cookie)", per: "field", count: 790, { fieldValues([requests.value, top1kRequests.value], ["cookie"]) }, own: readCookies, [("cookie", cookie_parse)]),
    structuredRow("Priority", "u=5, i", own: readDictionaries, sfv_dictionary),
    structuredRow("dictionary of 6 members", #"a=1, b;x=?0;y="some string", c=(1 2 3);p=:cHJldGVuZCB0aGlzIGlzIGJpbmFyeQ==:, d=4.5, e=@1659578233, f=token"#, own: readDictionaries, sfv_dictionary),
    structuredRow("list of 5 members", #""Sec-CH-UA-Platform", "Sec-CH-UA-Model", sec-ch-ua;v="126", (1 2);q=0.5, ?1"#, own: readLists, sfv_list),
] }
