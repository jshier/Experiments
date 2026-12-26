import Bytes
import BytesJSON
import BytesSerializationJSON
import Comparing
import CxxReferences
import Foundation
import RustReferences
import SerializationJSON
#if DIRECT_JSON
import DirectJSON
#endif

/// A type for each text, and how many of its elements prove that it was read.
protocol Counted: Decodable, JSONDeserializable, Equatable {
    var count: Int { get }
}

extension Timeline: Counted { var count: Int { statuses.count } }
extension FeatureCollection: Counted { var count: Int { features.count } }
extension Catalog: Counted { var count: Int { performances.count } }

let kinds: [String: Int32] = ["twitter": 0, "canada": 1, "citm_catalog": 2]

/// A contestant that decodes each text as its type. Every type is named where it's used: by way of `any Counted.Type`, no generic code could be specialized for it, which no
/// program would do to itself.
func typed(_ name: String, _ twitter: @escaping (borrowing Text) throws -> Timeline, _ canada: @escaping (borrowing Text) throws -> FeatureCollection,
           _ catalog: @escaping (borrowing Text) throws -> Catalog) -> Contestant {
    Contestant(job: "typed", name: name) { text in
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
    }
}

let foundation = JSONDecoder(), decoder = JSONTextDecoder(), deserializer = JSONDeserializer()
var reader = JSONReader()

// All against one: what they make of a text has to be the same.
for name in kinds.keys.sorted() {
    let text = try load(name)
    func check<T: Counted>(_ type: T.Type) throws {
        let reference = try foundation.decode(type, from: text.data)
        let ours = try decoder.decode(type, from: text.span), theirs = try deserializer.deserialize(type, from: text.span)
        let both = try reader.deserialize(type, from: text.span)
        for (library, value) in [("BytesJSON", ours), ("swift-serialization", theirs), ("swift-serialization on BytesJSON", both)] where value != reference {
            // (The first line that's different.)
            var lines = ["", ""]
            dump(value, to: &lines[0])
            dump(reference, to: &lines[1])
            let different = zip(lines[0].split(separator: "\n"), lines[1].split(separator: "\n")).first { $0 != $1 }
            print("\(name): \(library) and JSONDecoder differ: \(different.map { "\($0.0) | \($0.1)" } ?? "somewhere")")
        }
    }
    switch name {
    case "twitter": try check(Timeline.self)
    case "canada": try check(FeatureCollection.self)
    default: try check(Catalog.self)
    }
}

var contestants = [
    typed("BytesJSON macros", { try reader.deserialize(Timeline.self, from: $0.span) }, { try reader.deserialize(FeatureCollection.self, from: $0.span) },
          { try reader.deserialize(Catalog.self, from: $0.span) }),
    typed("BytesJSON Codable", { try decoder.decode(Timeline.self, from: $0.span) }, { try decoder.decode(FeatureCollection.self, from: $0.span) },
          { try decoder.decode(Catalog.self, from: $0.span) }),
    typed("JSONDecoder", { text in try autoreleasepool { try foundation.decode(Timeline.self, from: text.data) } },
          { text in try autoreleasepool { try foundation.decode(FeatureCollection.self, from: text.data) } },
          { text in try autoreleasepool { try foundation.decode(Catalog.self, from: text.data) } }),
    typed("swift-serialization", { try deserializer.deserialize(Timeline.self, from: $0.span) }, { try deserializer.deserialize(FeatureCollection.self, from: $0.span) },
          { try deserializer.deserialize(Catalog.self, from: $0.span) }),
    Contestant(job: "typed", name: "glaze") { glaze_reference_typed($0.pointer, $0.count, kinds[$0.name] ?? 0) },
    Contestant(job: "typed", name: "sonic-rs") { sonic_reference_typed($0.pointer, $0.count, kinds[$0.name] ?? 0) },
    Contestant(job: "typed", name: "serde_json") { serde_reference_typed($0.pointer, $0.count, kinds[$0.name] ?? 0) },
]

#if DIRECT_JSON
let directDecoder = DirectJSONDecoder()
contestants.insert(typed("direct-json", { try directDecoder.decode(Timeline.self, from: $0.data) }, { try directDecoder.decode(FeatureCollection.self, from: $0.data) },
                         { try directDecoder.decode(Catalog.self, from: $0.data) }), at: 4)
#endif

try compare(contestants, usual: ["twitter", "citm_catalog", "canada"])
