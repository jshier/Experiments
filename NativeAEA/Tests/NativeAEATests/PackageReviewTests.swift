import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import Testing

/// Packages built here, and real ones with bytes changed: what a code review of the package readers found
/// (2026-12-22).
@Suite(.diskLifetimes) struct PackageReviewTests {
    /// One ustar entry: a file, or a hard link to `link`.
    static func tarEntry(_ name: String, _ data: [UInt8] = [], link: String? = nil) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            header.replaceSubrange(offset..<(offset + text.utf8.count), with: text.utf8)
        }
        func octal(_ value: Int, _ width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: width - digits.count) + digits
        }
        put(name, at: 0)
        put("0000644", at: 100)
        put(octal(data.count, 11), at: 124)
        put(octal(1_577_970_245, 11), at: 136)
        put("        ", at: 148)
        put(link == nil ? "0" : "1", at: 156)
        if let link { put(link, at: 157) }
        put("ustar", at: 257)
        put("00", at: 263)
        put(octal(header.reduce(0) { $0 + Int($1) }, 6) + "\0 ", at: 148)
        return header + data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
    }

    static func deb(control: [[UInt8]], data: [[UInt8]]) -> [UInt8] {
        let end = [UInt8](repeating: 0, count: 1024)
        return ArTests.archive([
            ArTests.member("debian-binary", Array("2.0\n".utf8)),
            ArTests.member("control.tar", control.flatMap(\.self) + end),
            ArTests.member("data.tar", data.flatMap(\.self) + end),
        ])
    }

    /// `bytes` in a file of a temporary directory, given to `body` with the directory.
    @discardableResult
    static func withFile<R>(_ bytes: [UInt8], _ name: String, _ body: (FilePath, URL) async throws -> R) async throws -> R {
        let directory = try TemporaryDirectory(prefix: "PackageReviewTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: name)
        try Data(bytes).write(to: file)
        return try await body(FilePath(file.path(percentEncoded: false)), directory.url)
    }

    static func extract(_ package: DebianPackage, into directory: URL, filter: any EntryFilter? = nil) async throws {
        let destination = try Destination(FilePath(directory.path(percentEncoded: false)))
        defer { destination.close() }
        var options = AEAExtractionOptions()
        options.filter = filter
        try await package.extract(into: destination, options: options)
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [["DEBIAN/postinst"], ["DEBIAN/postinst", "a"]])
    func aSelectedHardLinkIntoTheControlFiles(_ paths: [String]) async throws {
        let bytes = Self.deb(
            control: [Self.tarEntry("preinst", Array("#!/bin/sh\n".utf8)), Self.tarEntry("postinst", link: "preinst")],
            data: [Self.tarEntry("a", [1, 2, 3])]
        )
        try await Self.withFile(bytes, "lnk.deb") { path, directory in
            let package = try DebianPackage(path: path)
            defer { package.close() }
            let out = directory.appending(path: "out")
            try await Self.extract(package, into: out, filter: Paths(paths))
            #expect(try Data(contentsOf: out.appending(path: "DEBIAN/postinst")) == Data("#!/bin/sh\n".utf8))
            #expect(!FileManager.default.fileExists(atPath: out.appending(path: "DEBIAN/preinst").path(percentEncoded: false)))
        }
    }

    /// Data reaching into `DEBIAN`, by an entry or by a hard link: `test` and extraction refuse it, as `dpkg-deb` does.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [
        tarEntry("x", link: "DEBIAN/control"), tarEntry("x", link: "./DEBIAN/control"), tarEntry("DEBIAN/control", [9]),
    ])
    func dataInDEBIAN(_ entry: [UInt8]) async throws {
        let bytes = Self.deb(control: [Self.tarEntry("control", Array("Package: x\n".utf8))], data: [entry])
        try await Self.withFile(bytes, "in.deb") { path, directory in
            let package = try DebianPackage(path: path)
            defer { package.close() }
            for body in [
                { _ = try await package.verify() } as () async throws -> Void,
                { try await Self.extract(package, into: directory.appending(path: "out")) },
            ] {
                await #expect {
                    try await body()
                } throws: { error in
                    if case .reservedPath? = error as? AEAError { true } else { false }
                }
            }
            // A listing shows what's there.
            var paths: [String] = []
            try await package.forEachEntry { paths.append($0.path) }
            #expect(paths.count == 2)
        }
    }

    /// `debian` is `DEBIAN` to a volume that folds case, and only there.
    @Test(.ownThreads(timeLimit: .minutes(1))) func dataInDebianOfAnotherCase() async throws {
        let bytes = Self.deb(control: [Self.tarEntry("control", [1])], data: [Self.tarEntry("debian/x", [2])])
        try await Self.withFile(bytes, "case.deb") { path, directory in
            let package = try DebianPackage(path: path)
            defer { package.close() }
            let out = directory.appending(path: "out")
            let destination = try Destination(FilePath(out.path(percentEncoded: false)))
            defer { destination.close() }
            if destination.isCaseSensitive {
                try await package.extract(into: destination)
            } else {
                await #expect(throws: AEAError.reservedPath("debian/x")) { _ = try await package.extract(into: destination) }
            }
        }
    }

    @Test func arTablesAndNearSymbolTableNames() async throws {
        let bytes = ArTests.archive([
            ArTests.member("/", [1, 2], blank: true),
            ArTests.member("/<ECSYMBOLS>/", [1, 2], blank: true),
            ArTests.member("/<HYBRIDMAP>/", [1], blank: true),
            ArTests.member("#1/16", Array("__.SYMDEF_x\0\0\0\0\0".utf8) + [7]),
            ArTests.member("__.SYMDEF_64", [1]),
            ArTests.member("a", [1]),
        ])
        #expect(try await ArTests.listing(bytes) == ["__.SYMDEF_x:1", "a:1"])
    }

    @Test func aTextNamedLikeAnArchive() async throws {
        try await Self.withFile(Array(String(repeating: "text ", count: 200).utf8), "t.a") { path, _ in
            #expect(throws: AEAError.invalidArchive("not a tar, cpio, or ar archive")) { _ = try StreamArchive(path: path) }
        }
    }

    /// Tags may share their data, so a small header can claim files the walk would take much memory for.
    @Test(.ownThreads(timeLimit: .minutes(1))) func aHeaderOfMoreFilesThanItHolds() async throws {
        func word(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        let count = 1_000
        var bytes: [UInt8] = [0xED, 0xAB, 0xEE, 0xDB, 3] + [UInt8](repeating: 0, count: 91)
        let magic: [UInt8] = [0x8E, 0xAD, 0xE8, 0x01, 0, 0, 0, 0]
        bytes += magic + word(0) + word(0)
        bytes += magic + word(2) + word(count)
        bytes += word(1117) + word(8) + word(0) + word(count) // BASENAMES, all empty.
        bytes += word(5008) + word(5) + word(0) + word(count) // LONGFILESIZES: the payload is stripped.
        bytes += [UInt8](repeating: 0, count: count)
        bytes += Array("07070X00000000\0\0".utf8)
        try await Self.withFile(bytes, "many.rpm") { path, _ in
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            await #expect(throws: AEAError.invalidArchive("an RPM header of more files (1000) than it holds")) {
                _ = try await archive.forEachEntry { _ in }
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), .enabled(if: PackageFixtures.exist, "Tools/test-data fetch linux-packages"))
    func anUnreadableHeaderDigestFails() async throws {
        var bytes = try [UInt8](Data(contentsOf: PackageFixtures.url("v6-none.rpm")))
        // The signature header's SHA-256, in hex: its first digit made no digit.
        let start = try #require(Self.hexDigest(in: bytes, count: 64))
        bytes[start] = UInt8(ascii: "z")
        try await Self.withFile(bytes, "bad.rpm") { path, _ in
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            await #expect(throws: AEAError.authenticationFailed("the RPM header's SHA-256")) { _ = try await archive.verify() }
        }
    }

    /// A v6 package's SHA3-256 of the header, the only digest here.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [false, true]) func theHeadersSHA3IsChecked(isDamaged: Bool) async throws {
        func word(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        let magic: [UInt8] = [0x8E, 0xAD, 0xE8, 0x01, 0, 0, 0, 0]
        // SIZE, 0 bytes.
        let header: [UInt8] = magic + [1, 4, 1009, 4, 0, 1, 0].flatMap(word)
        var hash = SHA3_256()
        hash.update(header.span.bytes)
        let digest = hash.finalize()
        let digits = Array("0123456789abcdef".utf8)
        var text: [UInt8] = []
        for byte in [UInt8](copying: digest.span.bytes) {
            text += [digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        }
        if isDamaged { text[63] = text[63] == 0x30 ? 0x31 : 0x30 }
        var bytes: [UInt8] = [0xED, 0xAB, 0xEE, 0xDB, 4] + [UInt8](repeating: 0, count: 91)
        bytes += magic + [1, 65, 279, 6, 0, 1].flatMap(word)
        bytes += text + [0]
        bytes += [UInt8](repeating: 0, count: -(bytes.count - 96) & 7)
        // An empty cpio archive.
        bytes += header + Array("070701".utf8)
        bytes += [UInt8](repeating: 0x30, count: 88) + Array("0000000B00000000TRAILER!!!\0\0\0\0".utf8)
        try await Self.withFile(bytes, "sha3.rpm") { path, _ in
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            #expect(!archive.isHeaderUnvouched)
            if isDamaged {
                await #expect(throws: AEAError.authenticationFailed("the RPM header's SHA3-256")) { _ = try await archive.verify() }
            } else {
                try await archive.verify()
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), .enabled(if: PackageFixtures.exist, "Tools/test-data fetch linux-packages"))
    func aHeaderWithoutADigestIsSaidToBe() async throws {
        var bytes = try [UInt8](Data(contentsOf: PackageFixtures.url("v6-none.rpm")))
        // The signature's SHA-256 (273) and SHA3-256 (279) entries given other tags.
        for tag in [273, 279] {
            let entry: [UInt8] = [0, 0, UInt8(tag >> 8), UInt8(tag & 0xFF), 0, 0, 0, 6]
            let at = try #require(Self.find(entry, in: bytes))
            bytes[at + 2] = 0x7F
        }
        try await Self.withFile(bytes, "none.rpm") { path, _ in
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            try await archive.verify()
            #expect(archive.isHeaderUnvouched)
            #expect(!archive.isPayloadUnvouched)
        }
    }

    @Test(.enabled(if: PackageFixtures.exist, "Tools/test-data fetch linux-packages"))
    func aDeltaPayloadIsUnsupported() async throws {
        var bytes = try [UInt8](Data(contentsOf: PackageFixtures.url("v4-gzip.rpm")))
        let at = try #require(Self.find(Array("cpio\0".utf8), in: bytes))
        bytes.replaceSubrange(at..<(at + 4), with: "drpm".utf8)
        try await Self.withFile(bytes, "delta.rpm") { path, _ in
            #expect(throws: AEAError.unsupportedArchive("an RPM package with a drpm payload")) { _ = try StreamArchive(path: path) }
        }
    }

    static func find(_ needle: [UInt8], in bytes: [UInt8]) -> Int? {
        (0...(bytes.count - needle.count)).first { bytes[$0..<($0 + needle.count)].elementsEqual(needle) }
    }

    /// Where the first NUL-terminated string of `count` hexadecimal digits starts: after the lead, the signature's.
    static func hexDigest(in bytes: [UInt8], count: Int) -> Int? {
        var run = 0
        for index in 96..<bytes.count {
            if bytes[index] == 0, run == count { return index - count }
            run = UInt8(ascii: "0")...UInt8(ascii: "9") ~= bytes[index] || UInt8(ascii: "a")...UInt8(ascii: "f") ~= bytes[index] ? run + 1 : 0
        }
        return nil
    }
}

/// Selects these paths.
private final class Paths: EntryFilter {
    let paths: [[UInt8]]

    init(_ paths: [String]) { self.paths = paths.map { Array($0.utf8) } }

    func selects(_ path: RawSpan, kind _: FilteredEntryKind, linkTarget _: RawSpan?, ordinal _: Int) -> Bool {
        var bytes: [UInt8] = []
        bytes.append(copying: path)
        return paths.contains(bytes)
    }
}
