import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Streams for StuffIt's method 3, written here: a Huffman tree of the data's bytes stored depth first (1 and a byte
/// for a leaf, 0 for a branch), then the codes, most significant bit first.
enum StuffItHuffmanWriter {
    indirect enum Tree {
        case leaf(UInt8)
        case branch(Tree, Tree)
    }

    /// A Huffman tree of `data`'s bytes (a single leaf if it has one byte value).
    static func tree(_ data: [UInt8]) -> Tree {
        var counts = [Int](repeating: 0, count: 256)
        for byte in data { counts[Int(byte)] += 1 }
        var nodes: [(Int, Tree)] = counts.indices.filter { counts[$0] > 0 }.map { (counts[$0], .leaf(UInt8($0))) }
        while nodes.count > 1 {
            nodes.sort { $0.0 > $1.0 }
            let a = nodes.removeLast(), b = nodes.removeLast()
            nodes.append((a.0 + b.0, .branch(a.1, b.1)))
        }
        return nodes.first?.1 ?? .leaf(0)
    }

    static func stream(_ data: [UInt8], tree: Tree? = nil) -> [UInt8] {
        let tree = tree ?? self.tree(data)
        var bits: [Bool] = []
        var codes = [[Bool]](repeating: [], count: 256)
        func store(_ tree: Tree, _ path: [Bool]) {
            switch tree {
            case let .leaf(byte):
                bits.append(true)
                for index in stride(from: 7, through: 0, by: -1) { bits.append(byte >> UInt8(index) & 1 == 1) }
                codes[Int(byte)] = path
            case let .branch(zero, one):
                bits.append(false)
                store(zero, path + [false])
                store(one, path + [true])
            }
        }
        store(tree, [])
        for byte in data { bits += codes[Int(byte)] }
        var out = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (index, bit) in bits.enumerated() where bit { out[index / 8] |= 0x80 >> UInt8(index % 8) }
        return out
    }
}

@Suite struct StuffItHuffmanDecoderTests {
    /// Skewed bytes (seed 0x5113_0003): long and short codes.
    static let data: [UInt8] = {
        var rng = SplitMix64(seed: 0x5113_0003)
        return (0..<40000).map { _ in UInt8(truncatingIfNeeded: (rng.next() % 64).trailingZeroBitCount &* 31 &+ Int(rng.next() % 3)) }
    }()

    static let stream = StuffItHuffmanWriter.stream(data)

    static func decode(_ stream: [UInt8], size: Int, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true) throws(BytesError) -> [UInt8] {
        var decoder = StuffItHuffmanDecoder()
        decoder.reset(decodedSize: size)
        return try stuffItClassicDecode(stream, chunk: chunk, room: room, finishes: finishes, with: &decoder)
    }

    @Test func wholeAndChunked() throws {
        for (chunk, room) in [(Int.max, 1 << 16), (1, 7), (7, 1000), (1000, 1)] {
            #expect(try Self.decode(Self.stream, size: Self.data.count, chunk: chunk, room: room) == Self.data)
            #expect(try Self.decode(Self.stream, size: Self.data.count, chunk: chunk, room: room, finishes: false) == Self.data)
        }
    }

    /// Every byte value, so codes up to 255 bits: a tree as deep as it gets (a leaf per level).
    @Test func deepestTree() throws {
        var tree = StuffItHuffmanWriter.Tree.leaf(255)
        for byte in stride(from: 254, through: 0, by: -1) { tree = .branch(.leaf(UInt8(byte)), tree) }
        let data = (0..<2000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let stream = StuffItHuffmanWriter.stream(data, tree: tree)
        #expect(try Self.decode(stream, size: data.count) == data)
        #expect(try Self.decode(stream, size: data.count, chunk: 1, room: 3) == data)
    }

    /// One byte value: a tree of one leaf, codes of no bits.
    @Test func singleLeaf() throws {
        let data = [UInt8](repeating: 0x2A, count: 5000)
        let stream = StuffItHuffmanWriter.stream(data)
        #expect(stream.count == 2)
        #expect(try Self.decode(stream, size: data.count, room: 999) == data)
        #expect(try Self.decode([], size: 0) == [])
    }

    @Test func truncated() {
        for cut in stride(from: 0, to: Self.stream.count - 1, by: 97) + [Self.stream.count - 1] {
            #expect(throws: BytesError.insufficientData) { _ = try Self.decode(Array(Self.stream[..<cut]), size: Self.data.count) }
            #expect(throws: BytesError.insufficientData) {
                _ = try Self.decode(Array(Self.stream[..<cut]), size: Self.data.count, chunk: 13, finishes: false)
            }
        }
    }

    /// A tree of more than 4,095 nodes (all branches), and a tree cut short.
    @Test func malformed() {
        #expect(throws: BytesError.invalidValue) { _ = try Self.decode([UInt8](repeating: 0, count: 600), size: 10) }
        #expect(throws: BytesError.insufficientData) { _ = try Self.decode([0x00, 0x00], size: 10) }
    }

    @Test(.timeLimit(.minutes(1))) func randomInput() {
        var decoder = StuffItHuffmanDecoder()
        stuffItCheckRandomStreams(seed: 0x5113_0103, with: &decoder) { $0.reset(decodedSize: $1) }
    }

    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffItClassicCorpus.forks(method: 3, in: ["funet-mac-cdev/deskpict.sit", "funet-mac-cdev/setnode.sit"])
        #expect(!forks.isEmpty)
        var decoder = StuffItHuffmanDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder) { $0.reset(decodedSize: $1.size) }
        StuffItClassicCorpus.check(forks.filter { $0.fork.size < 20000 }, chunk: 1, room: 7, finishes: false, with: &decoder) {
            $0.reset(decodedSize: $1.size)
        }
    }
}

@Suite(.bulk) struct StuffItHuffmanBulkTests {
    /// Every method-3 fork of every classic archive in the set, plain or in MacBinary, whole and in odd pieces.
    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try StuffItClassicCorpus.forks(method: 3)
        #expect(forks.count >= 10)
        var decoder = StuffItHuffmanDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder) { $0.reset(decodedSize: $1.size) }
        StuffItClassicCorpus.check(forks, chunk: 997, room: 4093, finishes: false, with: &decoder) { $0.reset(decodedSize: $1.size) }
    }
}
