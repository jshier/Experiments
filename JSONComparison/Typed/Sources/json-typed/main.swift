import Bytes
import BytesJSON
import BytesJSONAsync
import BytesSerializationJSON
import Comparing
import CReferences
import CxxReferences
import Foundation
import RustReferences
import SerializationJSON
#if DIRECT_JSON
import DirectJSON
#endif

/// A type for each text, and how many of its elements prove that it was read.
protocol Counted: Decodable, JSONDeserializable, JSONReadable, Equatable {
    var count: Int { get }
}

extension Timeline: Counted { var count: Int { statuses.count } }
extension FeatureCollection: Counted { var count: Int { features.count } }
extension Catalog: Counted { var count: Int { performances.count } }

let kinds: [String: Int32] = ["twitter": 0, "canada": 1, "citm_catalog": 2, "twitter-shuffled": 0, "citm_catalog-shuffled": 2]

/// A contestant that decodes each text as its type. Every type is named where it's used: by way of `any Counted.Type`, no generic code could be specialized for it, which no
/// program would do to itself.
func typed(_ name: String, _ twitter: @escaping (borrowing Text) throws -> Timeline, _ canada: @escaping (borrowing Text) throws -> FeatureCollection,
           _ catalog: @escaping (borrowing Text) throws -> Catalog) -> Contestant {
    func each<Result>(_ text: borrowing Text, _ use: (any Counted) -> Result) -> Result? {
        do {
            switch kinds[text.name] {
            case 0: return try use(twitter(text))
            case 1: return try use(canada(text))
            default: return try use(catalog(text))
            }
        } catch {
            fputs("\(text.name): \(error)\n", stderr)
            return nil
        }
    }
    return Contestant(job: "typed", name: name, run: { text in
        do {
            switch kinds[text.name] {
            case 0: return try UInt64(twitter(text).count)
            case 1: return try UInt64(canada(text).count)
            default: return try UInt64(catalog(text).count)
            }
        } catch {
            fputs("\(text.name): \(error)\n", stderr)
            return 0
        }
    }, digest: { text in
        each(text) { value in
            var digest = json_digest()
            digest.add(everythingIn: value)
            return digest
        }
    })
}

/// One of another language.
func reference(_ name: String, _ run: @escaping (UnsafePointer<UInt8>?, Int, Int32) -> UInt64,
               _ digest: @escaping (UnsafePointer<UInt8>?, Int, Int32, UnsafeMutablePointer<json_digest>?) -> UInt64) -> Contestant {
    Contestant(job: "typed", name: name, run: { run($0.pointer, $0.count, kinds[$0.name] ?? 0) }, digest: { text in
        json_digest { digest(text.pointer, text.count, kinds[text.name] ?? 0, $0) }
    })
}

let foundation = JSONDecoder(), decoder = JSONTextDecoder(), deserializer = JSONDeserializer()
var reader = JSONReader()

// All of Swift's against one: what they make of a text has to be the same, or the program ends. (Those of other languages are compared by what they add up to, before each text.)
for name in kinds.keys.sorted() {
    let text = try load(name)
    func check<T: Counted>(_ type: T.Type) throws {
        let reference = try foundation.decode(type, from: text.data)
        let ours = try decoder.decode(type, from: text.span), theirs = try deserializer.deserialize(type, from: text.span)
        let both = try reader.deserialize(type, from: text.span), record = try T(json: text.span)
        for (library, value) in [("BytesJSON records", record), ("BytesJSON", ours), ("swift-serialization", theirs), ("swift-serialization on BytesJSON", both)] where value != reference {
            // (The first line that's different.)
            var lines = ["", ""]
            dump(value, to: &lines[0])
            dump(reference, to: &lines[1])
            let different = zip(lines[0].split(separator: "\n"), lines[1].split(separator: "\n")).first { $0 != $1 }
            fputs("compare: \(name): \(library) and JSONDecoder differ: \(different.map { "\($0.0) | \($0.1)" } ?? "somewhere")\n", stderr)
            exit(1)
        }
    }
    switch name {
    case "twitter", "twitter-shuffled": try check(Timeline.self)
    case "canada": try check(FeatureCollection.self)
    default: try check(Catalog.self)
    }
}

var contestants = [
    typed("BytesJSON", { try Timeline(json: $0.span) }, { try FeatureCollection(json: $0.span) }, { try Catalog(json: $0.span) }),
    typed("BytesJSON macros", { try reader.deserialize(Timeline.self, from: $0.span) }, { try reader.deserialize(FeatureCollection.self, from: $0.span) },
          { try reader.deserialize(Catalog.self, from: $0.span) }),
    typed("BytesJSON Codable", { try decoder.decode(Timeline.self, from: $0.span) }, { try decoder.decode(FeatureCollection.self, from: $0.span) },
          { try decoder.decode(Catalog.self, from: $0.span) }),
    typed("JSONDecoder", { text in try autoreleasepool { try foundation.decode(Timeline.self, from: text.data) } },
          { text in try autoreleasepool { try foundation.decode(FeatureCollection.self, from: text.data) } },
          { text in try autoreleasepool { try foundation.decode(Catalog.self, from: text.data) } }),
    typed("swift-serialization", { try deserializer.deserialize(Timeline.self, from: $0.span) }, { try deserializer.deserialize(FeatureCollection.self, from: $0.span) },
          { try deserializer.deserialize(Catalog.self, from: $0.span) }),
    reference("simdjson On-Demand", simdjson_reference_typed, simdjson_reference_typed_digest),
    reference("glaze", glaze_reference_typed) { glaze_reference_typed_digest($0, $1, $2, false, $3) },
    reference("glaze (checked)", glaze_reference_typed_checked) { glaze_reference_typed_digest($0, $1, $2, true, $3) },
    reference("sonic-rs", sonic_reference_typed, sonic_reference_typed_digest),
    reference("serde_json", serde_reference_typed, serde_reference_typed_digest).rounding(),
]

/// A text's type, to be written.
enum Value {
    case twitter(Timeline), canada(FeatureCollection), catalog(Catalog)

    var encodable: any Encodable {
        switch self {
        case let .twitter(value): value
        case let .canada(value): value
        case let .catalog(value): value
        }
    }
}

/// A text's type written: `open` reads it, once. `output` is what was written last.
func writing(
    _ name: String, _ twitter: @escaping (Timeline) throws -> Int, _ canada: @escaping (FeatureCollection) throws -> Int, _ catalog: @escaping (Catalog) throws -> Int,
    output: @escaping (Value) throws -> [UInt8]
) -> Contestant {
    Contestant(job: "write", name: name, open: { text -> Value in
        switch kinds[text.name] {
        case 0: try .twitter(foundation.decode(Timeline.self, from: text.data))
        case 1: try .canada(foundation.decode(FeatureCollection.self, from: text.data))
        default: try .catalog(foundation.decode(Catalog.self, from: text.data))
        }
    }, write: { value in
        switch value {
        case let .twitter(value): try twitter(value)
        case let .canada(value): try canada(value)
        case let .catalog(value): try catalog(value)
        }
    }, output: { value, _ in try output(value) }, omitsNulls: true)
}

nonisolated(unsafe) var writer = JSONTextWriter()

func write(_ value: borrowing some JSONWritable) -> Int {
    writer.removeAll()
    writer.write(value)
    return writer.byteCount
}

let encoder = JSONEncoder(), serializer = JSONSerializer()
encoder.outputFormatting = .withoutEscapingSlashes

contestants += [
    writing("BytesJSON", { write($0) }, { write($0) }, { write($0) }, output: { _ in Array(copying: writer.bytes) }),
    writing("JSONEncoder", { value in try autoreleasepool { try encoder.encode(value).count } }, { value in try autoreleasepool { try encoder.encode(value).count } },
            { value in try autoreleasepool { try encoder.encode(value).count } }, output: { try [UInt8](encoder.encode($0.encodable)) }),
    writing("swift-serialization", { try serializer.serialize($0) { $0.byteCount } }, { try serializer.serialize($0) { $0.byteCount } }, { try serializer.serialize($0) { $0.byteCount } },
            output: { value in
                switch value {
                case let .twitter(value): try serializer.serialize(value) { Array(copying: $0) }
                case let .canada(value): try serializer.serialize(value) { Array(copying: $0) }
                case let .catalog(value): try serializer.serialize(value) { Array(copying: $0) }
                }
            }),
    Contestant(job: "write", name: "glaze", open: { glaze_reference_open($0.pointer, $0.count, kinds[$0.name] ?? 0) }, write: { Int(glaze_reference_write($0)) }, output: { bytes(glaze_reference_output(), $1) }, omitsNulls: true),
    Contestant(job: "write", name: "sonic-rs", open: { rust_reference_open($0.pointer, $0.count, kinds[$0.name] ?? 0) }, write: { Int(sonic_reference_write($0)) }, output: { bytes(rust_reference_output(), $1) }, omitsNulls: true),
    Contestant(job: "write", name: "serde_json", open: { rust_reference_open($0.pointer, $0.count, kinds[$0.name] ?? 0) }, write: { Int(serde_reference_write($0)) }, output: { bytes(rust_reference_output(), $1) }, omitsNulls: true),
]

#if DIRECT_JSON
let directDecoder = DirectJSONDecoder(), directEncoder = DirectJSONEncoder()
nonisolated(unsafe) var directOutput: [UInt8] = []
func writeDirectly(_ value: some DirectJSONEncodable) throws -> Int {
    try directEncoder.encode(value, into: &directOutput)
    return directOutput.count
}

contestants.append(writing("direct-json", writeDirectly, writeDirectly, writeDirectly, output: { _ in directOutput }))
contestants.insert(typed("direct-json", { try directDecoder.decode(Timeline.self, from: $0.data) }, { try directDecoder.decode(FeatureCollection.self, from: $0.data) },
                         { try directDecoder.decode(Catalog.self, from: $0.data) }), at: 4)
#endif

// 50 MB of statuses: as lines, and as the elements of one array. `lines` and `array` by themselves.
let many: [Contestant] = [
    Contestant(job: "lines", name: "BytesJSON, pieces") { text in
        var stream = JSONStream(.lines), offset = 0, count: UInt64 = 0
        do {
            while offset < text.count {
                let end = min(offset + 65536, text.count)
                stream.append(text.span.extracting(offset..<end))
                if end == text.count { stream.finish() }
                while let status = try stream.next(Status.self) { count += status.id == 0 ? 0 : 1 }
                offset = end
            }
            return count
        } catch { return 0 }
    },
    Contestant(job: "lines", name: "BytesJSON") { UInt64((try? JSONLines.read(Status.self, from: $0.span))?.count ?? 0) },
    Contestant(job: "lines", name: "BytesJSON, all cores") { text in
        let bytes = kept(text)
        return wait { await UInt64((try? JSONLines.readConcurrently(Status.self, from: bytes))?.count ?? 0) }
    },
    Contestant(job: "array", name: "BytesJSON") { UInt64((try? [Status](json: $0.span))?.count ?? 0) },
    Contestant(job: "array", name: "BytesJSON, all cores") { text in
        let bytes = kept(text)
        return wait { await UInt64((try? [Status](concurrentlyReading: bytes))?.count ?? 0) }
    },
]

if CommandLine.arguments.contains("lines") || CommandLine.arguments.contains("array") {
    let statuses = try JSONValue(json: load("twitter").span)["statuses"]?.array ?? [], isLines = CommandLine.arguments.contains("lines")
    let once = statuses.map { String(decoding: $0.json(), as: UTF8.self) }.joined(separator: isLines ? "\n" : ","), count = 50_000_000 / once.utf8.count
    let all = [String](repeating: once, count: count).joined(separator: isLines ? "\n" : ",")
    try compare(many, usual: ["50 MB"], others: ["50 MB": isLines ? all : "[" + all + "]"], counted: ["lines", "array"])
} else if CommandLine.arguments.contains("enums") {
    // Enums whose cases have values, by themselves.
    try compare(Feed.contestants, usual: ["tag", "tag-last", "tag-content", "content-tag", "untagged"], others: Feed.texts(), counted: ["enums"])
} else {
    try compare(contestants, usual: ["twitter", "citm_catalog", "canada", "twitter-shuffled", "citm_catalog-shuffled"], counted: ["typed"], notes: [
        "write": "speeds are by the bytes that BytesJSON writes. Whoever writes more than that for the same value, as swift-serialization does with null for nil, is named on standard error with how much.",
        "typed": "simdjson On-Demand and glaze leave what the type doesn't have mostly unchecked, and glaze UTF-8 too; \"glaze (checked)\" and all the others check it.",
    ])
}
