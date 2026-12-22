import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// Every format on machines unlike this one: what's extracted doesn't depend on the decoders and memory chosen, down to
/// one core (one decoder, one writer, the budgets at their floors) and a disk that keeps only one decoder busy.
@Suite(.diskLifetimes) struct DescribedMachineTests {
    static let machines: [SystemResources] = [
        SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30),
        SystemResources(
            coreLevels: [.init(.performance, count: 4, clusterCores: 4), .init(.efficiency, count: 4, clusterCores: 4)], memory: 8 << 30,
            storage: .init(writeRate: 1e7)
        ),
        SystemResources(
            coreLevels: [.init(.performance, count: 12, clusterCores: 6), .init(.performance, count: 24, clusterCores: 6, speed: 0.7)],
            memory: 512 << 30
        ),
    ]

    static let archives: [(set: String, name: String)] = [
        ("archive-coverage", "tree-lzfse-1m.aar"), ("archive-coverage", "tree-lz4-64k.aar"), ("archive-coverage", "tree-p0-lzma-1m.aea"),
        ("rar-samples", "sharpcompress/Rar5.solid.rar"), ("rar-samples", "sharpcompress/Rar.solid.rar"), ("archive-coverage", "tree-ditto.zip"), ("native7z-formats", "bzip2-mt.7z"),
        ("native7z-formats", "lzma2-blocks.7z"), ("native7z-formats", "bench-1000-solid-off.7z"),
    ]

    static func isAvailable(_ archive: (set: String, name: String)) -> Bool {
        (try? TestData.file(set: archive.set, name: archive.name)) != nil
    }

    @Test(
        .enabled(if: archives.allSatisfy(isAvailable), "run `Tools/test-data fetch archive-coverage native7z-formats rar-samples`"),
        .ownThreads(timeLimit: .minutes(3)), arguments: archives.indices
    )
    func extractsTheSame(_ index: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "DescribedMachineTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let (set, name) = Self.archives[index]
        // The signed profile's signer, which it carries no certificate for.
        let credentials = try name.hasSuffix(".aea")
            ? ArchiveCredentials(values: [.signingPublicKey: String(contentsOf: TestData.file(set: set, name: "signing.pub.pem"), encoding: .utf8)])
            : ArchiveCredentials()
        let archive = try Archive.open(FilePath(TestData.file(set: set, name: name).path(percentEncoded: false)), credentials: credentials)
        defer { archive.close() }
        func tree(_ resources: SystemResources, _ output: String) async throws -> [String: TreeItem] {
            let url = directory.url.appending(path: output), options = ArchiveOptions(resources: resources)
            let summary = try await archive.extract(to: FilePath(url.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty, "\(name) \(output)")
            #expect(try await archive.verify(options: options).isEmpty, "\(name) \(output)")
            return try readTree(url, including: [.contents, .attributes])
        }
        let expected = try await tree(.current, "here")
        #expect(!expected.isEmpty)
        for (number, machine) in Self.machines.enumerated() {
            #expect(try await tree(machine, "\(number)") == expected, "\(name), machine \(number)")
        }
    }
}
