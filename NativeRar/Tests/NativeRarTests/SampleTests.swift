import BytesTesting
import BytesTestSupport
import Disk
import Foundation
import NativeRar
import Testing

/// Every RAR5 sample: opened, listed, verified, and compared with unrar's verdict on it (`unrar t -p-`) and its
/// listing.
@Suite(.reference)
struct SampleTests {
    /// What opening and verifying a sample gave: `ok`, or the first error's kind, and the failures.
    static func outcome(_ name: String, password: String? = nil) async -> (open: String, verify: String, failures: [RarExtractionFailure]) {
        let archive: RarArchive
        do {
            archive = try RarArchive(path: Samples.path(name), password: password)
        } catch {
            return (error.kind, "-", [])
        }
        defer { archive.close() }
        do {
            let failures = try await archive.verify(password: password)
            return ("ok", failures.first.map(\.error.kind) ?? "ok", failures)
        } catch {
            return ("ok", error.kind, [])
        }
    }

    /// unrar's verdict, as ours should be: `ok` (everything verifies), `password` (a password is needed), `dictionary`
    /// (a dictionary over the limit), or `damaged` (anything else: opening or verifying fails).
    static func expected(_ name: String) -> String {
        guard let verdict = Samples.verdicts[name] else { return "none" }
        switch verdict.exit {
        case "ok": return "ok"
        case "bad-password": return "password"
        // unrar without a password reads an encryption record it can't use as a bad checksum.
        case "crc" where verdict.messages.contains("in the encrypted file"): return "password"
        case "fatal" where verdict.messages.contains("dictionary exceeds"): return "dictionary"
        // A missing end-of-archive header only: unrar warns, every file verified.
        case "warning" where verdict.messages == "Unexpected end of archive": return "ok"
        default: return "damaged"
        }
    }

    static func actual(_ outcome: (open: String, verify: String, failures: [RarExtractionFailure])) -> String {
        if outcome.open == "passwordRequired" || outcome.verify == "passwordRequired" { return "password" }
        if outcome.verify == "dictionaryTooLarge" { return "dictionary" }
        return outcome.open == "ok" && outcome.verify == "ok" ? "ok" : "damaged"
    }

    @Test(arguments: Samples.rar5) func verdict(_ name: String) async {
        let outcome = await Self.outcome(name)
        #expect(Self.actual(outcome) == Self.expected(name), "open \(outcome.open), verify \(outcome.failures)")
    }

    /// One decoder (verifying in order on the calling task) finds what several (batches claimed by workers) do: every
    /// 12th sample, all of them in `SampleBulkTests`.
    @Test(arguments: stride(from: 0, to: Samples.names.count, by: 12).map { Samples.names[$0] })
    func oneDecoderFindsTheSame(_ name: String) async throws {
        try await Self.checkOneDecoder(name)
    }

    /// Verifies a sample with one decoder and with four, if it opens (without a password).
    static func checkOneDecoder(_ name: String) async throws {
        guard let archive = try? RarArchive(path: Samples.path(name)) else { return }
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.maxDecoders = 1
        let alone = try await archive.verify(options: options)
        options.maxDecoders = 4
        let several = try await archive.verify(options: options)
        #expect(alone.map(\.entry.index) == several.map(\.entry.index))
        #expect(alone.map(\.error) == several.map(\.error))
    }

    /// A sample that isn't a volume set, with unrar's listing: its entries are that listing (names, kinds, sizes), and the
    /// files unrar tests fail or pass here too.
    @Test(.enabled(if: !Samples.listedSingles.isEmpty, "no single-volume RAR5 sample opens with a reference listing"), arguments: Samples.listedSingles)
    func entries(_ name: String) async throws {
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        let reference = try #require(Samples.referenceEntries[name]).filter { $0.type != "Service" }
        #expect(archive.entries.map(\.path) == reference.map(\.name))
        try #require(archive.entries.count == reference.count)
        let failed = try await Set(archive.verify().map(\.entry.index))
        for (entry, listed) in zip(archive.entries, reference) {
            let kind: RarEntry.Kind = switch listed.type {
            case "File": .file
            case "Directory": .directory
            case "Hard link": .hardLink
            case "File reference": .fileCopy
            default: .symbolicLink
            }
            #expect(entry.kind == kind, "\(entry.path): \(listed.type)")
            if entry.kind == .file, let size = entry.size { #expect(String(size) == listed.size, "\(entry.path)") }
            switch listed.test {
            case "ok", "unverified": #expect(!failed.contains(entry.index) || entry.isEncrypted, "\(entry.path)")
            case "failed": #expect(failed.contains(entry.index), "\(entry.path)")
            default: break
            }
        }
    }

    /// Opening any volume of a set finds them all, the first first.
    @Test func volumeSets() throws {
        var sets: [String: [String]] = [:]
        for name in Samples.rar5 {
            guard let archive = try? RarArchive(path: Samples.path(name)), archive.volumePaths.count > 1 else { continue }
            sets[archive.volumePaths[0].string, default: []].append(name)
            #expect(archive.volumePaths.contains(Samples.path(name)))
        }
        #expect(sets.count >= 10)
        for (first, names) in sets {
            let archive = try RarArchive(path: FilePath(first))
            #expect(archive.volumePaths.count == names.count, "\(first)")
        }
    }

    /// The archive comment, read from its `CMT` service header.
    @Test func comments() throws {
        let archive = try RarArchive(path: Samples.path("unrar-rs/comment.rar"))
        defer { archive.close() }
        let comment = try archive.comment()
        #expect(comment?.hasPrefix("abcdef12345") == true, "\(comment ?? "nil")")
        let plain = try RarArchive(path: Samples.path("rarfile/rar5-solid.rar"))
        #expect(try plain.comment() == nil)
    }
}

@Suite(.bulk, .reference) struct SampleBulkTests {
    /// Every sample, as `SampleTests.oneDecoderFindsTheSame(_:)`.
    @Test(arguments: Samples.names) func oneDecoderFindsTheSame(_ name: String) async throws {
        try await SampleTests.checkOneDecoder(name)
    }
}
