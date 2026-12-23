import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// Self-extractors: 7z, RAR, and ZIP archives after a Windows program's sections, or after another program.
@Suite(.diskLifetimes) struct SelfExtractorTests {
    /// A Windows program of one section holding one byte, then `overlay`.
    static func windowsProgram(overlay: [UInt8]) -> [UInt8] {
        func little(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let optionalSize = 224, sectionAt = 0x40 + 24 + optionalSize + 40
        var bytes = Array("MZ".utf8) + [UInt8](repeating: 0, count: 58) + little(0x40, 4)
        bytes += Array("PE\0\0".utf8) + little(0x14C, 2) + little(1, 2) + [UInt8](repeating: 0, count: 12) + little(optionalSize, 2) + little(0, 2)
        bytes += little(0x10B, 2) + [UInt8](repeating: 0, count: optionalSize - 2)
        bytes += Array(".text\0\0\0".utf8) + little(1, 4) + little(0x1000, 4) + little(1, 4) + little(sectionAt, 4) + [UInt8](repeating: 0, count: 16)
        return bytes + [0] + overlay
    }

    /// A program that isn't a Windows one: MS-DOS's header and some code.
    static func dosProgram(overlay: [UInt8]) -> [UInt8] {
        Array("MZ".utf8) + [UInt8](repeating: 0x90, count: 3_000) + overlay
    }

    /// A ZIP of `one.txt`, made by Info-ZIP.
    static func zip(in directory: URL) throws -> [UInt8] {
        try Data("one".utf8).write(to: directory.appending(path: "one.txt"))
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/zip")
        process.arguments = ["-q", "-0", "made.zip", "one.txt"]
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try Array(Data(contentsOf: directory.appending(path: "made.zip")))
    }

    /// A 7z archive after each kind of program, an installer's text between them, and programs that only hold a signature.
    @Test(.enabled(if: (try? TestData.file(set: "native7z-formats", name: "lzma2.7z")) != nil, "Tools/test-data fetch native7z-formats")) func sevenZip() async throws {
        let directory = try TemporaryDirectory()
        let bytes = try Array(Data(contentsOf: TestData.file(set: "native7z-formats", name: "lzma2.7z")))
        let plain = try Archive.open(FilePath(TestData.file(set: "native7z-formats", name: "lzma2.7z").path(percentEncoded: false)))
        defer { plain.close() }
        let names = try await plain.catalog().map(\.path.description)
        let text = Array(";!@Install@!UTF-8!\nTitle=\"7z\"\n;!@InstallEnd@!".utf8)
        let elf = [0x7F] + Array("ELF".utf8) + [UInt8](repeating: 0x37, count: 5_000)
        let machO: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE] + [UInt8](repeating: 0, count: 9_000)
        // The program holds the signature too, as 7-Zip's own code does: only one with a header that checks counts.
        let signature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
        let programs: [(String, [UInt8])] = [
            ("a.exe", Self.windowsProgram(overlay: bytes)), ("b.exe", Self.windowsProgram(overlay: text + bytes)),
            ("c", elf + signature + elf + bytes), ("d.run", machO + bytes), ("e.sfx", [UInt8](repeating: 0, count: 100) + bytes),
        ]
        for (name, program) in programs {
            let url = directory.url.appending(path: name), path = FilePath(url.path(percentEncoded: false))
            try Data(program).write(to: url)
            #expect(try ArchiveFormat(detecting: path) == .sevenZip, "\(name)")
            let archive = try Archive.open(path)
            defer { archive.close() }
            #expect(try await archive.catalog().map(\.path.description) == names, "\(name)")
            #expect(try await archive.verify().isEmpty, "\(name)")
        }
        for (name, program) in [("f", elf + signature + elf), ("g.exe", Self.windowsProgram(overlay: text + signature)), ("h", machO)] {
            let url = directory.url.appending(path: name)
            try Data(program).write(to: url)
            #expect(try ArchiveFormat(detecting: FilePath(url.path(percentEncoded: false))) == nil, "\(name)")
        }
    }

    @Test func rarAndZip() async throws {
        let directory = try TemporaryDirectory()
        let url = directory.url.appending(path: "setup.exe"), path = FilePath(url.path(percentEncoded: false))
        let archives: [(ArchiveFormat, [UInt8])] = try [(.rar, ArchiveProblemTests.rar5(endBlock: true)), (.zip, Self.zip(in: directory.url))]
        for (format, bytes) in archives {
            for program in [Self.windowsProgram(overlay: bytes), Self.dosProgram(overlay: bytes)] {
                try Data(program).write(to: url)
                #expect(try ArchiveFormat(detecting: path) == format)
                let archive = try Archive.open(path)
                defer { archive.close() }
                #expect(try await archive.verify().isEmpty)
                #expect(try await archive.catalog().map(\.path.description) == ["one.txt"])
            }
        }
        // Programs with nothing in them, and with only a signature's bytes.
        for program in [
            Self.windowsProgram(overlay: [1, 2, 3]), Self.dosProgram(overlay: []), Self.dosProgram(overlay: Array("Rar!\u{1A}\u{07}\u{01}\0 no headers".utf8)),
            Self.dosProgram(overlay: Array("PK\u{05}\u{06}".utf8) + [UInt8](repeating: 0, count: 18)),
        ] {
            try Data(program).write(to: url)
            #expect(try ArchiveFormat(detecting: path) == nil)
        }
    }
}
