import Bytes
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct MaskingTests {
    private static let keyBytes: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
    private static let key: UInt32 = 0x3D21_FA37

    private static func reference(_ bytes: ArraySlice<UInt8>, from offset: Int) -> [UInt8] {
        var result: [UInt8] = []
        for byte in bytes { result.append(byte ^ keyBytes[(offset + result.count) & 3]) }
        return result
    }

    @Test func `RFC 6455's example`() {
        var hello: [UInt8] = [0x7F, 0x9F, 0x4D, 0x51, 0x58]
        var span = hello.mutableSpan
        var bytes = span.mutableBytes
        bytes.xor(repeating: Self.key)
        #expect(hello == Array("Hello".utf8))
    }

    /// Every length, phase, and place in a vector, in place and into both kinds of room, with nothing around them touched.
    @Test func `every length, phase, and alignment, against a byte at a time`() {
        // From 2,048 bytes on, vectors are stored where they belong: the lengths about its steps, and before.
        let long = [
            1023, 1024, 1025, 1087, 1088, 1089, 1343, 1344, 1345, 2047, 2048, 2049, 2063, 2064, 2111, 2112, 2113, 2175, 2367, 2368, 2369, 2383, 2384, 2431, 2432, 2433,
        ]
        let source = SampleBytes.random(2433 + 16 + 16, seed: 1)
        for count in Array(0...300) + long {
            for alignment in 0..<16 {
                // Every phase for the lengths where the ends differ, and one after another for the rest.
                for phase in 0..<4 {
                    let range = alignment..<alignment + count
                    let expected = Self.reference(source[range], from: phase)

                    var inPlace = source
                    var span = inPlace.mutableSpan
                    var bytes = span.mutableBytes
                    var part = bytes._mutatingExtracting(range)
                    part.xor(repeating: Self.key, from: phase)
                    let isRight = inPlace[range].elementsEqual(expected) && inPlace[..<alignment] == source[..<alignment]
                        && inPlace[(alignment + count)...] == source[(alignment + count)...]
                    if !isRight { Issue.record("in place: \(count) bytes at \(alignment), phase \(phase)") }

                    var found = source
                    var foundSpan = found.mutableSpan
                    var foundBytes = foundSpan.mutableBytes
                    var foundPart = foundBytes._mutatingExtracting(range)
                    let isASCII = foundPart.xorFindingASCII(repeating: Self.key, from: phase)
                    if found != inPlace || isASCII != expected.allSatisfy({ $0 < 0x80 }) { Issue.record("finding ASCII: \(count) bytes at \(alignment), phase \(phase)") }

                    guard alignment < 4 || count < 40 else { continue }
                    var room = [UInt8](repeating: 0xA5, count: count + 32)
                    var roomSpan = room.mutableSpan
                    var roomBytes = roomSpan.mutableBytes
                    var target = roomBytes._mutatingExtracting(phase..<phase + count + 1)
                    target.update(copying: source.span.bytes.extracting(range), xoringRepeating: Self.key, from: phase)
                    let isCopied = room[phase..<phase + count].elementsEqual(expected) && room[..<phase].allSatisfy { $0 == 0xA5 }
                        && room[(phase + count)...].allSatisfy { $0 == 0xA5 }
                    if !isCopied { Issue.record("copied: \(count) bytes from \(alignment), phase \(phase)") }

                    var storage = ByteBuffer(capacity: count + 3)
                    storage.fill { output in
                        output.append(1)
                        output.append(copying: source.span.bytes.extracting(range), xoringRepeating: Self.key, from: phase)
                        output.append(2)
                    }
                    let appended = [UInt8](copying: storage.unread)
                    if appended != [1] + expected + [2] { Issue.record("appended: \(count) bytes from \(alignment), phase \(phase)") }
                }
            }
        }
    }

    @Test func `pieces, each from where the last one ended`() {
        let source = SampleBytes.random(1000, seed: 2), expected = Self.reference(source[...], from: 0)
        for cut in stride(from: 0, through: 1000, by: 7) {
            var pieces = source
            var span = pieces.mutableSpan
            var bytes = span.mutableBytes
            var first = bytes._mutatingExtracting(..<cut)
            first.xor(repeating: Self.key)
            var second = bytes._mutatingExtracting(cut...)
            second.xor(repeating: Self.key, from: cut)
            #expect(pieces == expected)
        }
    }

    /// One byte that isn't ASCII, at every place; and none.
    @Test func `ASCII found`() {
        for count in 0...600 {
            for place in -1..<count {
                var bytes = [UInt8](repeating: 0x7F, count: count)
                if place >= 0 { bytes[place] = 0x80 }
                var span = bytes.mutableSpan
                var room = span.mutableBytes
                room.xor(repeating: Self.key)
                let isASCII = room.xorFindingASCII(repeating: Self.key)
                if isASCII != (place < 0) { Issue.record("\(count) bytes, \(place)") }
            }
        }
    }

    /// The same for long ones, which begin with a step of their own, unless they're aligned.
    @Test(arguments: [1024, 1345, 2048, 2369], [0, 1, 15]) func `ASCII found in many`(count: Int, alignment: Int) {
        for place in -1..<count {
            var bytes = [UInt8](repeating: 0x7F, count: count + 16)
            if place >= 0 { bytes[alignment + place] = 0x80 }
            var span = bytes.mutableSpan
            var all = span.mutableBytes
            var room = all._mutatingExtracting(alignment..<alignment + count)
            room.xor(repeating: Self.key)
            let isASCII = room.xorFindingASCII(repeating: Self.key)
            if isASCII != (place < 0) { Issue.record("\(place)") }
        }
    }

    /// A long queue that drains and fills a little at a time isn't moved for each frame, and doesn't grow without end.
    @Test func `what a queue moves`() {
        var queue = ByteBuffer(capacity: 0)
        let frame = SampleBytes.random(98, seed: 3)
        func append() { queue.append(header: 0, byteCount: 2, copying: frame.span.bytes) }
        func address() -> UInt { queue.unread.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) } }
        for _ in 0..<1000 { append() }
        var moved = 0
        for _ in 0..<20000 {
            queue.consume(100)
            let before = address()
            append()
            if address() != before { moved += queue.unreadByteCount }
        }
        #expect(queue.unreadByteCount == 100_000)
        #expect(queue.capacity <= 1 << 19)
        #expect(moved <= 2 * 20000 * 100)
    }

    @Test func `frames in a queue`() {
        var queue = ByteBuffer(capacity: 0), expected: [UInt8] = []
        for count in 0...300 {
            let payload = SampleBytes.random(count, seed: UInt64(count)), headerCount = count % 17
            let header = SampleBytes.random(16, seed: 7)
            let bits = header.span.bytes.load(fromByteOffset: 0, as: UInt128.self).littleEndian
            let key = count % 3 == 0 ? 0 : Self.key
            if key == 0 {
                queue.append(header: bits, byteCount: headerCount, copying: payload.span.bytes)
            } else {
                queue.append(header: bits, byteCount: headerCount, copying: payload.span.bytes, xoringRepeating: key)
            }
            expected += header[..<headerCount] + (key == 0 ? payload : Self.reference(payload[...], from: 0))
            // Some are taken out, so that what's left is moved.
            if count % 5 == 0 {
                let taken = queue.unreadByteCount / 2
                if [UInt8](copying: queue.unread.extracting(..<taken)) != Array(expected[..<taken]) { Issue.record("wrong at \(count)") }
                queue.consume(taken)
                expected.removeFirst(taken)
            }
        }
        #expect([UInt8](copying: queue.unread) == expected)
    }

    @Test func `room is checked`() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            var room = [UInt8](repeating: 0, count: 15)
            let source = [UInt8](repeating: 0, count: 16)
            var span = room.mutableSpan
            var bytes = span.mutableBytes
            bytes.update(copying: source.span.bytes, xoringRepeating: 1)
        }
    }
}
