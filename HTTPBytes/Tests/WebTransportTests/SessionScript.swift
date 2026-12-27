import Bytes
import BytesTesting
import BytesTestSupport
import HTTP3
import Testing
import WebTransport

/// Two ends that keep to a session's limits, at random: the server's side counts for itself, from what's on the wire, and finds nothing over a limit, and in the end
/// every limit opened again.
struct SessionScript {
    private struct Stream {
        let id: UInt64
        /// Without the header: what this end wrote, how much of it was sent, and what the server wrote, and how much was read here.
        var written = 0, transmitted = 0, serverWritten = 0, read = 0
        var isSending: Bool, isServerSending: Bool
    }

    private var random: SplitMix64
    private let window: UInt64 = 1_000
    private var streams: [Stream] = []
    /// What the server allows: bytes, streams both ways, streams one way; and what it has seen of them. (Of what was reset: only what was sent.)
    private var allowed: [UInt64] = [50, 1, 2]
    private var seen: [UInt64] = [0, 0, 0]
    /// What it may do itself, by the capsules it got, and what it did.
    private var limits: [UInt64] = [1_000, 2, 4]
    private var used: [UInt64] = [0, 0, 0]

    static func run(seed: UInt64) throws {
        var script = Self(random: SplitMix64(seed: seed))
        try script.run()
    }

    private init(random: SplitMix64) { self.random = random }

    private mutating func run() throws {
        var harness = try SessionTests.established(SessionTests.limited(), settings: Server.limits(allowed[0], allowed[1], allowed[2]))
        harness.room = Int.random(in: 1...40, using: &random)
        for _ in 0..<600 {
            try step(&harness)
            if harness.hasFailed {
                Issue.record("\(harness.log.suffix(3))")
                return
            }
        }
        for index in streams.indices { try finish(index, &harness) }
        flush(&harness)
        #expect(limits[0] - used[0] > window / 2 && limits[1] - used[1] > 1 && limits[2] - used[2] > 2, "\(limits) \(used)")
        // As much as the server allowed, less what it saw, can still be sent.
        let writable = harness.session.writableByteCount(1 << 40)
        #expect(writable == Int(allowed[0] - seen[0]))
    }

    private mutating func step(_ harness: inout Harness) throws {
        switch Int.random(in: 0..<14, using: &random) {
        case 0:
            let kind = Int.random(in: 1...2, using: &random)
            let mayOpen = harness.session.mayOpenStream(bidirectional: kind == 1)
            #expect(mayOpen == (seen[kind] < allowed[kind]))
            guard mayOpen else { return }
            seen[kind] += 1
            let id = kind == 1 ? 4 * seen[1] : 10 + 4 * seen[2], header = harness.openStream(id)
            #expect(header == [0x40, kind == 1 ? 0x41 : 0x54, 0])
            streams.append(Stream(id: id, isSending: true, isServerSending: kind == 1))
        case 1:
            let kind = Int.random(in: 1...2, using: &random)
            guard used[kind] < limits[kind] else { return }
            used[kind] += 1
            let id = kind == 1 ? 4 * used[1] - 3 : 11 + 4 * used[2]
            harness.openPeerStream(id, cut: Int.random(in: 1...3, using: &random))
            streams.append(Stream(id: id, isSending: kind == 1, isServerSending: true))
        case 2:
            let kind = Int.random(in: 0...2, using: &random)
            allowed[kind] += UInt64.random(in: 1...(kind == 0 ? 400 : 2), using: &random)
            harness.receive(Server.data(Server.limit([Server.maxData, Server.maxBidirectional, Server.maxUnidirectional][kind], allowed[kind])), cut: Int.random(in: 1...9, using: &random))
        // (It flushed: what was sent is read later.)
        case 3: flush(&harness)
        case 4: if let index = streams.indices.randomElement(using: &random) { try finish(index, &harness) }
        case 5..<9:
            guard let index = streams.indices.filter({ streams[$0].isSending }).randomElement(using: &random) else { return }
            let id = streams[index].id, wanted = Int.random(in: 1...300, using: &random), count = harness.session.writableByteCount(wanted)
            #expect(count <= wanted)
            // QUIC takes some.
            let taken = Int.random(in: 0...count, using: &random)
            harness.session.didWrite(taken, on: &harness.streams[id]!)
            streams[index].written += taken
            let sent = Int.random(in: 0...streams[index].written - streams[index].transmitted, using: &random)
            streams[index].transmitted += sent
            seen[0] += UInt64(sent)
            #expect(seen[0] <= allowed[0])
        default:
            guard let index = streams.indices.filter({ streams[$0].isServerSending }).randomElement(using: &random) else { return }
            let count = Int.random(in: 0...min(300, Int(limits[0] - used[0])), using: &random)
            used[0] += UInt64(count)
            streams[index].serverWritten += count
            let read = Int.random(in: 0...streams[index].serverWritten - streams[index].read, using: &random)
            streams[index].read += read
            try harness.session.didRead(read, on: &harness.streams[streams[index].id]!)
        }
    }

    /// Ends both halves, each by its end or a reset.
    private mutating func finish(_ index: Int, _ harness: inout Harness) throws {
        let stream = streams[index], header = 3
        if stream.isServerSending {
            streams[index].isServerSending = false
            if Bool.random(using: &random) {
                try harness.session.didReceiveReset(&harness.streams[stream.id]!, finalSize: UInt64(stream.serverWritten + (stream.id & 1 == 1 ? header : 0)))
            } else {
                try harness.session.didRead(stream.serverWritten - stream.read, on: &harness.streams[stream.id]!)
                harness.session.didFinishReceiving(&harness.streams[stream.id]!)
            }
        }
        if stream.isSending {
            streams[index].isSending = false
            if Bool.random(using: &random) {
                harness.session.didResetSending(&harness.streams[stream.id]!, finalSize: UInt64(stream.transmitted + (stream.id & 1 == 0 ? header : 0)))
            } else {
                harness.session.didFinishSending(&harness.streams[stream.id]!)
                seen[0] += UInt64(stream.written - stream.transmitted)
                #expect(seen[0] <= allowed[0])
            }
        }
    }

    private mutating func flush(_ harness: inout Harness) {
        harness.flush()
        for line in harness.takeSent() {
            let words = line.split(separator: " "), value = UInt64(words.last!) ?? 0
            switch words.dropLast().joined(separator: " ") {
            case "max data": raise(0, value)
            case "max bidi": raise(1, value)
            case "max uni": raise(2, value)
            // As it was when it was said: no more than what's allowed.
            case "data blocked": #expect(value <= allowed[0])
            case "bidi blocked": #expect(value <= allowed[1])
            case "uni blocked": #expect(value <= allowed[2])
            default: Issue.record("\(line)")
            }
        }
    }

    private mutating func raise(_ kind: Int, _ value: UInt64) {
        #expect(value > limits[kind], "a limit that doesn't grow")
        limits[kind] = value
    }

    // MARK: - Hostile

    /// Capsules of every kind with bytes changed, dropped, and added, cut anywhere: whatever comes, nothing traps, and it's the same however it's cut.
    static func runHostile(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let types = Array(Server.names.keys).sorted() + [0x190B_4D3E, 0x190B_4D42, 0, 0x17]
        for _ in 0..<50 {
            var bytes: [UInt8] = []
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                let type = types.randomElement(using: &random)!
                switch Int.random(in: 0..<4, using: &random) {
                case 0: bytes += Server.capsule(type, (0..<Int.random(in: 0...12, using: &random)).map { _ in .random(in: 0...255, using: &random) })
                case 1: bytes += Server.close(.random(in: 0...(.max), using: &random), Array("bye".utf8))
                default: bytes += Server.limit(type, .random(in: 0...200, using: &random))
                }
            }
            for _ in 0..<Int.random(in: 0...2, using: &random) {
                guard let index = bytes.indices.randomElement(using: &random) else { break }
                switch Int.random(in: 0..<3, using: &random) {
                case 0: bytes[index] = .random(in: 0...255, using: &random)
                case 1: bytes.remove(at: index)
                default: bytes.insert(.random(in: 0...255, using: &random), at: index)
                }
            }
            let isEnd = Bool.random(using: &random), wire = Server.head() + Server.data(bytes)
            var logs: [[String]] = []
            for cut in [.max, 1, Int.random(in: 2...20, using: &random)] {
                var harness = try Harness.open(SessionTests.limited(), settings: Server.limits(5, 6, 7))
                harness.receive(wire, cut: cut, isEnd: isEnd)
                harness.flush()
                let sent = harness.takeSent()
                logs.append(harness.log + sent)
                #expect(harness.log.count { $0.hasPrefix("failed") } <= 1)
            }
            #expect(logs[1] == logs[0] && logs[2] == logs[0], "\(bytes)")
        }
    }
}

@Suite(.bulk) struct SessionBulkTests {
    @Test(arguments: 0..<16 as Range<UInt64>) func random(seed: UInt64) throws {
        for seed in 1_000 + seed * 1_000..<1_300 + seed * 1_000 {
            try SessionScript.run(seed: seed)
            try SessionScript.runHostile(seed: seed)
        }
    }
}
