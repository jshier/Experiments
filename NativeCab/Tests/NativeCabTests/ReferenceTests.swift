import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeCab
import Testing

/// The other tools, where they're installed: what they make of the cabinets written here (so an encoder can't share a mistake
/// with the decoder), and what this makes of theirs.
@Suite(.diskLifetimes) struct ReferenceTests {
    static let sizes = [("a.bin", 30000), ("sub\\b.bin", 1), ("c.bin", 39999)]

    /// Every method and window, decoded by 7-Zip and cabextract to the same bytes. (cabextract stops after one window's worth of some
    /// Quantum streams with windows under a block, so it isn't asked for those.)
    @Test(.tools("7zz", "cabextract")) func written() throws {
        let data = Samples.data(70000, seed: 6, calls: true)
        var folders: [(String, TestCabinet.Folder)] = [("stored", .stored(data)), ("mszip", .msZip(data))]
        for windowBits in 15...21 {
            let kinds: [LZXTestStream.BlockKind] = windowBits % 2 == 0 ? [.verbatim, .uncompressed, .aligned] : [.aligned, .verbatim]
            folders.append(("lzx\(windowBits)", .lzx(data, windowBits: windowBits, translationSize: 90000, blockSize: 9001, kinds: kinds)))
        }
        for windowBits in 10...21 {
            folders.append(("quantum\(windowBits)", .quantum(data, windowBits: windowBits)))
        }
        let place = try Workplace()
        defer { place.remove() }
        for (name, folder) in folders {
            let path = try place.write(TestCabinet(folder, files: Self.sizes).bytes(), as: "\(name).cab").string
            #expect(try ExternalTool.output(ExternalTool.locate("7zz")!, ["x", "-so", path]) == data, "7zz, \(name)")
            if folder.type & 0xF != 2 || folder.type >> 8 >= 15 {
                #expect(try ExternalTool.output(ExternalTool.locate("cabextract")!, ["-q", "-p", path]) == data, "cabextract, \(name)")
            }
        }
    }

    /// A set, from its first and last cabinets.
    @Test(.tools("7zz")) func writtenSet() throws {
        let place = try Workplace()
        defer { place.remove() }
        let cabinet = SetTests.cabinet(.lzx(SetTests.data[0], windowBits: 17))
        for (name, bytes) in zip(SetTests.names, cabinet.set(cuts: SetTests.cuts, names: SetTests.names)) {
            try place.write(bytes, as: name)
        }
        for name in [SetTests.names[0], SetTests.names[3]] {
            #expect(try ExternalTool.output(ExternalTool.locate("7zz")!, ["x", "-so", place.path(name).string]) == SetTests.data[0] + SetTests.data[1])
        }
    }

    /// gcab's cabinets: MSZIP and stored, names with folders and characters past ASCII.
    @Test(.tools("gcab")) func fromGcab() async throws {
        let place = try Workplace()
        defer { place.remove() }
        let files = ["one.txt": Samples.data(100_000), "dossier/été.bin": Samples.data(33000, seed: 2), "empty": []]
        for (name, data) in files {
            try place.write(data, as: name)
        }
        for arguments in [["-c"], ["-c", "-z"]] {
            try ExternalTool.run(ExternalTool.locate("gcab")!, arguments + ["g.cab"] + files.keys.sorted(), in: place.directory.url)
            let (tree, failures) = try await place.extract(place.path("g.cab"))
            #expect(failures.isEmpty)
            #expect(Dictionary(uniqueKeysWithValues: tree.compactMap { name, item in
                item.contents.map { (name.precomposedStringWithCanonicalMapping, $0) }
            }) == files)
        }
    }
}

/// Microsoft's own cabinets, item by item against what cabextract extracts (and 7-Zip: the set's generator compares them).
@Suite(.bulk, .diskLifetimes) struct SampleTests {
    static let samples = TestData.directory(set: "cabinet-samples")
    static let package = TestData.directory(set: "cabinet-packages").appending(path: "directx_Jun2010_redist.exe")
    static var isAvailable: Bool { FileManager.default.fileExists(atPath: samples.appending(path: "manifest.tsv").path(percentEncoded: false)) }

    struct Item: Equatable {
        var mode: UInt16, seconds: Int, size: Int, sha256: String
    }

    static func sha256(_ bytes: [UInt8]) -> String {
        String(hexadecimal: SHA256.hash(bytes.span.bytes).span.bytes)
    }

    @Test(.enabled(if: isAvailable, "no cabinets: Tools/test-data fetch cabinet-packages cabinet-samples")) func everyCabinet() async throws {
        var expected: [String: [String: Item]] = [:]
        // The manifest's times are the stored local ones read as UTC: here, read as this zone's.
        var utc = Calendar(identifier: .gregorian), local = utc
        utc.timeZone = .gmt
        local.timeZone = .current
        for line in try String(contentsOf: Self.samples.appending(path: "manifest.tsv"), encoding: .utf8).split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            let parts = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: Double(fields[2])!))
            expected[fields[0], default: [:]][fields[5]] = Item(
                mode: UInt16(fields[1], radix: 8)!, seconds: Int(local.date(from: parts)!.timeIntervalSince1970), size: Int(fields[3])!, sha256: fields[4]
            )
        }
        #expect(expected.count == 154)
        let place = try Workplace()
        defer { place.remove() }
        for (name, items) in expected {
            let path = FilePath(Self.samples.appending(path: name).path(percentEncoded: false))
            let (tree, failures) = try await place.extract(path, options: CabinetExtractionOptions())
            #expect(failures.isEmpty)
            #expect(tree.mapValues { item in
                Item(mode: item.mode, seconds: item.modification?.seconds ?? 0, size: item.contents?.count ?? -1, sha256: Self.sha256(item.contents ?? []))
            } == items, "\(name)")
            #expect(try await CabinetArchive(path: path).verify().isEmpty)
        }
    }

    /// The program the samples are from: an IExpress package, read as the cabinet in it.
    @Test(.enabled(if: isAvailable, "no cabinets: Tools/test-data fetch cabinet-packages cabinet-samples")) func program() async throws {
        let place = try Workplace()
        defer { place.remove() }
        let (tree, failures) = try await place.extract(FilePath(Self.package.path(percentEncoded: false)), options: CabinetExtractionOptions())
        #expect(failures.isEmpty && tree.count > 154)
        for (name, item) in tree where name.hasSuffix(".cab") {
            #expect(try item.contents == [UInt8](Data(contentsOf: Self.samples.appending(path: name))))
        }
    }
}
