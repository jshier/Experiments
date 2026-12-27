import Bytes
import BytesAsync
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Packages made here, a byte at a time where it matters: cpio streams, in every form a payload has, in a XAR archive.
enum PackageBuilder {
    /// An odc entry.
    static func entry(_ name: String, mode: Int = 0o100644, inode: Int = 0, links: Int = 1, data: [UInt8] = []) -> [UInt8] {
        func octal(_ value: Int, _ width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: width - digits.count) + digits
        }
        let header = "070707" + octal(0, 6) + octal(inode, 6) + octal(mode, 6) + octal(0, 6) + octal(0, 6) + octal(links, 6) + octal(0, 6)
            + octal(1_700_000_000, 11) + octal(name.utf8.count + 1, 6) + octal(data.count, 11)
        return Array(header.utf8) + Array(name.utf8) + [0] + data
    }

    static let trailer = entry("TRAILER!!!", mode: 0)

    /// A component's payload: `f` and `g`, hard links with inode 1, and a folder, as `pkgbuild` numbers every component.
    static func payload(_ contents: String, rootMode: Int = 0o755) -> [UInt8] {
        entry(".", mode: 0o040000 | rootMode) + entry("./d", mode: 0o040755)
            + entry("./d/f", inode: 1, links: 2, data: Array(contents.utf8)) + entry("./g", inode: 1, links: 2, data: Array(contents.utf8)) + trailer
    }

    /// The forms a payload comes in.
    enum Form: String, CaseIterable, Sendable {
        case plain, gzip, pbzx, pbze, stored

        func encode(_ bytes: [UInt8]) throws -> [UInt8] {
            switch self {
            case .plain: return bytes
            case .gzip: return try gzipped(bytes)
            case .pbzx: return NativeAEATests.pbzx(bytes, blockSize: 512)
            // Blocks stored as they are are in any letter's stream.
            case .stored: return NativeAEATests.pbzx(bytes, blockSize: 100, store: true)
            case .pbze:
                var stream = NativeAEATests.pbzx(bytes, blockSize: 1 << 16, store: true)
                stream[3] = UInt8(ascii: "e")
                return stream
            }
        }
    }

    static func gzipped(_ bytes: [UInt8]) throws -> [UInt8] {
        var compressor = try Compressor(for: .deflate(.gzip))
        return try compressor.compressAll(bytes.span.bytes)
    }

    /// A member of the XAR archive: a file (its data's SHA-1 as given, or its own), or a folder of others.
    indirect enum Member {
        case file(String, [UInt8], checksum: String? = nil, encoding: String = "application/octet-stream", mode: String? = nil)
        case folder(String, mode: String = "0700", [Member])
    }

    static func archive(_ members: [Member]) throws -> [UInt8] {
        var heap = [UInt8](repeating: 0, count: 20), id = 0
        func xml(_ member: Member) -> String {
            id += 1
            switch member {
            case let .file(name, data, checksum, encoding, mode):
                let offset = heap.count
                heap += data
                let digest = checksum ?? sha1(data)
                return "<file id=\"\(id)\"><name>\(name)</name><type>file</type>\(mode.map { "<mode>\($0)</mode>" } ?? "")<data>"
                    + "<archived-checksum style=\"sha1\">\(digest)</archived-checksum><extracted-checksum style=\"sha1\">\(digest)</extracted-checksum>"
                    + "<encoding style=\"\(encoding)\"/><size>\(data.count)</size><offset>\(offset)</offset><length>\(data.count)</length></data></file>"
            case let .folder(name, mode, members):
                return "<file id=\"\(id)\"><name>\(name)</name><type>directory</type><mode>\(mode)</mode><mtime>1970-01-01T00:00:00Z</mtime>"
                    + members.map(xml).joined() + "</file>"
            }
        }
        let files = members.map(xml).joined()
        return try XARForgeryTests.archive(files, heap: Array(heap.dropFirst(20)))
    }

    static func sha1(_ bytes: [UInt8]) -> String {
        [UInt8](copying: SHA1.hash(bytes.span.bytes).span.bytes).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    static func write(_ members: [Member], to directory: TemporaryDirectory, name: String = "P.pkg") throws -> FilePath {
        let url = directory.path(name)
        try Data(archive(members)).write(to: url)
        return FilePath(url.path(percentEncoded: false))
    }
}

/// `InstallerPackage`: what of a XAR archive is a payload, and each payload's archive. (The whole package through the archive layer is
/// NativeArchives' `InstallerPackageArchiveTests`.)
@Suite(.diskLifetimes) struct InstallerPackageTests {
    typealias Member = PackageBuilder.Member

    static let info = Member.file("PackageInfo", Array("<pkg-info/>".utf8))

    static func names(_ package: InstallerPackage) -> [String] {
        package.payloads.map { String(decoding: $0.folder, as: UTF8.self) }
    }

    /// Payloads are the files of a component, beside its `PackageInfo`: not the `Scripts` a product keeps among its resources.
    @Test func findsPayloadsBesideAPackageInfo() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let payload = PackageBuilder.payload("a")
        let package = try InstallerPackage(path: PackageBuilder.write([
            .file("Distribution", Array("<x/>".utf8)),
            .folder("Resources", [.file("Scripts", Array("notes".utf8)), .file("Payload", Array("notes".utf8), mode: "0600")]),
            .folder("A.pkg", [Self.info, .file("Payload", payload), .file("Scripts", payload), .file("Bom", [1])]),
            .folder("B.pkg", [.file("LargeSegmentedPayload", payload), Self.info]),
            .folder("C.pkg", [Self.info]),
        ], to: directory))
        defer { package.close() }
        #expect(Self.names(package) == ["A.pkg/Payload", "A.pkg/Scripts", "B.pkg/LargeSegmentedPayload"])
        let members = Dictionary(uniqueKeysWithValues: package.members.entries.map { ($0.path, $0) })
        #expect(members["A.pkg/Payload"]?.kind == .directory)
        #expect(members["Resources/Scripts"]?.kind == .file)
        #expect(members["Resources/Payload"]?.mode == 0o600)
        #expect(members["Distribution"]?.mode == 0o644)
        #expect(members["A.pkg"]?.mode == 0o755)
        #expect(members["A.pkg"]?.modificationTime == nil)
    }

    /// Every form, extracted: links within the component, the root's mode on the folder.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: PackageBuilder.Form.allCases)
    func readsEveryForm(_ form: PackageBuilder.Form) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let package = try InstallerPackage(path: PackageBuilder.write([Self.info, .file("Payload", form.encode(PackageBuilder.payload("hello", rootMode: 0o700)))], to: directory))
        defer { package.close() }
        let archive = try #require(package.payloads.first).archive.get()
        let out = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { out.close() }
        var options = AEAExtractionOptions()
        options.restoresDestinationMetadata = true
        let statistics = try await archive.extract(into: out, options: options)
        #expect(statistics.unreleasedBuffers == 0)
        let tree = try readTree(directory.path("out"))
        #expect(tree["d/f"]?.contents == Array("hello".utf8))
        #expect(tree["g"]?.contents == Array("hello".utf8))
        var info = stat()
        #expect(stat(directory.path("out/g").path(percentEncoded: false), &info) == 0 && info.st_nlink == 2)
        #expect(stat(directory.path("out").path(percentEncoded: false), &info) == 0 && info.st_mode & 0o7777 == 0o700)
        #expect(try await archive.verify().files == 2)
    }

    /// The checksum the table of contents gives a payload, which decodes well: extracting and verifying both fail on it, unless told
    /// not to check; a selection isn't held to it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func checksThePayloadsChecksum() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let package = try InstallerPackage(path: PackageBuilder.write([
            Self.info, .file("Payload", PackageBuilder.payload("hello"), checksum: String(repeating: "0", count: 40)),
        ], to: directory))
        defer { package.close() }
        let archive = try #require(package.payloads.first).archive.get()
        let failure = AEAError.authenticationFailed("the checksum of Payload")
        await #expect(throws: failure) { _ = try await archive.verify() }
        let out = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { out.close() }
        await #expect(throws: failure) { _ = try await archive.extract(into: out) }
        var options = AEAReadOptions()
        options.verifyChecksums = false
        #expect(try await archive.verify(options: options).files == 2)
    }

    /// What isn't a payload this reads fails alone: compressed by the XAR archive too, no cpio, a second of one name.
    @Test func payloadsThatCantBeReadFailAlone() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let payload = PackageBuilder.payload("a")
        let package = try InstallerPackage(path: PackageBuilder.write([
            .folder("A.pkg", [Self.info, .file("Payload", payload, encoding: "application/x-gzip")]),
            .folder("B.pkg", [Self.info, .file("Payload", Array("not an archive at all, but longer than a magic".utf8))]),
            .folder("C.pkg", [Self.info, .file("Payload", payload), .file("Payload", payload)]),
        ], to: directory))
        defer { package.close() }
        let opened = package.payloads.map { (try? $0.archive.get()) != nil }
        #expect(opened == [false, false, true, false])
        guard case let .failure(.unsupportedArchive(what)) = package.payloads[0].archive else {
            Issue.record("\(package.payloads[0].archive)")
            return
        }
        #expect(what.contains("A.pkg/Payload"))
    }

    /// Cut anywhere, a package throws or its payload does: never a trap, never a clean end.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [PackageBuilder.Form.plain, .gzip, .pbzx])
    func failsCutAnywhere(_ form: PackageBuilder.Form) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let whole = try PackageBuilder.archive([Self.info, .file("Payload", form.encode(PackageBuilder.payload("hello")))])
        for count in stride(from: 0, to: whole.count, by: 7) {
            let url = directory.path("cut-\(count).pkg")
            try Data(whole.prefix(count)).write(to: url)
            await #expect(throws: (any Error).self, "cut at \(count)") {
                let package = try InstallerPackage(path: FilePath(url.path(percentEncoded: false)))
                defer { package.close() }
                let failures = try await package.members.verify()
                if let failure = failures.first { throw failure }
                _ = try await #require(package.payloads.first).archive.get().verify()
            }
        }
    }

    /// A file over the member size (1 GiB in life, 1,000 bytes here): its members are one file, whole ones and a shorter last, one
    /// that ends with a whole one, and a hard link's second name, whose members come again.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: PackageBuilder.Form.allCases)
    func joinsALargeFilesMembers(_ form: PackageBuilder.Form) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 1_000
        func members(_ name: String, _ data: [UInt8], inode: Int, links: Int = 1) -> [UInt8] {
            stride(from: 0, to: data.count, by: size).flatMap {
                // (`pkgbuild` gives each member an inode of its own, but for a hard-linked file's.)
                PackageBuilder.entry(name, inode: links > 1 ? inode : inode + $0 / size, links: links, data: Array(data[$0..<min($0 + size, data.count)]))
            }
        }
        let long = SampleBytes.random(3_456), even = SampleBytes.random(2_000), linked = SampleBytes.random(2_500), last = SampleBytes.random(3_000)
        let cpio = PackageBuilder.entry(".", mode: 0o040755) + members("./long", long, inode: 1) + members("./even", even, inode: 10)
            + PackageBuilder.entry("./small", inode: 20, data: [7]) + members("./l1", linked, inode: 30, links: 2) + members("./l2", linked, inode: 30, links: 2)
            + members("./last", last, inode: 40) + PackageBuilder.trailer
        let path = try PackageBuilder.write([Self.info, .file("LargeSegmentedPayload", form.encode(cpio))], to: directory)
        let package = try InstallerPackage(file: InputFile(path), mapping: MappedFile(path: path), path: path, largeMemberSize: size)
        defer { package.close() }
        let archive = try #require(package.payloads.first).archive.get()
        let out = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { out.close() }
        var options = AEAExtractionOptions()
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let statistics = try await archive.extract(into: out, options: options)
        #expect(statistics.unreleasedBuffers == 0)
        let written = long.count + even.count + 1 + linked.count + last.count
        #expect(progress.bytes == written)
        #expect(progress.expectedBytes == written)
        #expect(progress.entries == progress.expectedEntries)
        let expected = ["long": long, "even": even, "small": [7], "l1": linked, "l2": linked, "last": last]
        let tree = try readTree(directory.path("out"))
        for (name, bytes) in expected {
            #expect(tree[name]?.contents == bytes, "\(name)")
        }
        // Read by a walk, and by the places it gave.
        var names: [String] = [], given: [String: [UInt8]] = [:], locations: [StreamEntryLocation] = [], current = ""
        _ = try await archive.readContents(selecting: { header, bytes in
            names.append(String(decoding: [UInt8](copying: bytes.extracting(header.path)), as: UTF8.self))
            if header.kind == .file { locations.append(header.location) }
            return .read
        }, begin: { current = names[$0.index]
            return .continue
        }, piece: { given[current, default: []].append(copying: $0)
            return .continue
        }, end: { _, _ in .continue })
        #expect(names == ["", "long", "even", "small", "l1", "l2", "last"])
        #expect(given == expected)
        var read: [[UInt8]] = []
        _ = try await archive.readContents(at: locations, begin: { _ in
            read.append([])
            return .continue
        }, piece: { read[read.count - 1].append(copying: $0)
            return .continue
        }, end: { _, _ in .continue })
        #expect(read == [long, even, [7], linked, linked, last])
    }

    /// A file in several members whose first name, the one with the data, a filter refuses: made whole at its later names, which
    /// have none (`pkgbuild` gives every name the data; cpio doesn't ask for it). One to four members, ending within one
    /// and with a whole one, one and two later names selected, stored plain and with compression asked for.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: PackageBuilder.Form.allCases)
    func makesALargeFileAtItsLaterNames(_ form: PackageBuilder.Form) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 1_000
        for (index, count) in [999, 1_000, 1_001, 1_999, 2_000, 2_001, 2_500, 3_000, 3_456, 4_000].enumerated() {
            // Compressible, so that a file which should be compressed would be.
            let data = (0..<count).map { UInt8(truncatingIfNeeded: $0 / 7) }
            let cpio = PackageBuilder.entry(".", mode: 0o040755)
                + stride(from: 0, to: count, by: size).flatMap {
                    PackageBuilder.entry("./a", inode: 1, links: 3, data: Array(data[$0..<min($0 + size, count)]))
                }
                + PackageBuilder.entry("./b", inode: 1, links: 3) + PackageBuilder.entry("./c", inode: 1, links: 3)
                + PackageBuilder.entry("./last", inode: 2, data: [7]) + PackageBuilder.trailer
            let package = try PackageBuilder.write([Self.info, .file("LargeSegmentedPayload", form.encode(cpio))], to: directory)
            for (names, mode) in [(["b"], DiskCompressionMode.archived), (["c", "last"], .none), (["b", "c"], .archived), (["b", "c"], .compressed(.lzfse))] {
                let label = "\(count) bytes, \(names), \(mode)"
                let opened = try InstallerPackage(file: InputFile(package), mapping: MappedFile(path: package), path: package, largeMemberSize: size)
                defer { opened.close() }
                let archive = try #require(opened.payloads.first).archive.get()
                let name = "out-\(index)-\(names.count)-\(mode.rawValue)-\(names[0])"
                let out = try Destination(FilePath(directory.path(name).path(percentEncoded: false)))
                defer { out.close() }
                var options = AEAExtractionOptions()
                let progress = ExtractionProgress()
                options.disk.progress = progress
                options.diskCompression = mode
                options.filter = RecordingFilter { path, _, _ in names.contains(path) }
                let statistics = try await archive.extract(into: out, options: options)
                let tree = try readTree(directory.path(name))
                for name in names {
                    let expected = name == "last" ? [7] : data
                    #expect(tree[name]?.contents == expected, "\(label), \(name)")
                }
                #expect(tree.keys.filter { !$0.isEmpty && $0 != "." }.count == names.count, "\(label)")
                let written = count + (names.contains("last") ? 1 : 0)
                #expect(statistics.fileBytes == written, "\(label)")
                #expect(progress.expectedBytes == written, "\(label)")
                #expect(progress.bytes == written, "\(label)")
                #expect(progress.entries == progress.expectedEntries, "\(label)")
                #expect(statistics.unreleasedBuffers == 0, "\(label)")
            }
        }
    }
}
