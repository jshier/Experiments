import Benchmark
import BytesBenchmarking
import NativeArchives

// The archive layer's catalog, selection, and links over 170 K synthetic names shaped like Xcode.app's (`XcodeNames`,
// about 112 bytes each): building a catalog; compiling selections of exact paths; matching every name against exact
// paths, folders' subtrees, and globs; link resolution. Matching allocates nothing (thresholds of 0 mallocs).

/// The catalog of the 170 K names.
let names = Lazy { XcodeNames.make(count: 170_000) }
let catalog = Lazy { ArchiveCatalog.make(names.value) }

/// `count` of the catalog's names, spread over it (every name for 150 K, from a stride otherwise), as selectors.
func selectors(_ count: Int) -> [ArchivePath] {
    let catalog = catalog.value
    let step = max(1, catalog.count / count)
    return (0..<count).map { catalog.path(at: ($0 * step) % catalog.count) }
}

/// 150 K selectors, every tenth with a non-ASCII component (alternately NFC and NFD), so compiling makes both forms.
func nonASCIISelectors() -> [ArchivePath] {
    selectors(150_000).enumerated().map { index, path in
        guard index % 10 == 0 else { return path }
        let accented = index % 20 == 0 ? "Caf\u{E9} R\u{E9}sum\u{E9}" : "Cafe\u{301} Re\u{301}sume\u{301}"
        return ArchivePath("\(path)/\(accented).txt")
    }
}

/// Ten frameworks' folders: their subtrees.
func frameworkFolders() -> [ArchivePath] {
    XcodeNames.frameworks.prefix(10).map {
        ArchivePath("Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/\($0).framework")
    }
}

/// Every name against `selection`: how many match.
@inline(never)
func matchAll(_ selection: EntrySelection, _ catalog: ArchiveCatalog) -> Int {
    var matched = 0
    for index in catalog.indices where selection.matchMatchingSelector(catalog.path(at: index)) != nil {
        matched &+= 1
    }
    return matched
}

/// The catalog with a `Versions/Current` symbolic link (to `A`) in every shared framework, and 10 K paths through those
/// links (8 components each).
struct LinkFixture {
    let catalog: ArchiveCatalog
    let paths: [ArchivePath]

    init(_ names: Names) {
        var catalog = ArchiveCatalog.make(names)
        let prefix = Array(XcodeNames.sharedFrameworks.utf8)
        let versionsA = Array("/Versions/A/".utf8)
        var frameworks: Set<[UInt8]> = []
        var paths: [ArchivePath] = []
        for index in 0..<names.count {
            let name = Array(names.name(index))
            guard name.starts(with: prefix), let range = name.firstRange(of: versionsA) else { continue }
            let framework = Array(name[..<range.lowerBound])
            if frameworks.insert(framework).inserted {
                catalog.append(
                    name: framework + Array("/Versions/Current".utf8), kind: .symbolicLink, size: nil, storedSize: nil,
                    modificationTime: nil, mode: nil, linkTarget: Array("A".utf8), isEncrypted: false,
                    location: ArchiveItem.Location(primary: catalog.count)
                )
            }
            if paths.count < 10000 {
                paths.append(ArchivePath(bytes: framework + Array("/Versions/Current/".utf8) + name[range.upperBound...]))
            }
        }
        self.catalog = catalog
        self.paths = paths
    }
}

@inline(never)
func resolveAll(_ resolver: LinkResolver, _ paths: [ArchivePath]) -> Int {
    var resolved = 0
    for path in paths where resolver.resolve(path) != nil {
        resolved &+= 1
    }
    return resolved
}

extension ArchiveTree {
    /// Every entry appended is written (at or under the root), a duplicate, shadowed, or an attachment.
    var accountedEntries: Int {
        totalCount(of: Self.root) + duplicateCount + shadowedCount + attachmentCount
    }
}

let benchmarks: @Sendable () -> Void = {
    let metrics: [BenchmarkMetric] = [.wallClock, .instructions, .cycles, .mallocCountTotal, .throughput]
    let zeroMallocs: [BenchmarkMetric: BenchmarkThresholds] = [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 0])]
    func configuration(iterations: Int, zero: Bool = false) -> Benchmark.Configuration {
        .init(
            metrics: metrics, timeUnits: .microseconds, warmupIterations: 1, scalingFactor: .one, maxDuration: .seconds(3),
            maxIterations: iterations, thresholds: zero ? zeroMallocs : nil
        )
    }

    // Catalog building: `append` for every name into an empty catalog (as a walk records entries).
    register("Catalog append 170K", configuration: configuration(iterations: 20), names, check: { $1.count == $0.count }) {
        ArchiveCatalog.make($0)
    }
    // The same with a feed set (`Archive.catalog` with `ContentOptions.feed`): every row copied once more, into a batch
    // of 1,024 published under the feed's lock.
    register("Catalog append 170K feed", configuration: configuration(iterations: 20), names, check: { $1 == $0.count }) { names in
        let feed = CatalogFeed()
        var catalog = ArchiveCatalog()
        catalog.startFeeding(feed)
        catalog.append(names)
        catalog.finishFeeding()
        return feed.take().reduce(0) { $0 + $1.count }
    }

    // The inspector's tree (ArchiveTree): built from the whole catalog, and appended in a feed's 1,024-row batches.
    // Allocations grow only with the arrays (×2), never per entry.
    let logMallocs: [BenchmarkMetric: BenchmarkThresholds] = [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 600])]
    register(
        "Tree build 170K",
        configuration: .init(
            metrics: metrics, timeUnits: .microseconds, warmupIterations: 1, scalingFactor: .one, maxDuration: .seconds(3), maxIterations: 20,
            thresholds: logMallocs
        ),
        catalog, check: { $1.accountedEntries == $0.count && $1.entryCount == $0.count }
    ) { ArchiveTree($0) }
    let batches = Lazy { stride(from: 0, to: catalog.value.count, by: 1024).map { CatalogBatch(catalog.value, range: $0..<min($0 + 1024, catalog.value.count)) } }
    register(
        "Tree append 170K in 1,024-row batches",
        configuration: .init(
            metrics: metrics, timeUnits: .microseconds, warmupIterations: 1, scalingFactor: .one, maxDuration: .seconds(3), maxIterations: 20,
            thresholds: logMallocs
        ),
        batches, check: { $1.accountedEntries == catalog.value.count && $1.entryCount == catalog.value.count }
    ) { batches in
        var tree = ArchiveTree()
        for batch in batches {
            tree.append(batch)
        }
        return tree
    }

    // Compiling selections: exact paths into the selection's table.
    let selectors10K = Lazy { selectors(10000) }
    let selectors150K = Lazy { selectors(150_000) }
    let selectorsNonASCII = Lazy { nonASCIISelectors() }
    register("Selection build 10K exact", configuration: configuration(iterations: 50), selectors10K) {
        EntrySelection(paths: $0)
    }
    register("Selection build 150K exact", configuration: configuration(iterations: 20), selectors150K) {
        EntrySelection(paths: $0)
    }
    register("Selection build 150K exact 10% non-ASCII", configuration: configuration(iterations: 10), selectorsNonASCII) {
        EntrySelection(paths: $0)
    }

    // Matching every name of the catalog (170 K): exact paths, subtrees, globs.
    func match(_ name: String, expected: Int?, _ make: @escaping @Sendable () -> EntrySelection) {
        let fixture = Lazy { (make(), catalog.value) }
        register(name, configuration: configuration(iterations: 50, zero: true), fixture, check: { fixture, matched in
            print("\(name): \(matched) of \(fixture.1.count) names match")
            return expected.map { $0 == matched } ?? (matched > 0)
        }) { matchAll($0.0, $0.1) }
    }
    match("Match exact 1", expected: nil) { EntrySelection(paths: [catalog.value.path(at: 169_000)]) }
    match("Match exact 10K", expected: nil) { EntrySelection(paths: selectors10K.value) }
    match("Match exact 150K", expected: nil) { EntrySelection(paths: selectors150K.value) }
    match("Match subtrees 10 folders", expected: nil) { EntrySelection(paths: frameworkFolders(), scope: .subtrees) }
    match("Match subtrees 10K exact", expected: nil) { EntrySelection(paths: selectors10K.value, scope: .subtrees) }
    // `-i`: every (ASCII) name folded sixteen bytes at a time on the stack, then looked up in the folded tables.
    match("Match exact 10K -i", expected: nil) { EntrySelection(paths: selectors10K.value, caseInsensitive: true) }
    match("Match subtrees 10K exact -i", expected: nil) { EntrySelection(paths: selectors10K.value, scope: .subtrees, caseInsensitive: true) }
    match("Match glob **/*.json", expected: nil) { EntrySelection(["**/*.json"]) }
    match("Match glob 100 mixed", expected: nil) { EntrySelection(mixedGlobs) }

    packageBenchmarks()

    // Links: building a resolver (its name index), and resolving paths through a symbolic link.
    let links = Lazy { LinkFixture(names.value) }
    register("LinkResolver init 170K", configuration: configuration(iterations: 20), links) { LinkResolver($0.catalog) }
    let resolver = Lazy { (LinkResolver(links.value.catalog), links.value.paths) }
    register("LinkResolver resolve 10K", configuration: configuration(iterations: 20, zero: true), resolver, check: { $1 == $0.1.count }) {
        resolveAll($0.0, $0.1)
    }
    BenchmarkLimit.enforce()
}

/// 100 globs (the glob benchmarks' mix): 30 extensions anywhere, 30 deep literal prefixes, 20 per-framework, 20
/// assorted.
let mixedGlobs: [String] = {
    var globs: [String] = []
    let extensions = ["json", "h", "hpp", "plist", "png", "tbd", "swiftinterface", "modulemap", "strings", "nib",
                      "car", "icns", "xml", "c", "m", "mm", "swift", "txt", "md", "sh", "py", "dylib", "a", "o",
                      "metal", "zip", "gz", "html", "css", "js"]
    globs += extensions.map { "**/*.\($0)" }
    for platform in XcodeNames.platforms {
        globs.append("Xcode.app/Contents/Developer/Platforms/\(platform).platform/Developer/SDKs/*.sdk/usr/include/sys/*.h")
        globs.append("Xcode.app/Contents/Developer/Platforms/\(platform).platform/Developer/SDKs/*/System/Library/Frameworks/*/Headers/**")
        globs.append("Xcode.app/Contents/Developer/Platforms/\(platform).platform/**/SDKSettings.plist")
    }
    for framework in XcodeNames.frameworks + ["Combine", "Charts", "StoreKit", "Photos", "Contacts"] {
        globs.append("**/\(framework).framework/**/*.swiftinterface")
    }
    globs += ["Xcode.app/Contents/Resources/*", "Xcode.app/Contents/SharedFrameworks/*/Versions/?/Resources/*.png",
              "**/usr/include/c++/v1/**", "**/Modules/module.modulemap", "**/[A-Z]*Kit.framework/*.tbd",
              "**/usr/lib/swift/*/*.swiftmodule", "Xcode.app/*/Developer/Toolchains/*.xctoolchain/**",
              "**/*_[aeiou]*.h", "**/Headers/[!a-m]*.h", "**/*.sdk/usr/include/mach/**",
              "Xcode.app/Contents/Developer/Platforms/*.platform/Developer/SDKs/*.sdk/usr/include/os/*",
              "**/net*/socket_*.h", "**/dispatch/queue*.h", "**/*.lproj/*.strings", "**/Info.plist",
              "Xcode.app/Contents/MacOS/Xcode", "**/arm64e-apple-macos.swiftinterface", "**/xpc/*",
              "**/libkern/**/*.h", "**/simd/vector_*.h"]
    precondition(globs.count == 100)
    return globs
}()
