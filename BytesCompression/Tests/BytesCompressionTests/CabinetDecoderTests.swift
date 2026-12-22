import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import CabinetTestArchives
import Testing

/// Quantum against streams written from the format's description (`QuantumTestStream`), which 7-Zip decodes to the same bytes.
@Suite struct QuantumDecoderTests {
    @Test(arguments: 10...21) func windows(_ windowBits: Int) throws {
        // Enough symbols for each model to be halved and sorted several times.
        let data = CabinetSamples.data(70000, reach: 1 << windowBits, seed: UInt64(windowBits))
        #expect(try CabinetSamples.decode(.quantum(data, windowBits: windowBits)) == data)
    }

    /// One literal model used far more than the others, so its order and halvings are what decides.
    @Test func skewedModels() throws {
        var random = SplitMix64(seed: 5)
        let data = (0..<100_000).map { _ in UInt8((random.next() & random.next() & random.next()) & 63) }
        #expect(try CabinetSamples.decode(.quantum(data, windowBits: 10)) == data)
        let run = [UInt8](repeating: 65, count: 100_000)
        #expect(try CabinetSamples.decode(.quantum(run, windowBits: 10)) == run)
    }

    @Test func truncated() throws {
        let data = CabinetSamples.data(4000, seed: 8)
        let folder = TestCabinet.Folder.quantum(data, windowBits: 12)
        var decoder = CabinetDecoder()
        for cut in stride(from: 0, to: folder.blocks[0].packed.count - 3, by: 11) {
            var short = folder
            short.blocks[0].packed.removeLast(short.blocks[0].packed.count - cut)
            #expect(throws: BytesError.self) { _ = try CabinetSamples.decode(short, with: &decoder) }
        }
        #expect(try CabinetSamples.decode(folder, with: &decoder) == data)
    }

    @Test func corrupted() {
        LZXDecoderTests.corrupt(.quantum(CabinetSamples.data(40000, seed: 2), windowBits: 11), steps: 100, seed: 4)
    }
}

/// The methods together, and MSZIP.
@Suite struct CabinetDecoderTests {
    /// MSZIP blocks reach into the ones before, wherever the caller's outputs end.
    @Test func msZip() throws {
        let data = CabinetSamples.data(400_000, reach: 32768, seed: 4)
        let folder = TestCabinet.Folder.msZip(data)
        var decoder = CabinetDecoder()
        for outputBlocks in [1, 2, 3, 5, 1000] {
            #expect(try CabinetSamples.decode(folder, with: &decoder, outputBlocks: outputBlocks) == data)
        }
        #expect(try CabinetSamples.decode(.msZip(data, level: 0), with: &decoder) == data)
    }

    @Test func msZipDamage() {
        let data = CabinetSamples.data(70000, seed: 4)
        let folder = TestCabinet.Folder.msZip(data)
        func fails(_ error: BytesError, _ change: (inout TestCabinet.Folder) -> Void) {
            var bad = folder
            change(&bad)
            #expect(throws: error) { _ = try CabinetSamples.decode(bad) }
        }
        fails(.invalidValue) { $0.blocks[1].packed[0] = 0x4B }
        fails(.insufficientData) { $0.blocks[1].packed = [0x43] }
        fails(.insufficientData) { $0.blocks[1].packed.removeLast(9) }
        fails(.mismatch) { $0.blocks[2].count += 1 }
        fails(.mismatch) { $0.blocks[2].count -= 1 }
        fails(.invalidValue) { $0.blocks.removeFirst() } // Its history isn't there.
        LZXDecoderTests.corrupt(folder, steps: 200, seed: 6)
    }

    /// One decoder for folders of every method in turn, short after long.
    @Test func reused() throws {
        var decoder = CabinetDecoder()
        for count in [70000, 100, 33000, 1] {
            let data = CabinetSamples.data(count, seed: UInt64(count))
            for folder in [
                TestCabinet.Folder.lzx(data, windowBits: 17), .stored(data), .quantum(data, windowBits: 14), .msZip(data), .lzx(data, windowBits: 15),
            ] {
                #expect(try CabinetSamples.decode(folder, with: &decoder) == data)
            }
        }
        decoder.releaseMemory()
        #expect(throws: BytesError.invalidValue) { try decoder.reset() }
    }

    @Test func methods() throws {
        #expect(try CabinetMethod(typeCompress: 0) == .stored)
        #expect(try CabinetMethod(typeCompress: 1) == .msZip)
        #expect(try CabinetMethod(typeCompress: 0x1472) == .quantum(windowBits: 20))
        #expect(try CabinetMethod(typeCompress: 0x1503) == .lzx(windowBits: 21))
        #expect(throws: BytesError.unsupported) { _ = try CabinetMethod(typeCompress: 4) }
        for type: UInt16 in [0x0E03, 0x1603, 0x0902, 0x1602, 0x0003] {
            #expect(throws: BytesError.invalidValue) { _ = try CabinetMethod(typeCompress: type) }
        }
    }
}

@Suite(.bulk) struct CabinetDecoderBulkTests {
    @Test(arguments: 10...21) func quantum(_ windowBits: Int) throws {
        let data = CabinetSamples.data(3_000_000, reach: 1 << windowBits, seed: UInt64(windowBits))
        #expect(try CabinetSamples.decode(.quantum(data, windowBits: windowBits)) == data)
    }

    @Test(arguments: 0..<8 as Range<UInt64>) func quantumCorrupted(seed: UInt64) {
        LZXDecoderTests.corrupt(.quantum(CabinetSamples.data(100_000, seed: seed), windowBits: 10 + Int(seed)), steps: 5000, seed: seed)
    }
}
