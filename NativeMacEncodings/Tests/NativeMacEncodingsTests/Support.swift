import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import NativeMacEncodings
import System

/// TestData/mac-encodings: the fixtures and what the reference tools made of them (Fixtures/make-fixtures.sh).
enum Fixtures {
    static let set = "mac-encodings"

    /// Whether the set is there (`Tools/test-data fetch mac-encodings`).
    static var available: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: set).appending(path: "reference/manifest.tsv").path(percentEncoded: false))
    }

    static func path(_ name: String) throws -> FilePath {
        try FilePath(TestData.file(set: set, name: name).path(percentEncoded: false))
    }

    static func bytes(_ name: String) throws -> [UInt8] {
        try [UInt8](Data(contentsOf: TestData.file(set: set, name: name)))
    }

    /// One file a reference tool made from a fixture (a line of reference/manifest.tsv).
    struct Reference {
        var fixture: String
        var tool: String
        var succeeded: Bool
        var name: String
        var finderInfo: [UInt8]?
        var birth: Int
        var modification: Int
        var mode: UInt16

        /// The file's bytes.
        func data() throws -> [UInt8] {
            try [UInt8](Data(contentsOf: TestData.directory(set: Fixtures.set).appending(path: "reference/\(fixture)/\(tool)/\(name)")))
        }

        /// Its resource fork, or empty.
        func resourceFork() -> [UInt8] {
            let url = TestData.directory(set: Fixtures.set).appending(path: "reference/\(fixture)/\(tool).rsrc/\(name)")
            return (try? [UInt8](Data(contentsOf: url))) ?? []
        }
    }

    /// Every line of the manifest.
    static func references() throws -> [Reference] {
        let text = try String(contentsOf: TestData.directory(set: set).appending(path: "reference/manifest.tsv"), encoding: .utf8)
        return text.split(separator: "\n").map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return Reference(
                fixture: fields[0], tool: fields[1], succeeded: fields[2] == "ok", name: fields[3],
                finderInfo: fields[5] == "-" ? nil : hex(fields[5]), birth: Int(fields[6]) ?? 0, modification: Int(fields[7]) ?? 0,
                mode: UInt16(fields[8], radix: 8) ?? 0
            )
        }
    }
}

/// `bytes` written to `name` in `directory`, opened.
func open(_ bytes: [UInt8], named name: String = "input", in directory: TemporaryDirectory) throws -> MacEncodedFile {
    let url = directory.path(name)
    try Data(bytes).write(to: url)
    return try MacEncodedFile(path: FilePath(url.path(percentEncoded: false)))
}

/// An extraction's result: the summary, and the tree read back (contents, attributes, modification times) with each
/// file's creation time.
struct Extracted {
    var summary: MacEncodingSummary
    var items: [String: TreeItem]
    var creation: [String: Int]
}

/// Extracts `file` into a new directory `out` in `directory`, and reads back what's there.
func extract(_ file: MacEncodedFile, in directory: TemporaryDirectory, out: String = "out", options: MacEncodingOptions = .init()) async throws -> Extracted {
    let url = directory.path(out)
    let destination = try Destination(FilePath(url.path(percentEncoded: false)))
    defer { destination.close() }
    let summary = try await file.extract(into: destination, options: options)
    let items = try readTree(url, including: [.contents, .attributes, .modification])
    var creation: [String: Int] = [:]
    for name in items.keys {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.appending(path: name).path(percentEncoded: false))
        creation[name] = Int((attributes[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }
    return Extracted(summary: summary, items: items, creation: creation)
}

/// The name in NFC, for messages.
func readable(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping
}
