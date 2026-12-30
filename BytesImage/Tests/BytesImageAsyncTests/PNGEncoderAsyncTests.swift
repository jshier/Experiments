//
//  PNGEncoderAsyncTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesAsync
import BytesImage
import BytesImageAsync
import BytesTesting
import BytesTestSupport
import Dispatch
import Testing

struct PNGEncoderAsyncTests {
    /// 200 x 300 pixels, more than three bands of 64 KB.
    private static let pixels: [UInt8] = {
        var generator = SplitMix64(seed: 8)
        return (0..<(200 * 300 * 4)).map { UInt8(truncatingIfNeeded: $0 / 640 &+ Int(generator.next() & 3)) }
    }()

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4]) func encodesOnAQueue(lanes: Int) async throws {
        var alone = PNGEncoder(.fast, bandByteCount: 64 << 10), encoder = PNGEncoder(.fast, lanes: lanes, bandByteCount: 64 << 10)
        var expected = ByteBuffer(capacity: 0)
        try alone.encode(Self.pixels.span.bytes, width: 200, height: 300, in: .displayP3, appendingTo: &expected)
        for _ in 0..<3 {
            var file = ByteBuffer(capacity: 0)
            try await encoder.encode(Self.pixels.span.bytes, width: 200, height: 300, in: .displayP3, appendingTo: &file, on: .global())
            #expect(file.unread.withUnsafeBytes { Array($0) } == expected.unread.withUnsafeBytes { Array($0) })
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func saysWhatIsWrong() async {
        var encoder = PNGEncoder(), file = ByteBuffer(capacity: 0)
        do throws(CancellableError<BytesError>) {
            try await encoder.encode(Self.pixels.span.bytes, width: 200, height: 301, appendingTo: &file, on: .global())
            Issue.record("A row isn't there")
        } catch {
            guard case .failed(.insufficientData) = error else {
                Issue.record("\(error)")
                return
            }
        }
    }

    /// A lane for each performance core.
    @Test(arguments: [1, 4, 20]) func lanesOfAMachine(cores: Int) {
        let machine = SystemResources(coreLevels: [.init(.performance, count: cores), .init(.efficiency, count: 4)], memory: 8 << 30)
        #expect(PNGEncoder(resources: machine).lanes == cores)
    }

    /// A task that's cancelled already gets nothing, and the encoder is good for the next.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4]) func stopsWhenCancelled(lanes: Int) async {
        let task = Task(executorPreference: OwnThreads.executor) {
            withUnsafeCurrentTask { $0?.cancel() }
            var encoder = PNGEncoder(.fast, lanes: lanes, bandByteCount: 64 << 10), file = ByteBuffer(capacity: 0)
            do throws(CancellableError<BytesError>) {
                try await encoder.encode(Self.pixels.span.bytes, width: 200, height: 300, appendingTo: &file, on: .global())
                return false
            } catch {
                guard case .cancelled = error else { return false }
                return (try? encoder.encode(Self.pixels.span.bytes, width: 200, height: 300, appendingTo: &file)) != nil
            }
        }
        #expect(await task.value)
    }
}
