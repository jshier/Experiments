import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import NativeMacEncodings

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

    /// A date in the manifest. MacBinary's are local times without a zone, which the generator had the tools read in UTC:
    /// here, that wall-clock time in this Mac's zone (Foundation's, not the converter under test).
    private static func date(_ field: String, of fixture: String) -> Int {
        guard let seconds = Int(field), fixture.hasSuffix(".bin") else { return Int(field) ?? 0 }
        var utc = Calendar(identifier: .gregorian), local = utc
        utc.timeZone = .gmt
        local.timeZone = .current
        let parts = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        return local.date(from: parts).map { Int($0.timeIntervalSince1970) } ?? 0
    }

    /// Every line of the manifest.
    static func references() throws -> [Reference] {
        try TabSeparated.rows(contentsOf: TestData.directory(set: set).appending(path: "reference/manifest.tsv")).map { fields in
            Reference(
                fixture: fields[0], tool: fields[1], succeeded: fields[2] == "ok", name: fields[3],
                finderInfo: fields[5] == "-" ? nil : hex(fields[5]), birth: date(fields[6], of: fields[0]), modification: date(fields[7], of: fields[0]),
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
