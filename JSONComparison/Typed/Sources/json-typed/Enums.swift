import Bytes
import BytesJSON
import BytesJSONMacros
import Comparing
import CReferences
import Foundation
import RustReferences

// A feed of events as an array of an enum, in serde's three representations (Rust/src/typed.rs has the same types).

@JSONRecord struct Commit: Codable, Equatable {
    var id: Int, branch: String, author: String, additions: Int, deletions: Int, isSigned: Bool, seconds: Double
}

@JSONRecord(tag: "type") enum FeedEvent: Equatable {
    case commit(Commit), comment(id: Int, author: String, lines: Int), deleted(id: Int), ping
}

@JSONRecord(tag: "type", content: "data") enum FeedMessage: Equatable {
    case commit(Commit), comment(id: Int, author: String, lines: Int), deleted(id: Int), ping
}

@JSONRecord enum FeedItem: Codable, Equatable {
    case commit(id: Int, branch: String, author: String, additions: Int, deletions: Int, isSigned: Bool, seconds: Double)
    case comment(id: Int, author: String, lines: Int), deleted(id: Int), ping
}

enum Feed {
    /// The texts by name: half commits, a quarter comments, in no order.
    static func texts() -> [String: String] {
        var state: UInt64 = 9
        func random(_ limit: UInt64) -> Int {
            // SplitMix64.
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = (state ^ state >> 30) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ value >> 27) &* 0x94D0_49BB_1331_11EB
            return Int((value ^ value >> 31) % limit)
        }
        var events: [FeedEvent] = [], messages: [FeedMessage] = [], items: [FeedItem] = []
        for _ in 0..<5000 {
            let id = random(1_000_000_000), author = ["ada", "grace", "barbara"][random(3)], lines = random(5000)
            switch random(8) {
            case 0..<4:
                let commit = Commit(id: id, branch: ["main", "release/6.4", "fix-parser"][random(3)], author: author, additions: lines, deletions: random(500), isSigned: random(2) == 0, seconds: Double(random(1_000_000)) / 1000)
                events.append(.commit(commit))
                messages.append(.commit(commit))
                items.append(.commit(id: id, branch: commit.branch, author: author, additions: lines, deletions: commit.deletions, isSigned: commit.isSigned, seconds: commit.seconds))
            case 4, 5:
                events.append(.comment(id: id, author: author, lines: lines))
                messages.append(.comment(id: id, author: author, lines: lines))
                items.append(.comment(id: id, author: author, lines: lines))
            case 6:
                events.append(.deleted(id: id))
                messages.append(.deleted(id: id))
                items.append(.deleted(id: id))
            default:
                events.append(.ping)
                messages.append(.ping)
                items.append(.ping)
            }
        }
        // The tag (or the content) last instead.
        func turned(_ text: [UInt8]) -> [UInt8] {
            let values = try! JSONValue(json: text.span.bytes).array!
            return JSONValue.array(values.map { value in
                guard case var .object(object) = value else { return value }
                object.members.append(object.members.removeFirst())
                return .object(object)
            }).json()
        }
        return [
            "tag": events.json(), "tag-last": turned(events.json()), "tag-content": messages.json(), "content-tag": turned(messages.json()), "untagged": items.json(),
        ].mapValues { String(decoding: $0, as: UTF8.self) }
    }

    static func shape(_ name: String) -> Int32 { name == "untagged" ? 2 : name.contains("content") ? 1 : 0 }

    private static func digest(_ feed: Any) -> json_digest {
        var digest = json_digest()
        digest.add(everythingIn: feed)
        return digest
    }

    static var contestants: [Contestant] {
        [
            Contestant(job: "enums", name: "BytesJSON", run: { text in
                switch shape(text.name) {
                case 0: UInt64((try? [FeedEvent](json: text.span))?.count ?? 0)
                case 1: UInt64((try? [FeedMessage](json: text.span))?.count ?? 0)
                default: UInt64((try? [FeedItem](json: text.span))?.count ?? 0)
                }
            }, digest: { text in
                let feed: Any? = switch shape(text.name) {
                case 0: try? [FeedEvent](json: text.span)
                case 1: try? [FeedMessage](json: text.span)
                default: try? [FeedItem](json: text.span)
                }
                return feed.map(digest)
            }),
            // (`Codable` has one shape by itself.)
            Contestant(job: "enums", name: "JSONDecoder", run: { text in
                shape(text.name) == 2 ? autoreleasepool { UInt64((try? JSONDecoder().decode([FeedItem].self, from: text.data))?.count ?? 0) } : 0
            }, digest: { text in (try? JSONDecoder().decode([FeedItem].self, from: text.data)).map(digest) })
                .refusing(["tag", "tag-last", "tag-content", "content-tag"], because: "Codable has no such shape by itself"),
            Contestant(job: "enums", name: "sonic-rs", run: { sonic_reference_enums($0.pointer, $0.count, shape($0.name)) }, digest: { text in
                json_digest { sonic_reference_enums_digest(text.pointer, text.count, shape(text.name), $0) }
            }),
            Contestant(job: "enums", name: "serde_json", run: { serde_reference_enums($0.pointer, $0.count, shape($0.name)) }, digest: { text in
                json_digest { serde_reference_enums_digest(text.pointer, text.count, shape(text.name), $0) }
            }).rounding(),
        ]
    }
}
