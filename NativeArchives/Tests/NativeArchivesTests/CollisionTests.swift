import BytesTesting
import BytesTestSupport
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// The collision matrix on the boot volume (case-insensitive APFS): every format that can hold the cases, every case,
/// every mode (`CollisionMatrix`). The package tests force orderings within one format; this is the matrix across
/// them, through the archive layer.
@Suite(.diskLifetimes, .timeLimit(.minutes(2))) struct CollisionTests {
    @Test(.needs(.caseInsensitiveTemporaryDirectory), arguments: CollisionFormat.everyMac, CollisionCase.allCases)
    func collisions(format: CollisionFormat, kase: CollisionCase) async throws {
        try await Self.check(format, kase)
    }

    @Test(
        .needs(.caseInsensitiveTemporaryDirectory), .enabled(if: CollisionFormat.sevenZipTool != nil, "7zz isn't installed (brew install sevenzip)"),
        arguments: CollisionCase.allCases
    )
    func sevenZipCollisions(kase: CollisionCase) async throws {
        try await Self.check(.sevenZip, kase)
    }

    private static func check(_ format: CollisionFormat, _ kase: CollisionCase) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        // The boot volume is the fast set's: it must be what the rules say.
        try VolumeRules.apfs.confirm(in: directory.url)
        let archives = try await CollisionMatrix.makeArchives(kase, format, in: directory.url.appending(path: "archives"))
        await CollisionMatrix.runModes(format, kase, archives: archives, rules: .apfs, base: directory.url.appending(path: "rows"))
    }
}

/// The matrix on the other volume types, one image each: the volume decides what collides (a case pair is two items on
/// case-sensitive APFS, one elsewhere; NFC and NFD one name everywhere, FAT included), confirmed on each image before
/// the rows run. The 7z rows run where `7zz` is installed (the fast suite's 7z test says when it isn't).
@Suite(.bulk, .diskLifetimes, .timeLimit(.minutes(5))) struct CollisionBulkTests {
    @Test(.needs(.diskImages), arguments: [TestVolume.FileSystem.caseSensitiveAPFS, .hfsPlus, .exFAT, .fat32])
    func collisionsOnEveryVolume(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let rules = VolumeRules(fileSystem)
        try rules.confirm(in: volume.url)
        for format in CollisionFormat.available {
            for kase in CollisionCase.allCases {
                // Made on the boot volume (the placeholders' names collide nowhere), copied onto the image by the rows.
                let archives = try await CollisionMatrix.makeArchives(kase, format, in: directory.url.appending(path: "archives-\(format.rawValue)-\(kase.rawValue)"))
                await CollisionMatrix.runModes(format, kase, archives: archives, rules: rules, base: volume.url)
            }
        }
    }
}
