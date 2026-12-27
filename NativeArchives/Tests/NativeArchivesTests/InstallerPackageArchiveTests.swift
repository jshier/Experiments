import Bytes
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import NativeArchives
import Testing

private let packages = TestData.directory(set: "installer-packages")

private func package(_ name: String) -> FilePath {
    FilePath(packages.appending(path: "\(name).pkg").path(percentEncoded: false))
}

/// Installer packages through the archive layer, against what `pkgutil --expand-full` made of the same ones when the set was made
/// (`Tools/test-data fetch installer-packages`).
@Suite(
    .diskLifetimes, .needs(.extendedAttributes),
    .enabled(if: FileManager.default.fileExists(atPath: package("gzip").string), "Tools/test-data fetch installer-packages")
)
struct InstallerPackageArchiveTests {
    static let all = [
        "gzip", "legacy", "latest-12", "latest-27", "large", "large-latest", "scripts", "scripts-only", "empty", "links", "attributes", "twins",
        "product-1", "product-3", "product-100",
    ]

    /// `pkgutil`'s own mark on each component, left out here.
    static let ignored = SystemAttributes.ignoredByDefault.union(["com.apple.PackageKit.PayloadEncoding"])

    static func extract(
        _ archive: Archive, to directory: TemporaryDirectory, _ name: String = "out", options: ArchiveOptions = .init()
    ) async throws -> (tree: [String: TreeItem], summary: ArchiveSummary) {
        let out = directory.path(name)
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        return try (readTree(out, including: [.contents, .size, .flags, .attributes, .hardLinks], ignoringAttributes: ignored), summary)
    }

    /// Item by item: names, kinds, modes, contents, links, attributes. (Times: a payload's files keep theirs, below.)
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: all) func extractsAsPkgutil(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let archive = try Archive.open(package(name))
        defer { archive.close() }
        #expect(archive.format == .installerPackage)
        var options = ArchiveOptions()
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let (tree, summary) = try await Self.extract(archive, to: directory, options: options)
        let expected = try readTree(
            packages.appending(path: "expanded/\(name)"), including: [.contents, .size, .flags, .attributes, .hardLinks], ignoringAttributes: Self.ignored
        )
        #expect(!expected.isEmpty)
        // Times, but those `pkgutil` left at the time it ran (the manifest's "now").
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: packages.appending(path: "manifests/\(name).json")))
        let times = try readTree(directory.path("out"), including: .modification), packaged = manifest.items.filter { $0.mtime != "now" }
        #expect(name == "scripts-only" || name == "empty" || !packaged.isEmpty)
        for item in packaged {
            #expect(times[item.path]?.modification.map { "\($0.seconds)" } == item.mtime.split(separator: ".").first.map(String.init), "\(item.path)")
        }
        #expect(Set(tree.keys) == Set(expected.keys))
        for (path, item) in expected where tree[path] != item {
            Issue.record("\(path): \(String(describing: tree[path])), not \(item)")
        }
        #expect(summary.failures.isEmpty)
        // One progress over every part: it ends at its totals.
        #expect(progress.entries == progress.expectedEntries)
        #expect(progress.bytes == progress.expectedBytes)
        #expect(progress.read().fraction == 1)
        #expect(try await archive.verify().isEmpty)
    }

    /// What the set's manifests say of `pkgutil`'s trees.
    struct Manifest: Decodable {
        struct Item: Decodable {
            var path: String
            var mtime: String
        }

        var items: [Item]
    }

    /// Package `name` with its table of contents changed by `edit` (its checksum made again), and its header by `header`.
    static func changed(
        _ name: String, to file: String, in directory: TemporaryDirectory, edit: (String) -> String = { $0 }, header: (inout [UInt8]) -> Void = { _ in }
    ) throws -> FilePath {
        let bytes = try [UInt8](Data(contentsOf: URL(filePath: package(name).string)))
        func number(_ at: Int, _ count: Int) -> Int { bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) } }
        let headerSize = number(4, 2), compressedSize = number(8, 8), size = number(16, 8)
        var decompressor = try Decompressor(for: .deflate(.zlib))
        let toc = try decompressor.decompressAll(Array(bytes[headerSize..<(headerSize + compressedSize)]).span.bytes, maximumSize: size, decodedSize: size)
        let edited = Array(edit(String(decoding: toc, as: UTF8.self)).utf8)
        var compressor = try Compressor(for: .deflate(.zlib))
        let compressed = try compressor.compressAll(edited.span.bytes)
        var output = Array(bytes[..<8])
        output.append(UInt64(compressed.count), as: Byte8.self, .bigEndian)
        output.append(UInt64(edited.count), as: Byte8.self, .bigEndian)
        output += bytes[24..<headerSize]
        header(&output)
        // The heap starts with the checksum (SHA-1's 20 bytes).
        output += compressed + [UInt8](copying: SHA1.hash(compressed.span.bytes).span.bytes) + bytes[(headerSize + compressedSize + 20)...]
        let path = directory.path(file)
        try Data(output).write(to: path)
        return FilePath(path.path(percentEncoded: false))
    }

    /// Two components whose names the volume takes for one: the first in the package (`twin-b`, renamed) is extracted, the second's payload refused by name, whatever
    /// happens to duplicates, and an expansion gives the rest.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [DuplicatePolicy.keepFirst, .keepLast]) func componentsInOnePlace(_ duplicates: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.changed("twins", to: "case.pkg", in: directory) { $0.replacingOccurrences(of: "<name>twin-b.pkg</name>", with: "<name>TWIN-A.pkg</name>") }
        let probe = try Destination(FilePath(directory.path("probe").path(percentEncoded: false)))
        defer { probe.close() }
        let isOnePlace = !probe.isCaseSensitive
        let archive = try Archive.open(path)
        defer { archive.close() }
        var options = ArchiveOptions()
        options.disk.duplicates = duplicates
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let (tree, summary) = try await Self.extract(archive, to: directory, options: options)
        #expect(summary.failures.map(\.path) == (isOnePlace ? ["twin-a.pkg/Payload"] : []))
        #expect(!isOnePlace || summary.failures.first?.error.message.contains("“TWIN-A.pkg/Payload”") == true)
        #expect(tree.keys.contains { $0.lowercased() == "twin-a.pkg/payload/usr/local/twin-b/f" })
        #expect(!isOnePlace || !tree.keys.contains { $0.hasSuffix("/twin-a/f") })
        #expect(progress.stage == .finishing && progress.bytes == progress.expectedBytes)
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.summary.problems.map(\.path) == (isOnePlace ? ["twin-a.pkg/Payload"] : []))
        #expect(!isOnePlace || ArchiveExpansion.warning(for: expanded.summary)?.hasSuffix("Everything else was expanded.") == true)
    }

    /// A payload with a member of the package in it: two things for one folder, so the payload is refused, and the rest extracted.
    @Test(.ownThreads(timeLimit: .minutes(1))) func payloadsWithMembersInThem() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let path = try Self.changed("twins", to: "nested.pkg", in: directory) {
            // (After the first payload's name, a folder within it.)
            let name = $0.firstRange(of: "<name>Payload</name>")!
            return $0.replacingCharacters(in: name, with: "<name>Payload</name><file id=\"9999\"><name>inner</name><type>directory</type></file>")
        }
        let archive = try Archive.open(path)
        defer { archive.close() }
        let (tree, summary) = try await Self.extract(archive, to: directory)
        let failed = try #require(summary.failures.first)
        #expect(summary.failures.count == 1 && failed.path.hasSuffix(".pkg/Payload") && failed.error.message.contains("inner"))
        #expect(tree[failed.path + "/inner"]?.kind == .directory)
        #expect(tree.keys.contains { $0.contains("/Payload/usr/") && !$0.hasPrefix(failed.path) })
    }

    /// A payload cut short: the others are listed and read, and it's the archive's problem once it has been listed.
    @Test(.ownThreads(timeLimit: .minutes(1))) func damageHidesNothingElse() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        // The first payload's data, said to be half as long.
        let path = try Self.changed("twins", to: "cut.pkg", in: directory) { toc in
            // (`pkgbuild` writes a member's data before its name.)
            let name = toc.firstRange(of: "<name>Payload</name>")!.lowerBound
            let end = toc.range(of: "</data>", options: .backwards, range: toc.startIndex..<name)!.lowerBound
            let start = toc.range(of: "<data>", options: .backwards, range: toc.startIndex..<end)!.upperBound
            var member = String(toc[start..<end])
            for field in ["size", "length"] {
                let open = member.firstRange(of: "<\(field)>")!.upperBound, close = member.firstRange(of: "</\(field)>")!.lowerBound
                member.replaceSubrange(open..<close, with: String(Int(member[open..<close])! / 2))
            }
            return toc.replacingCharacters(in: start..<end, with: member)
        }
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.problems.isEmpty)
        let names = try await archive.catalog().map(\.path.description)
        let damaged = try #require(archive.problems.first).path
        #expect(archive.problems.count == 1 && damaged.hasSuffix(".pkg/Payload"))
        let intact = damaged.hasPrefix("twin-a") ? "twin-b" : "twin-a"
        #expect(names.contains("\(intact).pkg/Payload/usr/local/\(intact)/f") && names.contains(damaged) && names.contains("Distribution"))
        // By a glob, in both: the intact one's is given.
        var sink = GatheringSink()
        let request = ContentRequest(.selection(EntrySelection(["*.pkg/Payload/usr/local/*/f", "Distribution"])))
        do { _ = try await archive.read(request, into: &sink) } catch {}
        #expect(sink.contents["\(intact).pkg/Payload/usr/local/\(intact)/f"]?.isEmpty == false)
        #expect(sink.contents["Distribution"]?.isEmpty == false)
    }

    /// setuid, setgid, and sticky bits: cleared as `pkgutil` clears each of them, kept when asked.
    @Test(.systemTools("pkgbuild", "pkgutil"), .ownThreads(timeLimit: .minutes(1))) func clearsSpecialBits() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let modes: [mode_t] = [0o4755, 0o2755, 0o1755, 0o7711]
        let root = directory.path("root")
        for mode in modes {
            let file = root.appending(path: "f\(String(mode, radix: 8))"), folder = root.appending(path: "d\(String(mode, radix: 8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
            #expect(chmod(file.path(percentEncoded: false), mode) == 0 && chmod(folder.path(percentEncoded: false), mode) == 0)
        }
        let path = directory.path("bits.pkg").path(percentEncoded: false)
        try ExternalTool.run(#require(ExternalTool.systemTool("pkgbuild")), ["--quiet", "--root", root.path(percentEncoded: false), "--identifier", "bits", "--version", "1", path])
        try ExternalTool.run(#require(ExternalTool.systemTool("pkgutil")), ["--expand-full", path, directory.path("reference").path(percentEncoded: false)])
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        let reference = try readTree(directory.path("reference/Payload"), including: [])
        let (tree, _) = try await Self.extract(archive, to: directory)
        var options = ArchiveOptions()
        options.keepsSpecialBits = true
        let (kept, _) = try await Self.extract(archive, to: directory, "kept", options: options)
        for name in modes.flatMap({ mode in ["f", "d"].map { "\($0)\(String(mode, radix: 8))" } }) {
            #expect(tree["Payload/" + name]?.mode == reference[name]?.mode, "\(name)")
            #expect(kept["Payload/" + name].map { String($0.mode, radix: 8) } == String(name.dropFirst()), "\(name)")
        }
    }

    /// Another version of XAR is unsupported, not damaged; and checksums in a style this doesn't compute are said, as unchecked.
    @Test(.ownThreads(timeLimit: .minutes(1))) func otherVersionsAndStyles() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let newer = try Self.changed("twins", to: "v2.pkg", in: directory, header: { $0[7] = 2 })
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(newer) }
        #expect(error?.message == "“v2.pkg”, a XAR archive of version 2, can’t be read.")
        for name in ["odd.pkg", "odd.xar"] {
            let archive = try Archive.open(Self.changed("twins", to: name, in: directory) {
                $0.replacingOccurrences(of: "<archived-checksum style=\"sha1\">", with: "<archived-checksum style=\"whirlpool\">")
                    .replacingOccurrences(of: "<extracted-checksum style=\"sha1\">", with: "<extracted-checksum style=\"whirlpool\">")
            })
            defer { archive.close() }
            #expect(archive.uncheckedMembers?.contains("whirlpool") == true, "\(name)")
            #expect(try await archive.verify().isEmpty)
        }
        let checked = try Archive.open(package("twins"))
        defer { checked.close() }
        #expect(checked.uncheckedMembers == nil)
    }

    /// Every component numbers its files from inode 0: two components' `f` and its links stay two files, on disk and in the catalog.
    @Test(.ownThreads(timeLimit: .minutes(1))) func hardLinksStayInTheirComponent() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let archive = try Archive.open(package("twins"))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        // (Without `._` files, which extraction merges: `pkgbuild` writes one for every item with an attribute, as macOS gives
        // everything a tracked process makes.)
        let files = catalog.filter {
            $0.path.description.hasPrefix("twin-") && $0.path.description.contains("/Payload/") && $0.kind == .file
                && !($0.path.description.split(separator: "/").last ?? "").hasPrefix("._")
        }
        #expect(files.count >= 4)
        let clusters = Dictionary(grouping: files.compactMap { file in catalog.hardLinkClusters[file.index].map { ($0, file.path.description.prefix(6)) } }, by: \.0)
        #expect(!clusters.isEmpty)
        for (_, names) in clusters {
            #expect(Set(names.map(\.1)).count == 1)
        }
        let (tree, _) = try await Self.extract(archive, to: directory)
        for file in files {
            let path = file.path.description
            #expect(try await archive.contents(of: file.path) == tree[path]?.contents, "\(path)")
        }
    }

    /// The catalog is the tree: each part's folder once, everything at its place; and each file read from it alone.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: ["product-3", "latest-27", "large-latest", "scripts-only"])
    func listsAndReadsWhatItExtracts(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let archive = try Archive.open(package(name))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let (tree, _) = try await Self.extract(archive, to: directory)
        let listed = catalog.map(\.path.description).filter { !($0.split(separator: "/").last ?? "").hasPrefix("._") }
        #expect(Set(listed) == Set(tree.keys).subtracting([""]))
        #expect(listed.count == Set(listed).count)
        let files = catalog.filter { $0.kind == .file && tree[$0.path.description] != nil }
        var sink = GatheringSink()
        let result = try await archive.read(ContentRequest(.items(files.map(\.index), of: catalog)), into: &sink)
        #expect(!result.stoppedEarly && sink.contents.count == files.count)
        for file in files {
            #expect(sink.contents[file.path.description] == tree[file.path.description]?.contents, "\(file.path)")
        }
        // A range of the largest.
        let largest = try #require(files.max { ($0.size ?? 0) < ($1.size ?? 0) })
        let whole = try #require(tree[largest.path.description]?.contents), range = whole.count / 3..<whole.count / 2
        #expect(try await archive.contents(of: largest.path, range: range) == Array(whole[range]))
    }

    /// Selections across parts: names in the whole; nothing else made; a part no selector reaches isn't read.
    @Test(.ownThreads(timeLimit: .minutes(1))) func selects() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let archive = try Archive.open(package("twins"))
        defer { archive.close() }
        let (all, _) = try await Self.extract(archive, to: directory, "all")
        func select(_ selectors: [String], _ number: Int) async throws -> (Set<String>, [String]) {
            var options = ArchiveOptions()
            options.selection = EntrySelection(selectors, scope: .subtrees)
            let (tree, summary) = try await Self.extract(archive, to: directory, "\(number)", options: options)
            return (Set(tree.keys), summary.unmatched.map(\.selector.description))
        }
        func beneath(_ prefix: String) -> Set<String> {
            var names = Set(all.keys.filter { $0 == prefix || $0.hasPrefix(prefix + "/") })
            var folder = prefix
            while let slash = folder.lastIndex(of: "/") {
                folder = String(folder[..<slash])
                names.insert(folder)
            }
            return names.union(all.keys.contains("") ? [""] : [])
        }
        #expect(try await select(["Distribution"], 1) == (beneath("Distribution"), []))
        #expect(try await select(["twin-b.pkg/Payload"], 2) == (beneath("twin-b.pkg/Payload"), []))
        #expect(try await select(["twin-a.pkg"], 3) == (beneath("twin-a.pkg"), []))
        #expect(try await select(["*/PackageInfo"], 4) == (beneath("twin-a.pkg/PackageInfo").union(beneath("twin-b.pkg/PackageInfo")), []))
        let (names, unmatched) = try await select(["twin-a.pkg/Payload/usr", "twin-b.pkg/Payload/none", "none"], 5)
        #expect(names == beneath("twin-a.pkg/Payload/usr"))
        #expect(unmatched == ["twin-b.pkg/Payload/none", "none"])
        // Re-rooted, as the app extracts a selection: past the part's folder.
        var options = ArchiveOptions()
        options.selection = EntrySelection(["twin-a.pkg/Payload/usr"], scope: .subtrees)
        options.disk.strippedComponents = 2
        let (stripped, _) = try await Self.extract(archive, to: directory, "stripped", options: options)
        #expect(Set(stripped.keys).subtracting([""]) == Set(all.keys.filter { $0.hasPrefix("twin-a.pkg/Payload/usr") }.map { String($0.dropFirst("twin-a.pkg/Payload/".count)) }))
    }

    /// Damage in one payload: its component fails, named, and the others come out; the first failure stops when told to.
    @Test(.ownThreads(timeLimit: .minutes(1))) func damageStaysInItsComponent() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        var bytes = try [UInt8](Data(contentsOf: URL(filePath: package("twins").string)))
        // The first component's payload, by its gzip header: a bit of its data flipped.
        let starts = bytes.indices.dropLast(3).filter { bytes[$0] == 0x1F && bytes[$0 + 1] == 0x8B && bytes[$0 + 2] == 8 }
        try #require(starts.count >= 2)
        bytes[starts[0] + 40] ^= 1
        let path = directory.path("damaged.pkg")
        try Data(bytes).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        let verified = try await archive.verify()
        #expect(verified.count == 1)
        let failed = try #require(verified.first).path
        #expect(["twin-a.pkg/Payload", "twin-b.pkg/Payload"].contains(failed))
        var options = ArchiveOptions()
        options.disk.stopsOnFirstFailure = false
        let (tree, summary) = try await Self.extract(archive, to: directory, options: options)
        #expect(summary.failures.map(\.path) == [failed])
        let intact = failed.hasPrefix("twin-a") ? "twin-b.pkg/Payload/" : "twin-a.pkg/Payload/"
        #expect(tree.keys.contains { $0.hasPrefix(intact) })
        await #expect(throws: ArchiveError.self) { _ = try await Self.extract(archive, to: directory, "stopped") }
    }

    /// A payload that can't be read (compressed by the XAR archive too, as `xar` does unless told not to) is the archive's problem: listed
    /// with the rest, a failure of everything that may need it, and of nothing else.
    @Test(.systemTools("xar"), .ownThreads(timeLimit: .minutes(1))) func unreadablePayloadsAreProblems() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let path = directory.path("twice.pkg").path(percentEncoded: false)
        try ExternalTool.run(
            #require(ExternalTool.systemTool("xar")), ["-c", "-f", path, "Distribution", "twin-a.pkg"], in: packages.appending(path: "raw/twins")
        )
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        #expect(archive.problems.map(\.path) == ["twin-a.pkg/Payload"])
        #expect(try await archive.verify().map(\.path) == ["twin-a.pkg/Payload"])
        #expect(try await archive.catalog().contains { $0.path.description == "twin-a.pkg/PackageInfo" })
        await #expect(throws: ArchiveError.self) { _ = try await Self.extract(archive, to: directory, "whole") }
        var options = ArchiveOptions()
        options.disk.stopsOnFirstFailure = false
        let (tree, summary) = try await Self.extract(archive, to: directory, "going-on", options: options)
        #expect(summary.failures.map(\.path) == ["twin-a.pkg/Payload"])
        #expect(tree["twin-a.pkg/PackageInfo"] != nil && tree["Distribution"] != nil)
        options.disk.stopsOnFirstFailure = true
        options.selection = EntrySelection(["Distribution", "twin-a.pkg/PackageInfo"], scope: .subtrees)
        #expect(try await Self.extract(archive, to: directory, "without", options: options).tree["Distribution"] != nil)
        // A selection it may hold something of: what matches is written, and it's a failure beside that.
        options.selection = EntrySelection(["*/PackageInfo", "twin-a.pkg/Payload/usr"], scope: .subtrees)
        let (some, beside) = try await Self.extract(archive, to: directory, "with", options: options)
        #expect(some["twin-a.pkg/PackageInfo"] != nil && beside.failures.map(\.path) == ["twin-a.pkg/Payload"])
    }

    /// The archive's quarantine is on everything an expansion makes: the parts' folders too.
    @Test(.ownThreads(timeLimit: .minutes(1))) func quarantinesEverything() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = directory.path("product.pkg").path(percentEncoded: false)
        try FileManager.default.copyItem(atPath: package("product-3").string, toPath: path)
        try ExtendedAttributes.set("com.apple.quarantine", to: Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8), onItemAt: path)
        let expanded = try await ArchiveExpansion.expand(FilePath(path))
        let tree = try readTree(URL(filePath: expanded.path.string), including: .attributes, ignoringAttributes: [])
        #expect(tree.count > 10)
        for (path, item) in tree where item.kind != .symbolicLink {
            #expect(item.attributes?["com.apple.quarantine"] != nil, "\(path)")
        }
    }

    /// Cancelled before it starts: a cancellation, whatever it's doing.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancels() async throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        let archive = try Archive.open(package("product-3"))
        defer { archive.close() }
        let out = FilePath(directory.path("out").path(percentEncoded: false))
        let works: [@Sendable () async throws -> Void] = [
            { _ = try await archive.verify() }, { _ = try await archive.extract(to: out) }, { _ = try await archive.catalog() },
        ]
        for work in works {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await work()
            }
            let error = await #expect(throws: ArchiveError.self) { try await task.value }
            #expect(error?.isCancellation == true)
        }
    }

    /// Old packages are folders: refused by name, not as a file that can't be opened. A XAR archive named `.pkg` with no component in it
    /// is its members.
    @Test(.ownThreads(timeLimit: .minutes(1))) func foldersAreRefusedByName() throws {
        let directory = try TemporaryDirectory(prefix: "InstallerPackage")
        defer { directory.remove() }
        for name in ["Old.pkg", "Old.mpkg"] {
            let folder = directory.path(name)
            try FileManager.default.createDirectory(at: folder.appending(path: "Contents"), withIntermediateDirectories: true)
            let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(folder.path(percentEncoded: false))) }
            #expect(error?.message == "“\(name)”, an installer package that’s a folder, can’t be read.")
        }
        // A link to one is no folder itself (as Foundation's `URLResourceValues.isDirectory` says): what opening it as a file says.
        let link = directory.path("Link.pkg")
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: "Old.pkg")
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(link.path(percentEncoded: false))) }
        #expect(error?.message.contains("that’s a folder") == false)
    }
}

/// Every file's bytes, by its path.
private struct GatheringSink: ContentSink {
    var contents: [String: [UInt8]] = [:]

    mutating func begin(_ item: ArchiveItem) -> ContentFlow {
        current = item.path.description
        contents[current] = []
        return .continue
    }

    mutating func piece(_ bytes: RawSpan) -> ContentFlow {
        let bytes = [UInt8](copying: bytes)
        contents[current, default: []] += bytes
        return .continue
    }

    mutating func end(_: ArchiveItem, verification _: Verification) -> ContentFlow { .continue }

    var current = ""
}
