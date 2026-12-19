import Foundation
import HTTP1
import HTTPBytes

// Parse a request head (14 headers, 747 bytes) so that headers can be looked up, then look up three: Host, Content-Type,
// and User-Agent. Every version returns the total length of those three values (0 for a missing one).

/// A typical request head.
public let sampleRequestHead = """
POST /api/v2/items?sort=asc&limit=50 HTTP/1.1\r
Host: api.example.com\r
User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Safari/605.1.15\r
Accept: application/json, text/plain, */*\r
Accept-Language: en-US,en;q=0.9\r
Accept-Encoding: gzip, deflate, br\r
Content-Type: application/json; charset=utf-8\r
Content-Length: 348\r
Connection: keep-alive\r
Cache-Control: no-cache\r
Origin: https://www.example.com\r
Referer: https://www.example.com/items/42\r
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.e30.Et9HFtf9R3GEMA0IICOfFMVXY7kkTX1wr4qCyhIf58U\r
Cookie: session=8f14e45fceea167a5a36dedd4bea2543; theme=dark; tz=Europe/Paris\r
X-Request-Id: 7c9e6679-7425-40de-944b-e07fc1f90ae7\r
\r

"""

private let wanted = ["host", "content-type", "user-agent"]

/// Step 0, what people write: a String, `components(separatedBy:)`, split at ":", trim, lowercased keys.
@inline(never)
public func headersStep0(_ head: [UInt8]) -> Int {
    let text = String(decoding: head, as: UTF8.self)
    var headers: [String: String] = [:]
    for line in text.components(separatedBy: "\r\n").dropFirst() where !line.isEmpty {
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        headers[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
    }
    return wanted.reduce(0) { $0 + (headers[$1]?.utf8.count ?? 0) }
}

/// Step 1, the same with Substrings: no trimmed copies, lines and values are views of one String.
@inline(never)
public func headersStep1(_ head: [UInt8]) -> Int {
    let text = String(decoding: head, as: UTF8.self)
    var headers: [String: Substring] = [:]
    for line in text.split(separator: "\r\n").dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let value = line[line.index(after: colon)...].drop(while: { $0 == " " || $0 == "\t" })
        headers[line[..<colon].lowercased()] = value
    }
    return wanted.reduce(0) { $0 + (headers[$1]?.utf8.count ?? 0) }
}

/// A header's name and value as ranges of the head's bytes.
public struct HeaderRange {
    public var name: Range<Int>
    public var value: Range<Int>
}

/// Step 2, ranges into the input: one array of ranges, no String and no per-header allocation; lookup compares names
/// without regard to case.
@inline(never)
public func headersStep2(_ head: Span<UInt8>) -> Int {
    var ranges: [HeaderRange] = []
    ranges.reserveCapacity(32)
    let count = head.count
    var index = 0
    // Skip the request line.
    while index + 1 < count, !(head[index] == 13 && head[index + 1] == 10) { index += 1 }
    index += 2
    while index + 1 < count {
        let lineStart = index
        var colon = -1
        while index + 1 < count, !(head[index] == 13 && head[index + 1] == 10) {
            if colon < 0, head[index] == UInt8(ascii: ":") { colon = index }
            index += 1
        }
        if index == lineStart { break } // the empty line: the end of the head
        if colon > lineStart {
            var valueStart = colon + 1
            while valueStart < index, head[valueStart] == 32 || head[valueStart] == 9 { valueStart += 1 }
            ranges.append(HeaderRange(name: lineStart..<colon, value: valueStart..<index))
        }
        index += 2
    }
    var total = 0
    for name in wantedNames {
        total += lookup(name, in: ranges, head)
    }
    return total
}

private let wantedNames: [[UInt8]] = wanted.map { Array($0.utf8) }

/// ASCII lowercase of one byte: `A`...`Z` (65...90) gain 32, every other byte is unchanged. (`byte | 0x20` is not that:
/// it also turns a control byte such as CR into `-`.)
@inline(__always)
private func asciiLowercased(_ byte: UInt8) -> UInt8 {
    byte &+ (byte &- 65 < 26 ? 32 : 0)
}

/// The value length of the last header named `name` (`name` is lowercase), as a dictionary keeps the last one it is
/// given; 0 if there is none.
private func lookup(_ name: [UInt8], in ranges: [HeaderRange], _ head: Span<UInt8>) -> Int {
    outer: for range in ranges.reversed() where range.name.count == name.count {
        for offset in 0..<name.count where asciiLowercased(head[range.name.lowerBound + offset]) != name[offset] { continue outer }
        return range.value.count
    }
    return 0
}

/// The high-performance row: HTTPBytes' request parser, which hands out each field as spans of the head.
/// It allocates nothing; the three names are matched as the fields go by. It answers a narrower question than steps 0 to 2:
/// it validates the head (returns -1 for a malformed one) and SUMS the value lengths of every match, so a repeated
/// header counts each time where steps 0 to 2 keep only the last.
@inline(never)
public func headersStep3(_ head: Span<UInt8>) -> Int {
    var parser = HTTP1RequestParser()
    var total = 0
    let bytes = head.bytes
    loop: while true {
        guard let event = try? parser.next(in: bytes) else { return -1 }
        switch event {
        case .requestLine: break
        case let .field(field):
            switch field.knownName {
            case .some(.host), .some(.contentType), .some(.userAgent): total += field.value.byteCount
            default: break
            }
        case .end, .needsMore: break loop
        }
    }
    return total
}
