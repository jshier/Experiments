import Native7z
import NativeArchives
import NativeRar
import Testing
import UnwrapCommand

/// `ArchiveOptions.decoders` (`unwrap --decoders`) reaches every format that decodes in parallel, and only when
/// it's set: unset, each keeps its own default.
struct DecoderCountTests {
    @Test func unsetKeepsEachFormatsDefault() {
        let options = ArchiveOptions()
        #expect(options.decoders == nil)
        #expect(options.rarOptions.maxDecoders == nil)
        #expect(options.sevenZipOptions.maxDecoders == nil)
        #expect(options.zipVerifyConcurrency == nil)
    }

    @Test(arguments: [1, 3])
    func explicitCountReachesEachFormat(_ count: Int) {
        var options = ArchiveOptions()
        options.decoders = count
        options.disk.writers = 5
        #expect(options.rarOptions.maxDecoders == count)
        #expect(options.sevenZipOptions.maxDecoders == count)
        #expect(options.zipVerifyConcurrency == count)
        // The rest still comes across.
        #expect(options.rarOptions.disk.writers == 5)
        #expect(options.sevenZipOptions.disk.writers == 5)
    }

    /// `unwrap` refuses thread counts past its bound (an `Int.max` once trapped in a product derived from it) and below 1,
    /// and takes the bound itself.
    @Test func threadCountsAreBounded() throws {
        for option in ["--decoders", "--writers"] {
            for value in ["9223372036854775807", "4097", "0", "-9223372036854775808"] {
                #expect(throws: (any Error).self, "\(option) \(value)") { _ = try Unwrap.parsed(["extract", "-d", "out", option, value, "x.rar"]) }
            }
            _ = try Unwrap.parsed(["extract", "-d", "out", option, "4096", "x.rar"])
        }
    }
}
