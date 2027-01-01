//
//  PNGDecoderAsyncTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesAsync
import BytesImage
import BytesImageAsync
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Dispatch
import Testing

struct PNGDecoderAsyncTests {
    private static let image: TestImage = {
        var generator = SplitMix64(seed: 3)
        return TestImage(width: 200, height: 120, colorType: 6, depth: 8, using: &generator)
    }()

    private static let file = image.file()

    /// Decodes the file with room for its pixels.
    private static func decode(_ file: [UInt8], with decoder: inout PNGDecoder) async throws(CancellableError<BytesError>) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 200 * 120 * 4)
        var span = pixels.mutableSpan
        var bytes = span.mutableBytes
        try await decoder.decode(file.span.bytes, into: &bytes, on: .global())
        return pixels
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4]) func decodesOnAQueue(lanes: Int) async throws {
        var decoder = PNGDecoder(lanes: lanes)
        for _ in 0..<3 {
            #expect(try await Self.decode(Self.file, with: &decoder) == Self.image.rgba8)
            #expect(decoder.decodedRowCount == 120)
        }
    }

    /// In a space and turned, as without a queue.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4]) func inASpaceAndTurned(lanes: Int) async throws {
        var decoder = PNGDecoder(lanes: lanes)
        var (expected, pixels) = ([UInt8](repeating: 0, count: 200 * 120 * 4), [UInt8](repeating: 1, count: 200 * 120 * 4))
        do {
            var span = expected.mutableSpan
            var bytes = span.mutableBytes
            try decoder.decode(Self.file.span.bytes, as: .bgra8, in: .displayP3, orientation: .left, into: &bytes)
            var other = pixels.mutableSpan
            var output = other.mutableBytes
            try await decoder.decode(Self.file.span.bytes, as: .bgra8, in: .displayP3, orientation: .left, into: &output, on: .global())
        }
        #expect(pixels == expected)
        #expect(pixels != Self.image.rgba8)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func saysWhatIsWrong() async {
        var decoder = PNGDecoder()
        do throws(CancellableError<BytesError>) {
            _ = try await Self.decode(Array(Self.file.prefix(Self.file.count / 2)), with: &decoder)
            Issue.record("Half a file is no image")
        } catch {
            guard case .failed(.insufficientData) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(decoder.decodedRowCount > 0 && decoder.decodedRowCount < 120)
        }
    }

    /// Performance cores only, and no more than pay.
    @Test(arguments: [(1, 1), (4, 4), (8, 8), (12, 12), (20, 12)]) func lanesOfAMachine(cores: Int, lanes: Int) {
        let machine = SystemResources(coreLevels: [.init(.performance, count: cores), .init(.efficiency, count: 4)], memory: 8 << 30)
        #expect(PNGDecoder(resources: machine).lanes == lanes)
    }

    /// A task that's cancelled already gets nothing, and the decoder is good for the next.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4]) func stopsWhenCancelled(lanes: Int) async {
        let task = Task(executorPreference: OwnThreads.executor) {
            withUnsafeCurrentTask { $0?.cancel() }
            var decoder = PNGDecoder(lanes: lanes)
            do throws(CancellableError<BytesError>) {
                _ = try await Self.decode(Self.file, with: &decoder)
                return false
            } catch {
                guard case .cancelled = error else { return false }
                return decoder.decodedRowCount == 0
            }
        }
        #expect(await task.value)
    }
}
