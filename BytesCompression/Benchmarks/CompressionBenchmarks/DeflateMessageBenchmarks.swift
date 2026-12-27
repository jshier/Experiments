import Benchmark
import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport

// Messages as WebSocket's permessage-deflate has them (RFC 7692): JSON-like ones of 16 B to 1 MB, with the history kept
// between them ("history") and each alone ("alone"), at level 1, against zlib as WebSocket libraries use it: one stream a
// direction, Z_SYNC_FLUSH after each message, deflateReset where each stands alone. Decoders read what zlib writes at
// level 6. Per iteration: every message (the count is in the name).
//
// zlib-ng, zlib-rs, and libdeflate are in RESULTS.md, from the same messages.

enum MessageInputs {
    static let shapes: [(size: Int, count: Int)] = [(16, 2000), (64, 2000), (125, 2000), (1 << 10, 500), (16 << 10, 40), (1 << 20, 1)]

    static func label(_ size: Int) -> String {
        size < 1 << 10 ? "\(size) B" : size < 1 << 20 ? "\(size >> 10) KB" : "\(size >> 20) MB"
    }

    /// `count` messages of `size` bytes: records with varying numbers, names, and words, cut to size.
    static func json(size: Int, count: Int) -> [[UInt8]] {
        var generator = SplitMix64(seed: 7 &+ UInt64(size))
        func below(_ bound: Int) -> Int { Int(generator.next() % UInt64(bound)) }
        let names = ["alice", "bob", "carol", "dave", "erin", "frank", "grace", "heidi", "ivan", "judy"]
        let words = [
            "the", "market", "opened", "higher", "today", "after", "results", "from", "several", "companies", "were", "better",
            "than", "expected", "and", "analysts", "said", "prices", "could", "rise", "again", "next", "week", "if", "rates", "stay", "low",
        ]
        let symbols = ["AAPL", "MSFT", "GOOG", "AMZN", "TSLA", "NVDA", "META", "NFLX"]
        return (0..<count).map { _ in
            var text = ""
            while text.utf8.count < size {
                switch below(3) {
                case 0:
                    text += "{\"type\":\"trade\",\"symbol\":\"\(symbols[below(8)])\",\"price\":\(100 + below(900)).\(10 + below(90)),"
                    text += "\"size\":\(below(5000)),\"id\":\(below(100_000_000))}"
                case 1:
                    text += "{\"type\":\"message\",\"user\":\"\(names[below(10)])\",\"text\":\""
                    text += (0..<(3 + below(10))).map { _ in words[below(words.count)] }.joined(separator: " ")
                    text += "\",\"ts\":17\(10_000_000 + below(80_000_000))}"
                default:
                    text += "{\"type\":\"presence\",\"user\":\"\(names[below(10)])\",\"online\":\(below(2) == 0),\"seen\":\(below(1_000_000))}"
                }
            }
            return Array(text.utf8.prefix(size))
        }
    }
}

/// zlib's two streams of a connection.
final class ZlibConnection {
    private var deflater = z_stream()
    private var inflater = z_stream()
    private let keepsHistory: Bool

    init(level: Int32, keepsHistory: Bool) {
        self.keepsHistory = keepsHistory
        let size = Int32(MemoryLayout<z_stream>.size)
        precondition(deflateInit2_(&deflater, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, size) == Z_OK)
        precondition(inflateInit2_(&inflater, -15, ZLIB_VERSION, size) == Z_OK)
    }

    deinit {
        deflateEnd(&deflater)
        inflateEnd(&inflater)
    }

    /// The size less the four bytes that aren't sent.
    func compress(_ message: [UInt8], into output: inout [UInt8]) -> Int {
        let count = message.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                deflater.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                deflater.avail_in = UInt32(input.count)
                deflater.next_out = output.baseAddress
                deflater.avail_out = UInt32(output.count)
                precondition(deflate(&deflater, Z_SYNC_FLUSH) == Z_OK && deflater.avail_out > 0)
                return output.count - Int(deflater.avail_out)
            }
        }
        if !keepsHistory { deflateReset(&deflater) }
        return count - 4
    }

    /// `message` ends with the four bytes that aren't sent.
    func decompress(_ message: [UInt8], into output: inout [UInt8]) -> Int {
        let count = message.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                inflater.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                inflater.avail_in = UInt32(input.count)
                inflater.next_out = output.baseAddress
                inflater.avail_out = UInt32(output.count)
                precondition(inflate(&inflater, Z_SYNC_FLUSH) == Z_OK && inflater.avail_in == 0)
                return output.count - Int(inflater.avail_out)
            }
        }
        if !keepsHistory { inflateReset(&inflater) }
        return count
    }
}

/// Messages, what zlib's level 6 makes of them, and both libraries' ends of a connection.
final class MessageFixture {
    let messages: [[UInt8]]
    let byteCount: Int
    /// Without and with the four bytes that aren't sent.
    private(set) var compressed: [[UInt8]] = []
    private var compressedForZlib: [[UInt8]] = []
    private var encoder: DeflateMessageEncoder
    private var decoder: DeflateMessageDecoder
    private let zlib: ZlibConnection
    private var output: [UInt8]
    private let room: UnsafeMutableRawBufferPointer

    init(size: Int, count: Int, keepsHistory: Bool, level: Int = 1) {
        messages = MessageInputs.json(size: size, count: count)
        byteCount = size * count
        encoder = DeflateMessageEncoder(level: level, keepsHistory: keepsHistory)
        decoder = DeflateMessageDecoder(keepsHistory: keepsHistory)
        zlib = ZlibConnection(level: Int32(level), keepsHistory: keepsHistory)
        output = [UInt8](repeating: 0, count: DeflateMessageEncoder.maximumCompressedByteCount(forByteCount: size) + 300)
        room = .allocate(byteCount: output.count, alignment: 64)
        let sender = ZlibConnection(level: 6, keepsHistory: keepsHistory)
        for message in messages {
            let count = sender.compress(message, into: &output)
            compressed.append(Array(output[..<count]))
            compressedForZlib.append(Array(output[..<count]) + [0, 0, 0xFF, 0xFF])
        }
    }

    deinit { room.deallocate() }

    @inline(never)
    private func encode(_ message: borrowing [UInt8]) -> Int {
        var span = OutputRawSpan(buffer: room, initializedCount: 0)
        // The room is the bound's.
        try! encoder.compress(message.span.bytes, into: &span)
        return span.byteCount
    }

    @inline(never)
    private func decode(_ message: borrowing [UInt8]) -> Int {
        var span = OutputRawSpan(buffer: room, initializedCount: 0)
        let progress = try! decoder.decompress(message.span.bytes, into: &span)
        precondition(progress.status == .finished)
        return span.byteCount
    }

    /// Whether zlib reads back what a new encoder writes for each message.
    func roundTrips() -> Bool {
        encoder.reset()
        let receiver = ZlibConnection(level: 1, keepsHistory: encoder.keepsHistory)
        return messages.allSatisfy { message in
            let count = encode(message)
            let read = receiver.decompress(Array(room[..<count]) + [0, 0, 0xFF, 0xFF], into: &output)
            return Array(output[..<read]) == message
        }
    }

    /// All messages' compressed size.
    func encode() -> Int {
        var total = 0
        for message in messages {
            total &+= encode(message)
        }
        return total
    }

    func decode() -> Int {
        var total = 0
        for message in compressed {
            total &+= decode(message)
        }
        return total
    }

    func encodeWithZlib() -> Int {
        var total = 0
        for message in messages {
            total &+= zlib.compress(message, into: &output)
        }
        return total
    }

    func decodeWithZlib() -> Int {
        var total = 0
        for message in compressedForZlib {
            total &+= zlib.decompress(message, into: &output)
        }
        return total
    }
}

func registerDeflateMessageBenchmarks() {
    for keepsHistory in [true, false] {
        for (size, count) in MessageInputs.shapes {
            let fixture = Lazy { MessageFixture(size: size, count: count, keepsHistory: keepsHistory) }
            let name = "Message \(MessageInputs.label(size)) x\(count), \(keepsHistory ? "history" : "alone")"
            let configuration = Fixtures.configuration(forByteCount: size)
            register("\(name), encode 1 (Bytes)", configuration: configuration, fixture, check: { f, _ in f.roundTrips() }) { $0.encode() }
            register("\(name), encode 1 (zlib)", configuration: configuration, fixture) { $0.encodeWithZlib() }
            register("\(name), decode (Bytes)", configuration: configuration, fixture, check: { $0.byteCount == $1 }) { $0.decode() }
            register("\(name), decode (zlib)", configuration: configuration, fixture, check: { $0.byteCount == $1 }) { $0.decodeWithZlib() }
        }
    }
}

/// The zero-malloc gates: once a connection's memory is there, no message allocates, whatever its size and block types.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:Message.*'
func registerDeflateMessageAllocationBenchmarks() {
    for keepsHistory in [true, false] {
        for (size, count) in [(64, 500), (1 << 10, 100), (100 << 10, 2)] {
            for level in [1, 3] {
                let fixture = Lazy { MessageFixture(size: size, count: count, keepsHistory: keepsHistory, level: level) }
                register(
                    "Allocations:Message_\(size)_\(keepsHistory ? "history" : "alone")_L\(level)", configuration: Fixtures.allocationConfiguration,
                    fixture, check: { $0.roundTrips() && $1 == $0.byteCount }
                ) { f in
                    _ = f.encode()
                    return f.decode()
                }
            }
        }
    }
}
