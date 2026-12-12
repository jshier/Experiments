import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import System
import Testing

/// Every fixture (Fixtures/make-fixtures.sh) extracted and compared, file by file, with what the reference tools made
/// of it at generation time: Apple's `macbinary`, `binhex`, and `applesingle` (Archive Utility's), unar, uudecode.
///
/// Where they differ from each other, these follow Apple's tools for names and Finder info and the formats' own fields
/// for dates (NativeMacEncodings/RESULTS.md has the measurements):
/// - Apple's `macbinary` sets the modification time to the creation time; this restores the header's (as unar does).
/// - Apple's `applesingle` ignores version 1's dates; this restores them.
/// - unar keeps every Finder flag and drops MacBinary's position; Apple's tools mask the flags and keep the position.
@Suite(.diskLifetimes, .enabled(if: Fixtures.available, "run Tools/test-data fetch mac-encodings"))
struct FixtureTests {
    /// The reference rows with an output, by fixture.
    static let rows: [Fixtures.Reference] = (try? Fixtures.references().filter(\.succeeded)) ?? []
    /// (Not `._note.txt`: unar names its output `._note-1.txt`, beside the input it was given; `copyfileAppleDouble`.)
    static let fixtures = Array(Set(rows.map(\.fixture))).filter { $0 != "._note.txt" }.sorted()

    /// An AppleDouble file as `copyfile` writes one (from `ditto -c -k --sequesterRsrc`): its extended attributes after
    /// the Finder info, read by Disk's AppleDouble reader, on an empty file named without the `._`.
    @Test func copyfileAppleDouble() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path("._note.txt"))
        defer { file.close() }
        #expect(file.format == .appleDouble)
        let extracted = try await extract(file, in: directory)
        let item = try #require(extracted.items["note.txt"], "\(extracted.items.keys)")
        let unar = try #require(Self.rows.first { $0.fixture == "._note.txt" && $0.tool == "unar" })
        #expect(item.contents == [])
        #expect(item.attributes?["com.apple.ResourceFork"] == unar.resourceFork())
        #expect(item.attributes?["com.apple.ResourceFork"] == Array("fork bytes".utf8))
        #expect(item.attributes?["com.apple.FinderInfo"] == unar.finderInfo)
        #expect(item.attributes?["com.example.tag"] == Array("a value".utf8))
    }

    @Test(arguments: fixtures)
    func matchesTheReferenceTools(fixture: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path(fixture))
        defer { file.close() }
        let extracted = try await extract(file, in: directory)
        for row in Self.rows where row.fixture == fixture {
            // uudecode decodes only the first file of an input: the rest are checked in `severalFiles`.
            let item = try #require(extracted.items[row.name], "\(fixture): no \(readable(row.name)) (\(row.tool)); have \(extracted.items.keys.map(readable))")
            // Byte for byte: `String`'s `==` (and a dictionary's lookup) treats composed and decomposed forms as one.
            #expect(extracted.summary.names.contains { Array($0.utf8) == Array(row.name.utf8) }, "\(fixture): \(row.tool)'s name's bytes")
            #expect(try item.contents == (row.data()), "\(fixture) \(row.tool): data")
            #expect((item.attributes?["com.apple.ResourceFork"] ?? []) == row.resourceFork(), "\(fixture) \(row.tool): resource fork")
            let finderInfo = item.attributes?["com.apple.FinderInfo"]
            switch row.tool {
            case "apple":
                #expect(finderInfo == row.finderInfo, "\(fixture): Finder info \(hex(finderInfo ?? [])) against Apple's \(hex(row.finderInfo ?? []))")
                if fixture.hasSuffix(".bin") || fixture.hasPrefix("applesingle2") || fixture == "applesingle-data-only.as" {
                    #expect(extracted.creation[row.name] == row.birth, "\(fixture): creation")
                }
                if fixture.hasPrefix("applesingle2") || fixture == "applesingle-data-only.as" {
                    #expect(item.modification?.seconds == row.modification, "\(fixture): modification")
                }
            case "unar":
                // Type and creator; the flags and the rest differ (above).
                #expect(finderInfo.map { Array($0.prefix(8)) } == row.finderInfo.map { Array($0.prefix(8)) }, "\(fixture): type and creator")
                if fixture.hasSuffix(".bin") || fixture.hasSuffix(".as") || fixture == "appledouble2" {
                    #expect(item.modification?.seconds == row.modification, "\(fixture): modification")
                    #expect(extracted.creation[row.name] == row.birth, "\(fixture): creation")
                }
            case "uudecode":
                #expect(item.mode & 0o777 == row.mode, "\(fixture): mode \(String(item.mode, radix: 8)) against \(String(row.mode, radix: 8))")
            default:
                Issue.record("unknown tool \(row.tool)")
            }
        }
    }

    /// The fixtures no reference tool reads, against the data the others decode to.
    @Test(arguments: ["sample-base64-cr.uu", "multi-junk-begin.uu", "applesingle2-spec.as", "applesingle1.as"])
    func decodesWhatAReferenceRefuses(fixture: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path(fixture))
        defer { file.close() }
        let extracted = try await extract(file, in: directory)
        let sample = try #require(Self.rows.first { $0.fixture == "sample.uu" }).data()
        let named = fixture.hasSuffix(".uu") ? "Read Me.txt" : try #require(Self.rows.first { $0.fixture == "applesingle2.as" }).name
        #expect(extracted.items[named]?.contents == sample, "\(fixture): \(extracted.items.keys.map(readable))")
        if fixture == "applesingle1.as" {
            // Version 1's dates: since 1904, local time (Apple's tool leaves them at 2000-01-01).
            let macBinary = try #require(Self.rows.first { $0.fixture == "macbinary3.bin" && $0.tool == "unar" })
            #expect(extracted.creation[named] == macBinary.birth)
            #expect(extracted.items[named]?.modification?.seconds == macBinary.modification)
        }
    }

    /// Several files in one input, with text around them, uuencoded and Base64: each as uudecode decodes it alone.
    @Test(arguments: ["multi.uu", "multi-junk-begin.uu"])
    func severalFiles(fixture: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path(fixture))
        defer { file.close() }
        #expect(file.format == .uuencode)
        #expect(file.files.map(\.name) == ["Read Me.txt", "tool.sh", "second.txt", "empty.txt"])
        let extracted = try await extract(file, in: directory)
        #expect(extracted.summary.names == ["Read Me.txt", "tool.sh", "second.txt", "empty.txt"])
        let sample = try #require(Self.rows.first { $0.fixture == "sample.uu" })
        let tool = try #require(Self.rows.first { $0.fixture == "tool.uu" })
        #expect(try extracted.items["Read Me.txt"]?.contents == (sample.data()))
        #expect(try extracted.items["second.txt"]?.contents == (sample.data()))
        #expect(try extracted.items["tool.sh"]?.contents == (tool.data()))
        #expect(extracted.items["tool.sh"].map { $0.mode & 0o777 } == tool.mode)
        #expect(extracted.items["empty.txt"]?.contents == [])
        let verified = try await file.verify()
        #expect(verified.fileCount == 4)
        #expect(verified.dataForkBytes == 5566 + 18 + 5566 + 0)
    }

    /// Archive Utility's naming: a uuencoded input's one file after the input, its mode not applied (Archive Utility
    /// runs `uudecode -p`; measured: `sample.uu` made `sample`, 0644).
    @Test func archiveUtilityNaming() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path("sample.uu"))
        defer { file.close() }
        var options = MacEncodingOptions()
        options.archiveUtility = true
        let extracted = try await extract(file, in: directory, options: options)
        #expect(Array(extracted.items.keys) == ["sample"])
        #expect(extracted.items["sample"].map { $0.mode & 0o777 } == 0o644 & ~Self.umask)
    }

    static let umask: UInt16 = {
        let mask = Darwin.umask(0o022)
        _ = Darwin.umask(mask)
        return UInt16(mask)
    }()

    /// The headers as `files` lists them.
    @Test func listsTheFiles() throws {
        let file = try MacEncodedFile(path: Fixtures.path("macbinary3.bin"))
        defer { file.close() }
        #expect(file.format == .macBinary(version: 3))
        let item = try #require(file.files.first)
        #expect(readable(item.name) == "Read Me café •")
        #expect(item.storedName == Array("Read Me caf".utf8) + [0x8E, 0x20, 0xA5])
        #expect(item.dataForkSize == 5566 && item.resourceForkSize == 376)
        #expect(item.type?.description == "TEXT" && item.creator?.description == "ttxt")
        // Apple's tool keeps none of 0x0100 (`kHasBeenInited`).
        #expect(item.finderInfo?.flags == 0)

        let binHex = try MacEncodedFile(path: Fixtures.path("binhex.hqx"))
        defer { binHex.close() }
        #expect(binHex.format == .binHex)
        #expect(binHex.files.first?.dataForkSize == 5566 && binHex.files.first?.resourceForkSize == 376)
        #expect(binHex.files.first?.creationDate == nil)

        let base64 = try MacEncodedFile(path: Fixtures.path("sample-base64.uu"))
        defer { base64.close() }
        #expect(base64.format == .base64)
        #expect(base64.files.first?.mode == 0o640 && base64.files.first?.dataForkSize == nil)
    }
}
