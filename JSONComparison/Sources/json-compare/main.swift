import Bytes
import BytesJSON
import BytesJSONAsync
import Comparing
import CReferences
import CxxReferences
import Darwin
import Foundation
import RustReferences

/// (One thread.)
nonisolated(unsafe) var sharedReader = JSONReader()
nonisolated(unsafe) var sharedWriter = JSONTextWriter()

func walk(_ view: borrowing JSONView) -> UInt64 {
    var total: UInt64 = 1
    switch view.kind {
    case .array:
        var elements = view.elements
        while let element = elements.next() { total &+= walk(element) }
    case .object:
        var members = view.members
        while let member = members.next() { total &+= UInt64(member.name.utf8Count ?? 0) &+ walk(member.value) }
    case .string: total &+= UInt64(view.utf8Count ?? 0)
    case .number: total &+= view.double?.bitPattern ?? 0
    case .bool, .null: break
    }
    return total
}

/// What `walk` reads, for the comparison: `add` for all of a document.
extension json_digest {
    mutating func add(_ view: borrowing JSONView) {
        switch view.kind {
        case .array:
            json_digest_other(&self, 0)
            var elements = view.elements
            while let element = elements.next() { add(element) }
        case .object:
            json_digest_other(&self, 0)
            var members = view.members
            while let member = members.next() {
                add(member.name.string ?? "")
                add(member.value)
            }
        case .string: add(view.string ?? "")
        case .number: json_digest_number(&self, view.double ?? .nan)
        case .bool, .null: json_digest_other(&self, view.bool == true ? 1 : 0)
        }
    }

    mutating func add(_ value: JSONValue) {
        switch value {
        case let .array(elements):
            json_digest_other(&self, 0)
            for element in elements { add(element) }
        case let .object(object):
            json_digest_other(&self, 0)
            for member in object.members {
                add(member.name)
                add(member.value)
            }
        case let .string(text): add(text)
        case .integer, .double: json_digest_number(&self, value.double ?? .nan)
        case let .bool(value): json_digest_other(&self, value ? 1 : 0)
        case .null: json_digest_other(&self, 0)
        }
    }

    /// What `JSONSerialization` makes.
    mutating func add(_ value: Any) {
        switch value {
        case let array as NSArray:
            json_digest_other(&self, 0)
            for element in array { add(element) }
        case let object as NSDictionary:
            json_digest_other(&self, 0)
            for (name, member) in object {
                add(name as! String)
                add(member)
            }
        case let text as NSString: add(text as String)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { json_digest_other(&self, number.boolValue ? 1 : 0) } else { json_digest_number(&self, number.doubleValue) }
        default: json_digest_other(&self, 0)
        }
    }
}

/// Everything that `JSONReader` finds in a text.
func readDigest(_ text: borrowing Text) -> json_digest? {
    guard let root = try? sharedReader.read(text.span) else { return nil }
    var digest = json_digest()
    digest.add(root)
    return digest
}

let contestants: [Contestant] = [
    // Every value found, and every name, string, and number read: the job in which all do the same, so the one to judge by. (On-Demand checks only what it goes past.)
    Contestant(job: "walk", name: "BytesJSON", run: { text in
        guard let root = try? sharedReader.read(text.span) else { return 0 }
        return walk(root)
    }, digest: readDigest),
    Contestant(job: "walk", name: "visitor", run: { text in
        var walk = Walk()
        return (try? walk.visit(text.span)) == nil ? 0 : walk.total
    }, digest: { text in
        var walk = DigestingWalk()
        return (try? walk.visit(text.span)) == nil ? nil : walk.digest
    }),
    Contestant(job: "walk", name: "simdjson", simdjson_reference_walk, simdjson_reference_digest).droppingZeroSigns(),
    Contestant(job: "walk", name: "simdjson On-Demand", simdjson_reference_walk_lazily, simdjson_reference_digest_lazily).droppingZeroSigns(),
    Contestant(job: "walk", name: "yyjson", yyjson_reference_walk, yyjson_reference_digest).droppingZeroSigns(),

    // simdjson's first stage, which checks no grammar, is here to see what its tokens cost it.
    Contestant(job: "validate", name: "BytesJSON") { (try? JSONReader.validate($0.span)) == nil ? 0 : 1 },
    Contestant(job: "validate", name: "simdjson's tokens") { simdjson_reference_index($0.pointer, $0.count) },
    Contestant(job: "validate", name: "glaze") { glaze_reference_validate($0.pointer, $0.count) },
    Contestant(job: "validate", name: "sonic-rs") { sonic_reference_validate($0.pointer, $0.count) },
    Contestant(job: "validate", name: "serde_json") { serde_reference_validate($0.pointer, $0.count) },

    // Everything found and checked, into memory that's kept: what a server would do. (yyjson and simdjson convert numbers and strings then, BytesJSON when they're read: "walk".
    // "raw numbers" leaves yyjson's as text, which is the nearest to BytesJSON's work; it still replaces strings' escapes.)
    Contestant(job: "find", name: "BytesJSON, unconverted", run: { (try? sharedReader.read($0.span).isNull) == nil ? 0 : 1 }, digest: readDigest),
    Contestant(job: "find", name: "yyjson, raw numbers", yyjson_reference_document_raw_reused, yyjson_reference_digest_raw),
    Contestant(job: "find", name: "simdjson", simdjson_reference_document_reused, simdjson_reference_digest).droppingZeroSigns(),
    Contestant(job: "find", name: "yyjson", yyjson_reference_document_reused, yyjson_reference_digest).droppingZeroSigns(),

    Contestant(job: "document", name: "BytesJSON, unconverted", run: { text in
        var reader = JSONReader()
        return (try? reader.read(text.span).isNull) == nil ? 0 : 1
    }, digest: readDigest),
    Contestant(job: "document", name: "yyjson, raw numbers", yyjson_reference_document_raw, yyjson_reference_digest_raw),
    Contestant(job: "document", name: "simdjson", simdjson_reference_document, simdjson_reference_digest).droppingZeroSigns(),
    Contestant(job: "document", name: "yyjson", yyjson_reference_document, yyjson_reference_digest).droppingZeroSigns(),
    Contestant(job: "document", name: "sonic-rs", sonic_reference_document, sonic_reference_document_digest).droppingZeroSigns(),

    Contestant(job: "value", name: "BytesJSON", run: { (try? JSONValue(json: $0.span)) == nil ? 0 : 1 }, digest: { text in
        guard let value = try? JSONValue(json: text.span) else { return nil }
        var digest = json_digest()
        digest.add(value)
        return digest
    }),
    Contestant(job: "value", name: "glaze", glaze_reference_value, glaze_reference_value_digest).droppingZeroSigns(),
    Contestant(job: "value", name: "serde_json", serde_reference_value, serde_reference_value_digest).rounding().droppingZeroSigns(),
    Contestant(job: "value", name: "JSONSerialization", run: { text in
        autoreleasepool { (try? JSONSerialization.jsonObject(with: text.data, options: .fragmentsAllowed)) == nil ? 0 : 1 }
    }, digest: { text in
        guard let value = try? JSONSerialization.jsonObject(with: text.data, options: .fragmentsAllowed) else { return nil }
        var digest = json_digest()
        digest.add(value)
        return digest
    }).rounding(),

    // A value of the library's own written, into memory that's kept where it can be. (yyjson's and sonic-rs' are documents, in one piece of memory.)
    Contestant(job: "write", name: "BytesJSON", open: { try JSONValue(json: $0.span) }, write: { value in
        sharedWriter.removeAll()
        sharedWriter.write(value)
        return sharedWriter.byteCount
    }, output: { _, _ in Array(copying: sharedWriter.bytes) }),
    Contestant(job: "write", name: "glaze", open: { glaze_reference_open($0.pointer, $0.count, -1) }, write: { Int(glaze_reference_write($0)) }, output: { bytes(glaze_reference_output(), $1) }).droppingZeroSigns(),
    Contestant(job: "write", name: "yyjson", open: { yyjson_reference_open($0.pointer, $0.count) }, write: { Int(yyjson_reference_write($0)) }, output: { bytes(yyjson_reference_output(), $1) }),
    Contestant(job: "write", name: "sonic-rs", open: { rust_reference_open($0.pointer, $0.count, -2) }, write: { Int(sonic_reference_write($0)) }, output: { bytes(rust_reference_output(), $1) }),
    Contestant(job: "write", name: "serde_json", open: { rust_reference_open($0.pointer, $0.count, -1) }, write: { Int(serde_reference_write($0)) }, output: { bytes(rust_reference_output(), $1) }),
    Contestant(job: "write", name: "JSONSerialization", open: { try JSONSerialization.jsonObject(with: $0.data, options: .fragmentsAllowed) }, write: { value in
        try autoreleasepool { try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .fragmentsAllowed]).count }
    }, output: { value, _ in try [UInt8](JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .fragmentsAllowed])) }),
]

let usual = [
    "twitter", "citm_catalog", "canada", "github_events", "apache_builds", "gsoc-2018", "instruments", "marine_ik", "mesh", "mesh.pretty", "numbers", "random",
    "twitterescaped", "update-center", "semanticscholar-corpus", "small/demo", "message", "varied", "shuffled", "twitter-shuffled",
]

/// What iperf3's server tells its client at the end of a test: BytesJSON's usual message.
let message = """
{"cpu_util_total":12.034517,"cpu_util_user":0.918273,"cpu_util_system":11.116244,"sender_has_retransmits":1,"congestion_used":"cubic",\
"streams":[{"id":1,"bytes":11745624064,"retransmits":12,"jitter":0,"errors":0,"omitted_errors":0,"packets":0,"omitted_packets":0,\
"start_time":0,"end_time":10.000453}]}
"""

/// JSON Lines, with `--job lines`: every line checked whole. The first gets the text in pieces of 64 KB, as from a file or a socket, the others have all of it at once. simdjson
/// makes a document of each line, its numbers and strings converted, by itself and with its second thread, which finds the next batch's tokens.
let lines: [Contestant] = [
    Contestant(job: "lines", name: "BytesJSON, pieces") { text in
        var stream = JSONStream(.lines), offset = 0, count: UInt64 = 0
        do {
            while offset < text.count {
                let end = min(offset + 65536, text.count)
                stream.append(text.span.extracting(offset..<end))
                if end == text.count { stream.finish() }
                while let line = try stream.next() { count += line.kind == .object ? 1 : 0 }
                offset = end
            }
            return count
        } catch {
            return 0
        }
    },
    Contestant(job: "lines", name: "BytesJSON") { text in
        var count: UInt64 = 0
        return (try? JSONLines.forEach(JSONChecked.self, in: text.span) { _ in count += 1 }) == nil ? 0 : count
    },
    Contestant(job: "lines", name: "simdjson") { simdjson_reference_lines($0.pointer, $0.count, false) },
    Contestant(job: "lines", name: "simdjson, 2 threads") { simdjson_reference_lines($0.pointer, $0.count, true) },
    Contestant(job: "lines", name: "BytesJSON, all cores") { text in
        let bytes = kept(text)
        return wait { await UInt64((try? JSONLines.readConcurrently(JSONChecked.self, from: bytes))?.count ?? 0) }
    },
]

if CommandLine.arguments.contains("lines") {
    let twitter = try JSONValue(json: load("twitter").span), statuses = twitter["statuses"]?.array ?? []
    let short = String(repeating: message + "\n", count: 2000)
    let long = String(repeating: statuses.map { String(decoding: $0.json(), as: UTF8.self) + "\n" }.joined(), count: 4)
    try compare(lines, usual: ["messages", "statuses", "50 MB"], others: ["messages": short, "statuses": long, "50 MB": String(repeating: long, count: 50_000_000 / long.utf8.count)], counted: ["lines"], notes: [
        "lines": "one thread but for the last two columns. All check every line; simdjson converts numbers and strings too, BytesJSON doesn't.",
    ])
} else {
    try compare(contestants, usual: usual, others: ["message": message], counted: ["walk"], notes: [
        "walk": "every value found, and every name, string, and number read. All do the same (but On-Demand checks only what it goes past): judge by this one.",
        "validate": "\"simdjson's tokens\" is its first stage, which checks no grammar: a bound, not a rival. sonic-rs and serde_json read values and drop them.",
        "find": "NOT the same work: simdjson and yyjson convert strings and numbers too, BytesJSON only finds and checks them. \"yyjson, raw numbers\" is the nearest to that; it still copies strings.",
        "document": "NOT the same work: simdjson, yyjson, and sonic-rs convert strings and numbers too, BytesJSON only finds and checks them. \"yyjson, raw numbers\" is the nearest to that.",
    ])
}

/// Reads every name, string, and number as they come: what `walk(_:)` does over a document.
struct Walk: JSONVisitor {
    var total: UInt64 = 0

    @inline(always) mutating func visitNull() { total &+= 1 }
    @inline(always) mutating func visit(_: Bool) { total &+= 1 }
    @inline(always) mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) { total &+= scanner.double(number).bitPattern &+ 1 }
    @inline(always) mutating func visit(_ string: JSONStringToken, in _: borrowing JSONScanner) { total &+= UInt64(string.utf8Count) &+ 1 }
    @inline(always) mutating func visitName(_ name: JSONStringToken, in _: borrowing JSONScanner) { total &+= UInt64(name.utf8Count) }
    @inline(always) mutating func beginArray() { total &+= 1 }
    @inline(always) mutating func beginObject() { total &+= 1 }
}

/// The same for the comparison: all that it's given, and not only how long it is.
struct DigestingWalk: JSONVisitor {
    var digest = json_digest()

    mutating func visitNull() { json_digest_other(&digest, 0) }
    mutating func visit(_ value: Bool) { json_digest_other(&digest, value ? 1 : 0) }
    mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) { json_digest_number(&digest, scanner.double(number)) }
    mutating func visit(_ string: JSONStringToken, in scanner: borrowing JSONScanner) { digest.add(scanner.string(string)) }
    mutating func visitName(_ name: JSONStringToken, in scanner: borrowing JSONScanner) { digest.add(scanner.string(name)) }
    mutating func beginArray() { json_digest_other(&digest, 0) }
    mutating func beginObject() { json_digest_other(&digest, 0) }
}
