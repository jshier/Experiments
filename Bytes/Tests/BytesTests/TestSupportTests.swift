import BytesTestSupport
import Foundation
import Testing

/// What the packages' tests and benchmarks build on: integers as bytes, and removing trees.
@Suite struct TestSupportTests {
    @Test func integersAsBytes() {
        #expect(little(0x0403_4B50, 4) == [0x50, 0x4B, 0x03, 0x04])
        #expect(big(0x0403_4B50, 4) == [0x04, 0x03, 0x4B, 0x50])
        // Fewer bytes than the value has: its low ones. More than its type has: zeros, or a negative one's sign.
        #expect(little(0x0403_4B50 as UInt32, 2) == [0x50, 0x4B])
        #expect(big(0x0403_4B50 as UInt32, 2) == [0x4B, 0x50])
        #expect(little(0xABCD as UInt16, 4) == [0xCD, 0xAB, 0, 0])
        #expect(big(0xABCD as UInt16, 4) == [0, 0, 0xAB, 0xCD])
        #expect(little(-2 as Int16, 4) == [0xFE, 0xFF, 0xFF, 0xFF])
        #expect(little(UInt64.max, 8) == [UInt8](repeating: 0xFF, count: 8))
        #expect(little(7, 0).isEmpty && big(7, 0).isEmpty)
    }

    /// A folder that can't be written to, as extracted archives have, with a file in it.
    @Test func removesReadOnlyTrees() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tree = directory.path("tree"), folder = tree.appending(path: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: "file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path(percentEncoded: false))
        TemporaryDirectory.removeTree(at: tree)
        #expect(!FileManager.default.fileExists(atPath: tree.path(percentEncoded: false)))
        #if canImport(Darwin)
        // Locked files, one that can only be added to, and a pipe, at which `chmod -N` would wait for a writer.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, flag) in [("locked", UF_IMMUTABLE), ("growing", UF_APPEND)] {
            let path = folder.appending(path: name).path(percentEncoded: false)
            try Data("x".utf8).write(to: URL(filePath: path))
            // Unsafe, here and below: a path as a C string, valid for the call.
            #expect(unsafe chflags(path, UInt32(flag)) == 0)
        }
        #expect(unsafe mkfifo(folder.appending(path: "pipe").path(percentEncoded: false), 0o600) == 0)
        TemporaryDirectory.removeTree(at: tree)
        #expect(!FileManager.default.fileExists(atPath: tree.path(percentEncoded: false)))
        #endif
        // Nothing there: nothing done.
        TemporaryDirectory.removeTree(at: tree)
        #expect(FileManager.default.fileExists(atPath: directory.url.path(percentEncoded: false)))
    }
}
