import Bytes
import BytesCompression
import BytesTestSupport
import Testing

/// What the decoders that stage their input have in common (`StagedDecoder`), each on streams no encoder made.
@Suite struct StagedDecoderTests {
    /// Decodes random bytes, in pieces, until a call throws; every call after it must throw `later` (`nil`: the same) and give nothing, whatever it's given, until a reset. Then the decoder
    /// decodes as a new one does.
    ///
    /// - Returns: How many of the streams made it throw.
    static func checkFailuresLast<Decoder: ByteTransform & ~Copyable>(
        later: BytesError? = .invalidValue, _ make: () -> Decoder, reset: (inout Decoder) throws -> Void
    ) throws -> Int where Decoder.Failure == BytesError {
        var failures = 0
        var random = SplitMix64(seed: 17)
        var used = make()
        for _ in 0..<40 {
            let input = random.bytes(3_000)
            var fresh = make()
            try reset(&fresh)
            try reset(&used)
            let expected = decode(input, with: &fresh), found = decode(input, with: &used)
            #expect(found.output == expected.output && found.failure == expected.failure, "after a reset")
            guard let failure = found.failure else { continue }
            failures += 1
            for flush in [TransformFlush.none, .finish, .none] {
                let again = decode(random.bytes(500), with: &used, flush: flush)
                #expect(again.output.isEmpty && again.failure == later ?? failure)
            }
        }
        return failures
    }

    /// Up to 64 KiB of output, and what ended it.
    static func decode<Decoder: ByteTransform & ~Copyable>(
        _ input: [UInt8], with decoder: inout Decoder, flush: TransformFlush = .finish
    ) -> (output: [UInt8], failure: BytesError?) where Decoder.Failure == BytesError {
        var output = [UInt8](repeating: 0, count: 1 << 16)
        var failure: BytesError?
        let count = output.withOutputRawSpan { span in
            var offset = 0
            do throws(BytesError) {
                while true {
                    let end = min(offset + 700, input.count)
                    let progress = try decoder.transform(input.span.bytes.extracting(offset..<end), into: &span, flush: end == input.count ? flush : .none)
                    offset += progress.consumed
                    if progress.status != .needsInput || offset == input.count { break }
                }
            } catch {
                failure = error
            }
            return span.byteCount
        }
        return (Array(output.prefix(count)), failure)
    }

    @Test func failuresLast() throws {
        #expect(try Self.checkFailuresLast {
            RAR5Decoder()
        } reset: {
            try $0.reset(for: RAR5Parameters(dictionarySize: 1 << 17), solid: false, decodedSize: nil)
        } > 0)
        for version in [15, 20, 29] {
            _ = try Self.checkFailuresLast {
                RAR4Decoder()
            } reset: {
                try $0.reset(for: RAR4Parameters(version: version, dictionarySize: 1 << 16), solid: false, decodedSize: 100_000)
            }
        }
        #expect(try Self.checkFailuresLast(later: nil) {
            PPMd7zDecoder()
        } reset: {
            try $0.reset(PPMd7zParameters(order: 6, memorySize: 1 << 16), decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffIt13Decoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffItArsenicDecoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffItBrimstoneDecoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffItCyanideDecoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffItIronDecoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
        #expect(try Self.checkFailuresLast {
            StuffItDarkhorseDecoder()
        } reset: {
            $0.reset(decodedSize: nil)
        } > 0)
    }
}
