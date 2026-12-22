import BytesTestSupport
import Foundation
import NativeRar
import Testing
#if canImport(System)
import System
#else
import SystemPackage
#endif

/// What's wrong with the archive itself (``RarArchive/problems``), its entries whole.
@Suite struct ProblemTests {
    /// A RAR5 volume that ends between blocks may have lost what followed; one with its end block hasn't.
    @Test func missingEndBlock() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarProblems")
        defer { directory.remove() }
        let file = RarBuilder.fileHeader("f", size: 4, data: Array("data".utf8))
        let whole = RarBuilder.archive([file])
        for (name, bytes, expected) in [("whole.rar", whole, 0), ("cut.rar", Array(whole.dropLast(RarBuilder.endHeader().count)), 1)] {
            let url = directory.path(name)
            try Data(bytes).write(to: url)
            let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
            defer { archive.close() }
            #expect(archive.entries.map(\.path) == ["f"])
            #expect(archive.problems.count == expected, "\(name): \(archive.problems)")
            if case let .missingEndBlock(volume)? = archive.problems.first { #expect(volume.hasSuffix("/cut.rar")) }
            #expect(try await archive.verify().isEmpty)
        }
    }
}
