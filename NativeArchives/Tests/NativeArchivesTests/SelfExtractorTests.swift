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
        defer { directory.remove() }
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

    /// A ZIP after anything is one, whatever the file's name, and only a whole one whose directory and first entry are where its end record says.
    @Test func zipAfterOtherBytes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let zip = try Self.zip(in: directory.url)
        let script = Array("#!/usr/bin/env python3\n".utf8), shell = Array("#!/bin/sh\nexec java -jar \"$0\" \"$@\"\n".utf8)
        let elf = [0x7F] + Array("ELF".utf8) + [UInt8](repeating: 0x37, count: 5_000), machO: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE] + [UInt8](repeating: 0, count: 9_000)
        func format(_ name: String, _ bytes: [UInt8]) throws -> (ArchiveFormat?, FilePath) {
            let url = directory.url.appending(path: name), path = FilePath(url.path(percentEncoded: false))
            try Data(bytes).write(to: url)
            return try (ArchiveFormat(detecting: path), path)
        }
        // Offsets that count the bytes before the archive, as Python's zipapp writes them, and offsets that don't.
        let end = zip.count - 22, start = Int(zip[end + 16]) | Int(zip[end + 17]) << 8
        var counted = zip
        for (place, value) in [(end + 16, start + script.count), (start + 42, script.count)] { counted.replaceSubrange(place..<(place + 2), with: little(value, 2)) }
        var commented = zip
        commented.replaceSubrange((zip.count - 2)..., with: little(5, 2) + Array("hello".utf8))
        let archives: [(String, [UInt8])] = [
            ("z.pyz", script + counted), ("y.pyz", script + zip), ("app.jar", shell + zip), ("app", shell + zip), ("tool", elf + zip), ("tool.run", machO + zip), ("a.sfx", script + zip),
            ("notes.txt", Array("Some text.\n".utf8) + commented), ("setup.scr", Self.windowsProgram(overlay: zip)),
        ]
        for (name, bytes) in archives {
            let (found, path) = try format(name, bytes)
            #expect(found == .zip, "\(name)")
            let archive = try Archive.open(path)
            defer { archive.close() }
            #expect(try await archive.catalog().map(\.path.description) == ["one.txt"], "\(name)")
            #expect(try await archive.verify().isEmpty, "\(name)")
        }
        // Not one: nothing in it, text about one, one inside other data, one cut or without its beginning, an empty one, an end record alone.
        let empty = Array("PK\u{5}\u{6}".utf8) + [UInt8](repeating: 0, count: 18)
        var elsewhere = zip
        elsewhere[end + 16] &+= 1
        let others: [(String, [UInt8])] = [
            ("a.txt", Array("A ZIP ends with PK\u{5}\u{6} and 18 bytes, as a text says.".utf8)), ("b.bin", script + zip + [0]), ("c.bin", script + zip.dropLast()), ("d.bin", script + zip.dropFirst(4)),
            ("e.txt", script + empty), ("f.txt", script), ("g", elf), ("h", machO + empty), ("i.py", Array("x".utf8)), ("j.txt", []), ("k.bin", script + elsewhere),
            ("l.bin", script + zip[start...]),
        ]
        for (name, bytes) in others { #expect(try format(name, bytes).0 == nil, "\(name)") }
        // What a file is by its own bytes or name stays what it is.
        #expect(try format("m.gz", [0x1F, 0x8B, 8, 0, 0, 0] + zip).0 == .compressedFile)
        #expect(try format("n.tar", script + zip).0 == .tar)
    }

    @Test func rarAndZip() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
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
