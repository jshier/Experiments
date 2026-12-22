import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeZip
import Testing

/// Names that are neither UTF-8 nor given in Unicode: code page 932 in an archive that looks Japanese, else 437.
@Suite(.diskLifetimes) struct NameTests {
    /// `text` in code page 932.
    static func japanese(_ text: String) -> [UInt8] {
        text.unicodeScalars.flatMap { codes[$0]! }
    }

    private static let codes: [Unicode.Scalar: [UInt8]] = {
        var codes: [Unicode.Scalar: [UInt8]] = [:]
        for lead in UInt8.min...UInt8.max {
            if let scalar = CodePage932.scalar(lead) { codes[scalar] = [lead] }
            for trail in UInt8.min...UInt8.max {
                if let scalar = CodePage932.scalar(lead: lead, trail: trail), codes[scalar] == nil { codes[scalar] = [lead, trail] }
            }
        }
        return codes
    }()

    /// `text` in code page 437.
    static func dos(_ text: String) throws -> [UInt8] {
        try text.unicodeScalars.map { scalar in
            try #require((UInt8.min...UInt8.max).first { CodePage437.string([$0].span) == String(scalar) }, "\(scalar)")
        }
    }

    static func entry(_ stored: [UInt8], host: Int = 0, extra: [UInt8] = []) -> HostileSizeTests.Entry {
        HostileSizeTests.Entry(name: "", data: Array("contents".utf8), extra: extra, storedName: stored, host: host)
    }

    static func open(_ entries: [HostileSizeTests.Entry], comment: [UInt8] = [], in directory: TemporaryDirectory) throws -> ZipArchive {
        try ZipArchive(url: HostileSizeTests.archive(entries, comment: comment, in: directory.url))
    }

    /// Folders' separators found after decoding (half of `表`, `ソ`, and `予` is a backslash), an entry each from Windows and
    /// Unix, beside names in ASCII and UTF-8.
    @Test func japaneseNames() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { directory.remove() }
        let names = ["日本語のファイル.txt", "写真/夏休み.jpg", "予定表/ソース表", "plain.txt"]
        let archive = try Self.open(
            names.map { Self.entry(Self.japanese($0.replacing("/", with: "\\"))) } + [
                Self.entry(Self.japanese("写真/海.jpg"), host: 3), Self.entry(Array("dir\\é.txt".utf8)), Self.entry(Self.japanese("空のフォルダ\\")),
            ],
            comment: Self.japanese("コメント表"), in: directory
        )
        #expect(archive.entries.map(\.path) == names + ["写真/海.jpg", "dir/é.txt", "空のフォルダ/"])
        // A name that ends in `表` isn't a folder's.
        #expect(archive.entries.map(\.kind) == [.file, .file, .file, .file, .file, .file, .directory])
        #expect(archive.comment == "コメント表")
        #expect(try await archive.verify().isEmpty)
        let target = directory.path("out")
        try await archive.extract(to: FilePath(target.path(percentEncoded: false)))
        let tree = try readTree(target, including: [])
        #expect(Set(names).isSubset(of: tree.keys.map(\.precomposedStringWithCanonicalMapping)), "\(tree.keys)")
    }

    /// A name its Unicode path field gives is that one, whatever the others are.
    @Test func unicodeFieldsWin() throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { directory.remove() }
        let stored = Self.japanese("写真表.jpg")
        var field: [UInt8] = [1]
        field.append(CRC32.checksum(stored.span.bytes), as: Byte4.self, .littleEndian)
        let extra = HostileSizeTests.extraField(0x7075, field + Array("photo-é.jpg".utf8))
        let archive = try Self.open([Self.entry(stored, extra: extra), Self.entry(Self.japanese("夏休み表.jpg"))], in: directory)
        #expect(archive.entries.map(\.path) == ["photo-é.jpg", "夏休み表.jpg"])
    }

    /// European names stay code page 437's, one alone or many together; so does everything in an archive with a name that
    /// code page 932 can't be.
    @Test func europeanNames() throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { directory.remove() }
        let names = [
            "référence.txt", "Télévision.txt", "créées.doc", "Noël", "hôtel", "déjà vu", "für.txt", "Größe.txt", "Übergrößenträger",
            "Müller", "Lösungsschlüssel", "año.txt", "canción", "Ñandú", "blåbærgr", "smörgåsbord", "åäö.txt", "Räksmörgås", "élève",
        ]
        for name in names {
            #expect(try Self.open([Self.entry(Self.dos(name))], in: directory).entries.map(\.path) == [name])
        }
        #expect(try Self.open(names.map { try Self.entry(Self.dos($0)) }, comment: Self.dos("été"), in: directory).entries.map(\.path) == names)
        // `ÿ` alone (0x98), then a byte no character of code page 932 starts with.
        let mixed = try Self.open([Self.entry(Self.japanese("日本語")), Self.entry([0xFF, 0x61])], in: directory)
        #expect(mixed.entries.map(\.path) == [CodePage437.string(Self.japanese("日本語").span), "\u{A0}a"])
    }

    /// A split archive's names, wherever it's cut: in a name, between the directory's entries, in the comment.
    @Test func splitSets() throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { directory.remove() }
        let names = ["日本語のファイル.txt", "写真/夏休み.jpg", "予定表/ソース表"]
        let url = try HostileSizeTests.archive(
            names.map { Self.entry(Self.japanese($0.replacing("/", with: "\\"))) }, comment: Self.japanese("コメント表"), in: directory.url
        )
        let path = FilePath(url.path(percentEncoded: false))
        let file = try MappedFile(path: path)
        for cut in 1..<file.count {
            let parts = MappedParts([.init(file: file, range: 0..<cut), .init(file: file, range: cut..<file.count)])
            let archive = try ZipArchive(parts: parts, path: path)
            #expect(archive.entries.map(\.path) == names, "cut at \(cut)")
            #expect(archive.comment == "コメント表", "cut at \(cut)")
        }
    }

    /// The names unar finds in the same archives, whole and split in files.
    @Test(.tools("lsar"), arguments: [false, true]) func unarAgrees(isSplit: Bool) throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { directory.remove() }
        let names = [
            "日本語のファイル.txt", "写真/夏休み.jpg", "予定表/ソース表.doc", "ファイル一覧.txt", "会議の議事録（平成十年）.txt", "ﾃｽﾄ/データ.csv", "readme.txt",
        ]
        let url = try HostileSizeTests.archive(names.map { Self.entry(Self.japanese($0), host: 3) }, in: directory.url)
        var opened = url
        if isSplit {
            let bytes = try Data(contentsOf: url)
            for (part, start) in stride(from: 0, to: bytes.count, by: 300).enumerated() {
                let name = "set.zip.00\(part + 1)"
                try bytes[start..<min(start + 300, bytes.count)].write(to: directory.path(name))
            }
            opened = directory.path("set.zip.001")
        }
        #expect(try ZipArchive(url: opened).entries.map(\.path) == names)
        struct Listing: Decodable {
            struct Item: Decodable { let XADFileName: String }
            let lsarContents: [Item]
        }
        let listing = try ExternalTool.output(#require(ExternalTool.locate("lsar")), ["-j", opened.path(percentEncoded: false)])
        #expect(try JSONDecoder().decode(Listing.self, from: Data(listing)).lsarContents.map(\.XADFileName) == names)
    }
}
