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

let contestants: [Contestant] = [
    // simdjson's first stage, which checks no grammar, is here to see what its tokens cost it.
    Contestant(job: "validate", name: "BytesJSON") { (try? JSONReader.validate($0.span)) == nil ? 0 : 1 },
    Contestant(job: "validate", name: "simdjson's tokens") { simdjson_reference_index($0.pointer, $0.count) },
    Contestant(job: "validate", name: "glaze") { glaze_reference_validate($0.pointer, $0.count) },
    Contestant(job: "validate", name: "sonic-rs") { sonic_reference_validate($0.pointer, $0.count) },
    Contestant(job: "validate", name: "serde_json") { serde_reference_validate($0.pointer, $0.count) },

    // Everything found and checked, into memory that's kept: what a server would do. (yyjson and simdjson convert numbers and strings then, BytesJSON when they're read: "walk".)
    Contestant(job: "find", name: "BytesJSON") { (try? sharedReader.read($0.span).isNull) == nil ? 0 : 1 },
    Contestant(job: "find", name: "simdjson") { simdjson_reference_document_reused($0.pointer, $0.count) },
    Contestant(job: "find", name: "yyjson") { yyjson_reference_document_reused($0.pointer, $0.count) },

    // The same, and then every name, string, and number is read. (On-Demand checks only what it goes past.)
    Contestant(job: "walk", name: "BytesJSON") { text in
        guard let root = try? sharedReader.read(text.span) else { return 0 }
        return walk(root)
    },
    Contestant(job: "walk", name: "visitor") { text in
        var walk = Walk()
        return (try? walk.visit(text.span)) == nil ? 0 : walk.total
    },
    Contestant(job: "walk", name: "simdjson") { simdjson_reference_walk($0.pointer, $0.count) },
    Contestant(job: "walk", name: "simdjson On-Demand") { simdjson_reference_walk_lazily($0.pointer, $0.count) },
    Contestant(job: "walk", name: "yyjson") { yyjson_reference_walk($0.pointer, $0.count) },

    Contestant(job: "document", name: "BytesJSON") { text in
        var reader = JSONReader()
        return (try? reader.read(text.span).isNull) == nil ? 0 : 1
    },
    Contestant(job: "document", name: "simdjson") { simdjson_reference_document($0.pointer, $0.count) },
    Contestant(job: "document", name: "yyjson") { yyjson_reference_document($0.pointer, $0.count) },
    Contestant(job: "document", name: "sonic-rs") { sonic_reference_document($0.pointer, $0.count) },

    Contestant(job: "value", name: "BytesJSON") { (try? JSONValue(json: $0.span)) == nil ? 0 : 1 },
    Contestant(job: "value", name: "glaze") { glaze_reference_value($0.pointer, $0.count) },
    Contestant(job: "value", name: "serde_json") { serde_reference_value($0.pointer, $0.count) },
    Contestant(job: "value", name: "JSONSerialization") { text in
        autoreleasepool { (try? JSONSerialization.jsonObject(with: text.data, options: .fragmentsAllowed)) == nil ? 0 : 1 }
    },

    // A value of the library's own written, into memory that's kept where it can be. (yyjson's and sonic-rs' are documents, in one piece of memory.)
    Contestant(job: "write", name: "BytesJSON", open: { try JSONValue(json: $0.span) }, write: { value in
        sharedWriter.removeAll()
        sharedWriter.write(value)
        return sharedWriter.byteCount
    }),
    Contestant(job: "write", name: "glaze", open: { glaze_reference_open($0.pointer, $0.count, -1) }, write: { Int(glaze_reference_write($0)) }),
    Contestant(job: "write", name: "yyjson", open: { yyjson_reference_open($0.pointer, $0.count) }, write: { Int(yyjson_reference_write($0)) }),
    Contestant(job: "write", name: "sonic-rs", open: { rust_reference_open($0.pointer, $0.count, -2) }, write: { Int(sonic_reference_write($0)) }),
    Contestant(job: "write", name: "serde_json", open: { rust_reference_open($0.pointer, $0.count, -1) }, write: { Int(serde_reference_write($0)) }),
    Contestant(job: "write", name: "JSONSerialization", open: { try JSONSerialization.jsonObject(with: $0.data, options: .fragmentsAllowed) }, write: { value in
        try autoreleasepool { try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .fragmentsAllowed]).count }
    }),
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

/// JSON Lines, with `--job lines`: simdjson has all of the text at once and a thread beside this one, BytesJSON gets it in pieces of 64 KB, as from a file or a socket.
let lines: [Contestant] = [
    Contestant(job: "lines", name: "BytesJSON") { text in
        var stream = JSONStream(.lines), offset = 0, count: UInt64 = 0
        do {
            while offset < text.count {
                let end = min(offset + 65536, text.count)
                stream.append(text.span.extracting(offset..<end))
                while let line = try stream.next() { count += line.kind == .object ? 1 : 0 }
                offset = end
            }
            return count
        } catch {
            return 0
        }
    },
    Contestant(job: "lines", name: "BytesJSON, whole") { text in
        var count: UInt64 = 0
        return (try? JSONLines.forEach(JSONChecked.self, in: text.span) { _ in count += 1 }) == nil ? 0 : count
    },
    Contestant(job: "lines", name: "BytesJSON, all cores") { text in
        let bytes = kept(text)
        return wait { await UInt64((try? JSONLines.readConcurrently(JSONChecked.self, from: bytes))?.count ?? 0) }
    },
    Contestant(job: "lines", name: "simdjson") { simdjson_reference_lines($0.pointer, $0.count) },
]

if CommandLine.arguments.contains("lines") {
    let twitter = try JSONValue(json: load("twitter").span), statuses = twitter["statuses"]?.array ?? []
    let short = String(repeating: message + "\n", count: 2000)
    let long = String(repeating: statuses.map { String(decoding: $0.json(), as: UTF8.self) + "\n" }.joined(), count: 4)
    try compare(lines, usual: ["messages", "statuses", "50 MB"], others: ["messages": short, "statuses": long, "50 MB": String(repeating: long, count: 50_000_000 / long.utf8.count)])
} else {
    try compare(contestants, usual: usual, others: ["message": message])
}

/// Reads every name, string, and number as they come: what `walk(_:)` does over a document.
struct Walk: JSONVisitor {
    var total: UInt64 = 0

    @inline(always) mutating func visitNull() { total &+= 1 }
    @inline(always) mutating func visit(_: Bool) { total &+= 1 }
    @inline(always) mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) { total &+= scanner.double(number).bitPattern }
    @inline(always) mutating func visit(_ string: JSONStringToken, in _: borrowing JSONScanner) { total &+= UInt64(string.utf8Count) }
    @inline(always) mutating func visitName(_ name: JSONStringToken, in _: borrowing JSONScanner) { total &+= UInt64(name.utf8Count) }
    @inline(always) mutating func beginArray() { total &+= 1 }
    @inline(always) mutating func beginObject() { total &+= 1 }
}
