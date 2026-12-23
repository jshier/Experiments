import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// The description of the disk the suites run on (``TestDisk``): what the other tests' expectations rest on.
@Suite(.diskLifetimes) struct TestDiskTests {
    /// Another spelling of a name is the same item, whichever way the disk tells names apart; another name isn't.
    @Test func spellingsAreOneItem() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try Data([1]).write(to: directory.path("name"))
        #expect(stat(directory.path("name"))?.st_ino == stat(directory.path(spelled("NAME", as: "name")))?.st_ino)
        #expect(stat(directory.path("NAME")) != nil || !TestDisk.current.has(.caseInsensitiveNames))
        #expect(stat(directory.path("other")) == nil)
    }

    /// What was measured agrees with Disk's own account of the volume, and with what the platforms' own formats have.
    @Test func measuresTheVolume() {
        let disk = TestDisk.current
        let traits = VolumeTraits(at: disk.directory.path(percentEncoded: false))
        #expect(traits.isCaseSensitive != disk.has(.caseInsensitiveNames), "\(disk)")
        #expect(kept(1, .hardLinks) == (disk.has(.hardLinks) ? 1 : nil))
        #if canImport(Darwin)
        if traits.fileSystemName == "apfs" {
            let missing = Set<TestCapability>([.extendedAttributes, .fileFlags, .creationTimes, .accessControlLists, .fileCompression, .hardLinks, .symbolicLinkModes, .sparseFiles])
                .subtracting(disk.capabilities)
            #expect(missing.isEmpty, "\(disk)")
        }
        #else
        #expect(disk.capabilities.subtracting([.hardLinks, .caseInsensitiveNames, .sparseFiles]).isEmpty, "\(disk)")
        #endif
    }
}
