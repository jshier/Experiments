import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// Entries that are one item on the destination's volume (``DuplicatePolicy``), on the tests' disk: names
/// differing in case where it ignores case (a Mac's boot volume), the same name twice where it doesn't (`spelled(_:as:)`).
/// The other volume types are `DuplicateBulkTests`'. A time limit on every test: a replacement that waits
/// forever (a lost wake-up) is cancelled, which resumes it (a stop resumes every wait), and fails the test.
@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct DuplicateTests {
    /// The review's 30 name pairs: one item exactly where the volume says so (APFS folds σ/ς and ß/ss, keeps the
    /// full-width A apart from A, …), under either policy.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast])
    func namePairsCollideWhereTheVolumeSaysSo(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await checkPairs(in: directory.url, policy: policy)
    }

    /// The five measured cases and the directory-first one, in every mode, with each earlier file queued, under way,
    /// or written when the later is planned: the outcome doesn't depend on which writer gets there first.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail], Ordering.allCases)
    func collisionCases(_ policy: DuplicatePolicy, _ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await checkCollisionCases(in: directory.url, policy: policy, ordering: ordering)
    }

    /// One writer, the same.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail], Ordering.allCases)
    func collisionCasesWithOneWriter(_ policy: DuplicatePolicy, _ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await checkCollisionCases(in: directory.url, policy: policy, ordering: ordering, writers: 1)
    }

    /// `.fail` with `stopsOnFirstFailure`: the rest is extracted, then the extraction throws the duplicate.
    @Test func failingDuplicatesThrowAfterEverythingElse() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<4).map { Array("contents \($0)".utf8) }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("x/a", 0), .file(spelled("x/A", as: "x/a"), 1), .file("x/b", 2), .file("x/c", 3)]
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.disk(.exists(spelled("x/A", as: "x/a")))) {
            _ = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.fail, stops: true))
        }
        let found = try items(in: directory.path("out/x"))
        #expect(found.count == 3 && found["a"]?.contents == files[0] && found["c"]?.contents == files[3])
    }

    /// An aar cluster whose first name drops (`.keepFirst`) keeps its contents, under a hidden name its other names
    /// link to; one whose file is replaced (`.keepLast`) keeps the first contents for its other names.
    @Test(arguments: Ordering.allCases)
    func hardLinkClustersKeepTheirContents(_ ordering: Ordering) async throws {
        let files = (0..<3).map { Array("cluster \($0)".utf8) }
        do {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let steps: [Step] = [
                .file("k/a", 0, hardLinked: true), .hardLink("k/a2", to: 0), .file(spelled("k/A", as: "k/a"), 1, hardLinked: true), .hardLink("k/b", to: 2),
            ]
            let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepFirst))
            let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks])
            #expect(tree["k/a"]?.contents == files[0] && tree["k/a"]?.hardLinks == ["k/a", "k/a2"], "\(tree)")
            #expect(tree["k/b"]?.contents == files[1] && tree["k/b"]?.hardLinks == ["k/b"], "\(tree)")
            #expect(report.duplicatesDropped == 1 && report.failures.isEmpty)
            #expect(noProbeLeft(directory.path("out")))
        }
        do {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let steps: [Step] = [
                .file("k/a", 0, hardLinked: true), .hardLink("k/a2", to: 0), .file(spelled("k/A", as: "k/a"), 1), .hardLink("k/b", to: 0),
            ]
            let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
            let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks])
            let survivor = tree["k/A"] ?? tree["k/a"]
            #expect(survivor?.contents == files[1], "\(tree)")
            #expect(tree["k/a2"]?.contents == files[0] && tree["k/a2"]?.hardLinks == ["k/a2", "k/b"], "\(tree)")
            #expect(report.duplicatesDropped == 1 && report.failures.isEmpty, "\(report.failures)")
            #expect(noProbeLeft(directory.path("out")))
        }
    }

    /// tar's links by path: to a replaced name, the contents it had when the link was planned (bsdtar's); to a dropped
    /// or refused name, the survivor's.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail], Ordering.allCases)
    func linksByPathFollowTheSurvivor(_ policy: DuplicatePolicy, _ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<2).map { Array("tar \($0)".utf8) }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("t/a", 0), .hardLinkPath("t/b", target: "t/a"), .file(spelled("t/A", as: "t/a"), 1), .hardLinkPath("t/c", target: spelled("t/A", as: "t/a"))]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(policy))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks])
        let survivor = tree["t/a"] ?? tree["t/A"]
        #expect(tree["t/b"]?.contents == files[0], "\(tree)")
        switch policy {
        case .keepFirst, .fail:
            #expect(survivor?.contents == files[0] && survivor?.hardLinks?.count == 3, "\(tree)")
            #expect(tree["t/c"]?.contents == files[0])
        case .keepLast:
            // `b` was linked to the first contents; `c`, planned after the replacement, to the second.
            #expect(survivor?.contents == files[1] && tree["t/c"]?.contents == files[1], "\(tree)")
            #expect(tree["t/b"]?.hardLinks == ["t/b"], "\(tree)")
        }
        #expect(report.failures.count == (policy == .fail ? 1 : 0), "\(report.failures)")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// `._NAME` after its entry (ditto's cpio): dropped with a dropped entry, struck with a replaced one, applied to the
    /// survivor.
    @Test(arguments: Ordering.allCases)
    func attachmentsByPathGoWithTheirEntry(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<4).map { Array("named \($0)".utf8) }
        let first = Array("first".utf8), late = Array("late".utf8), second = Array("second".utf8)
        do {
            let destination = try Destination(directory.filePath("keepFirst"))
            defer { destination.close() }
            let steps: [Step] = [.file("n/x", 0), .attachments("n/x", attribute: first), .file(spelled("n/X", as: "n/x"), 1), .attachments(spelled("n/X", as: "n/x"), attribute: late)]
            try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepFirst))
            let tree = try readTree(directory.path("keepFirst"), including: [.contents, .attributes])
            #expect(tree["n/x"]?.attributes?["com.example.t"] == kept(first, .extendedAttributes), "\(tree)")
        }
        do {
            let destination = try Destination(directory.filePath("keepLast"))
            defer { destination.close() }
            let steps: [Step] = [
                .file("n/y", 0), .attachments("n/y", attribute: first), .file(spelled("n/Y", as: "n/y"), 1),
                .file("n/z", 2), .attachments("n/z", attribute: first), .file(spelled("n/Z", as: "n/z"), 3), .attachments(spelled("n/Z", as: "n/z"), attribute: second),
            ]
            try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
            let tree = try readTree(directory.path("keepLast"), including: [.contents, .attributes])
            let y = tree["n/Y"] ?? tree["n/y"], z = tree["n/Z"] ?? tree["n/z"]
            #expect(y?.contents == files[1] && y?.attributes?["com.example.t"] == nil, "\(tree)")
            #expect(z?.contents == files[3] && z?.attributes?["com.example.t"] == kept(second, .extendedAttributes), "\(tree)")
        }
    }

    /// A replaced file with attachments and locking flags: its attributes and flags don't reach the replacement, and a
    /// locked one (finished by its writer: `uchg` set) is moved aside all the same.
    @Test(.needs(.fileFlags, .extendedAttributes), arguments: [1, 4])
    func replacedFilesTakeTheirMetadataAlong(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<4).map { Array("locked \($0)".utf8) }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let locked = EntryMetadata(mode: 0o444, flags: FileFlags.immutable.rawValue)
        // Each earlier file held until its replacement waits for it (or, with one writer, is planned; or starts, where
        // the volume tells the names apart).
        let gates = [0: AsyncLatch(count: 1), 2: AsyncLatch(count: 1)]
        // The earlier file under way, opened by its replacement's wait (one at a time: the pairs are planned in turn).
        let held = Mutex<Int?>(nil)
        let release = { @Sendable (only: Int?) in
            let index = held.withLock { held -> Int? in only == nil || held == only ? held.take() : nil }
            if let index { gates[index]?.arrive() }
        }
        let source = GatedSource(files, gates: gates, onStart: { if $0 == 1 || $0 == 3 { release($0 - 1) } })
        var settings = duplicateSettings(.keepLast, writers: writers)
        settings.onJobWait = { _ in release(nil) }
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            // Each earlier file under way (so waited for, then moved aside) before its replacement is planned.
            for (earlier, later) in [(Step.file("s/f", 0, metadata: locked, attribute: Array("value".utf8)), Step.file(spelled("s/F", as: "s/f"), 1)), (.file("s/g", 2, metadata: locked), .file(spelled("s/G", as: "s/g"), 3))] {
                try await plan([earlier], files: files, &planner)
                guard case let .file(_, contents, _, _, _) = earlier else { continue }
                await source.events.until { $0.started.contains(contents) }
                held.withLock { $0 = contents }
                try await plan([later], files: files, &planner)
                // One writer: the replacement can't start (or wait) while the earlier file holds it.
                if writers == 1 { release(nil) }
            }
        }
        let found = try readTree(directory.path("out/s"), including: [.contents, .attributes, .flags])
        #expect(found.count == 2, "\(found)")
        for item in found.values {
            #expect(item.contents == files[1] || item.contents == files[3])
            #expect(item.attributes?["com.example.t"] == nil && (item.flags ?? 0) & FileFlags.immutable.rawValue == 0, "\(item)")
        }
        #expect(report.duplicatesDropped == 2 && report.failures.isEmpty, "\(report.failures)")
    }

    /// Directories listed twice (one spelling or two) merge: the first listing's metadata, or the last's (only) under
    /// `.keepLast`.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func duplicateDirectoriesMerge(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let time = EntryTimes(modification: Timestamp(seconds: 1_500_000_000))
        let steps: [Step] = [
            .directory("m/d", mode: 0o700), .file("m/d/one", 0), .directory(spelled("m/D", as: "m/d"), mode: 0o750), .file(spelled("m/D/two", as: "m/d/two"), 1),
            .directory("m/e", mode: 0o700), .directory("m/e", mode: 0o750),
            // The first listing's fix sets a time, the second's doesn't: one of them is applied.
            .directory("m/f", mode: 0o700, times: time), .directory(spelled("m/F", as: "m/f"), mode: 0o750),
        ]
        let files = (0..<2).map { Array("merged \($0)".utf8) }
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy))
        let tree = try readTree(directory.path("out"), including: [.modification])
        let mode: UInt16 = policy == .keepLast ? 0o750 : 0o700
        #expect(tree["m/d"]?.mode == mode && tree["m/e"]?.mode == mode && tree["m/f"]?.mode == mode, "\(tree)")
        #expect((tree["m/f"]?.modification == TreeItem.Time(seconds: 1_500_000_000)) == (policy != .keepLast), "\(tree)")
        #expect(tree["m/d/one"] != nil && tree["m/d/two"] != nil && tree.count == 6, "\(tree.keys)")
        #expect(report.duplicatesDropped == 0 && report.failures.isEmpty)
    }

    /// A symbolic link then a file, and a file then a link (zip, 7z): the first under `.keepFirst`, the last under
    /// `.keepLast` (a file under way is set aside before the link is made).
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast], Ordering.allCases)
    func linksAndFilesReplaceEachOther(_ policy: DuplicatePolicy, _ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<2).map { Array("file \($0)".utf8) }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.link("l/one", target: "t1"), .file(spelled("l/ONE", as: "l/one"), 0), .file("l/two", 1), .link(spelled("l/TWO", as: "l/two"), target: "t2")]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(policy))
        let found = try items(in: directory.path("out/l"))
        #expect(found.count == 2, "\(found)")
        let one = found["one"] ?? found["ONE"], two = found["two"] ?? found["TWO"]
        if policy == .keepFirst {
            #expect(one?.linkTarget == "t1" && two?.contents == files[1], "\(found)")
        } else {
            #expect(one?.contents == files[0] && two?.linkTarget == "t2", "\(found)")
        }
        #expect(report.duplicatesDropped == 2 && report.failures.isEmpty, "\(report.failures)")
    }

    /// Entries beneath a symbolic link: they need a directory there. A link gives way to it under `.keepLast`; they're
    /// dropped under `.keepFirst` and fail under `.fail`.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func entriesBeneathALink(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("beneath".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.link("u/L", target: "elsewhere"), .file("u/L/x.txt", 0)]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy))
        let tree = try readTree(directory.path("out"))
        switch policy {
        case .keepLast:
            #expect(tree["u/L"]?.kind == .directory && tree["u/L/x.txt"]?.contents == files[0], "\(tree)")
            #expect(report.duplicatesDropped == 1)
        case .keepFirst:
            #expect(tree["u/L"]?.linkTarget == "elsewhere" && tree.count == 2 && report.duplicatesDropped == 1, "\(tree)")
        case .fail:
            #expect(tree["u/L"]?.linkTarget == "elsewhere" && report.failures.map(\.path) == ["u/L/x.txt"], "\(report.failures)")
        }
    }

    /// No claim for an entry that failed: a second entry at its path fails the same way, not as a duplicate.
    @Test func noClaimForAFailedEntry() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let blocker = directory.path("out/blocker")
        try Data("in the way".utf8).write(to: blocker)
        let files = (0..<2).map { Array("failed \($0)".utf8) }
        let source = GatedSource(files)
        // The first fails (a file where its parent goes); with that file gone, the second is made: not a duplicate.
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(.keepFirst)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try await plan([.file("blocker/x", 0)], files: files, &planner)
            try? FileManager.default.removeItem(at: blocker)
            try await plan([.file(spelled("BLOCKER/X", as: "blocker/x"), 1)], files: files, &planner)
        }
        #expect(report.duplicatesDropped == 0 && report.failures.count == 1, "\(report.failures)")
        #expect(listedItems(in: directory.path("out/" + spelled("BLOCKER", as: "blocker"))).first?.contents == files[1])
        try Data("in the way".utf8).write(to: directory.path("out/taken"))
        // A large file whose create fails leaves no claim either.
        let pieces = GatedSource([], pieces: [Array(repeating: 1, count: 70_000)])
        let large = try await Extraction.run(into: destination, source: pieces, settings: duplicateSettings(.keepFirst)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            for name in ["taken", spelled("Taken", as: "taken")] {
                let file = try await withPathAsync(name) { path async throws(DiskError) in
                    try await planner.beginLargeFile(path, size: 70_000, first: RawSpan(), minimumPieceSize: 70_000)
                }
                try await planner.piece(-1, of: file, at: 0, count: 70_000)
            }
        }
        #expect(large.duplicatesDropped == 0 && large.failures.count == 2, "\(large.failures)")
    }

    /// The top-level names Archive Utility counts: names as planned (a dropped duplicate's included), so two spellings
    /// publish the folder though one item came out; one name publishes the item, unless nothing of it is there.
    @Test func topLevelNamesDecideUnwrapping() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<3).map { Array("top \($0)".utf8) }
        func expand(_ steps: [Step], as name: String, allowsDevices: Bool = false) async throws -> (FilePath, TopLevelNames) {
            var options = DestinationOptions()
            options.allowsDevices = allowsDevices
            let staging = try Destination.staging(for: directory.filePath(name), options: options)
            let report = try await extract(steps, source: GatedSource(files), into: staging, settings: duplicateSettings(.keepFirst))
            return try (staging.publishUnwrapped(as: directory.filePath(name), topLevel: report.topLevelNames), report.topLevelNames)
        }
        let (folder, names) = try await expand([.file("one/x", 0), .file("ONE/y", 1)], as: "Two")
        #expect(!names.isSingle && folder.lastComponent?.string == "Two")
        let (single, solo) = try await expand([.file("solo.txt", 2)], as: "Solo")
        #expect(solo.isSingle && single.lastComponent?.string == "solo.txt")
        // A device without root is skipped: one name, nothing there. (Root, a container's usual user, makes it.)
        let (empty, device) = try await expand([.device(Array("dev".utf8))], as: "Device", allowsDevices: true)
        #expect(device.isSingle && empty.lastComponent?.string == (geteuid() == 0 ? "dev" : "Device"))
        var merged = TopLevelNames()
        merged.add(solo)
        #expect(merged.isSingle)
        merged.add(names)
        #expect(!merged.isSingle)
    }

    /// What's planned at a path, as the volume would name it: for a client's own decisions.
    @Test func claimsAnswerForPlannedEntries() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let time = Timestamp(seconds: 1_600_000_000)
        let source = GatedSource([Array("claimed".utf8)])
        try await Extraction.run(into: destination, source: source) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try await plan([.file("q/File.txt", 0, metadata: EntryMetadata(times: EntryTimes(modification: time))), .link("q/link", target: "x")], files: source.files, &planner)
            let file = try withPath(spelled("q/FILE.TXT", as: "q/File.txt")) { path throws(DiskError) in try planner.claim(at: path) }
            let folder = try withPath(spelled("Q", as: "q")) { path throws(DiskError) in try planner.claim(at: path) }
            let link = try withPath("q/link") { path throws(DiskError) in try planner.claim(at: path) }
            let none = try withPath("q/none") { path throws(DiskError) in try planner.claim(at: path) }
            #expect(file?.kind == .file && file?.modification == time)
            #expect(folder?.kind == .directory && link?.kind == .symbolicLink && none == nil)
        }
    }

    /// Links reserved in archive order and filled later (Native7z's): made, replaced, or failing without a target.
    @Test func reservedLinks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = GatedSource((0..<2).map { Array("reserved \($0)".utf8) })
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(.keepLast)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            let link = try withPath("r/l") { path throws(DiskError) in try planner.reserveSymbolicLink(path) }
            let replaced = try withPath("r/n") { path throws(DiskError) in try planner.reserveSymbolicLink(path) }
            _ = try withPath("r/m") { path throws(DiskError) in try planner.reserveSymbolicLink(path, tag: 7) }
            try await plan([.file("r/x", 0), .file(spelled("r/N", as: "r/n"), 1)], files: source.files, &planner)
            try planner.fillSymbolicLink(link, target: Array("x".utf8).span.bytes)
            try planner.fillSymbolicLink(replaced, target: Array("x".utf8).span.bytes)
        }
        let tree = try readTree(directory.path("out"))
        #expect(tree["r/l"]?.linkTarget == "x" && tree["r/m"] == nil, "\(tree)")
        #expect((tree["r/N"] ?? tree["r/n"])?.kind == .file, "\(tree)")
        #expect(report.failures.map(\.tag) == [7] && report.duplicatesDropped == 1, "\(report.failures)")
    }

    /// A replacement waiting for the earlier file (a writer, or the planner for a large file) stops waiting when the
    /// extraction stops (another entry fails) or is cancelled, while that file is still being written.
    ///
    /// The earlier file stays held until the waiter is done, however long that takes: the time limit only for a hang
    /// (under five packages' test runs at once, 20 s passed, the gate opened, and the replacement went on to be written).
    @Test(.timeLimit(.minutes(4)), arguments: [false, true], [false, true])
    func waitsEndWhenTheExtractionStops(_ plannerWaits: Bool, _ cancels: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let gate = AsyncLatch(count: 1)
        // The failing file (2) is held until the waiter has begun waiting (Disk's observer); so is the cancellation.
        let failure = AsyncLatch(count: 1)
        let waiting = Watched(false)
        let files = (0..<3).map { Array("waits \($0)".utf8) }
        let source = GatedSource(files, gates: [0: gate, 2: failure], failing: cancels ? [] : [2], pieces: [files[1]])
        let planEnded = Watched(false)
        var settings = duplicateSettings(.keepLast, writers: 3, stops: true)
        settings.onJobWait = { _ in
            failure.arrive()
            waiting.update { $0 = true }
        }
        settings.fileSystemWidth = 3
        let task = Task {
            try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
                defer { planEnded.update { $0 = true } }
                try await plan([.file("w/f", 0)], files: files, &planner)
                // The earlier file under way before the replacement is planned: no superseding, a wait.
                await source.events.until { $0.started.contains(0) }
                if plannerWaits {
                    if !cancels { try await plan([.file("w/z", 2)], files: files, &planner) }
                    let file = try await withPathAsync(spelled("w/F", as: "w/f")) { path async throws(DiskError) in
                        try await planner.beginLargeFile(path, size: files[1].count, first: RawSpan(), minimumPieceSize: files[1].count)
                    }
                    try await planner.piece(-1, of: file, at: 0, count: files[1].count)
                } else {
                    try await plan([.file(spelled("w/F", as: "w/f"), 1)], files: files, &planner)
                    if !cancels { try await plan([.file("w/z", 2)], files: files, &planner) }
                }
            }
        }
        // The waiter gives up while the earlier file is still held at its gate (the time limit's cancellation ends
        // these waits for a hang, and the expectations below fail).
        if cancels {
            // Cancelled once the waiter (a writer with the replacement, or the planner) has begun waiting.
            await waiting.until { $0 }
            task.cancel()
        }
        if plannerWaits {
            await planEnded.until { $0 }
        } else {
            await source.events.until { $0.released.contains(1) }
        }
        let waiterDone = { plannerWaits ? planEnded.value : source.wasReleased(1) }
        #expect(waiterDone(), "the waiter was still waiting")
        #expect(!source.wasReleased(0), "the earlier file finished first")
        gate.arrive()
        let result = await task.result
        guard case let .failure(error) = result else {
            Issue.record("expected the extraction to stop, got \(result)")
            return
        }
        let expected: ExtractionError<DiskError, DecodingFailure> = cancels ? .disk(.cancelled) : .source(DecodingFailure(file: 2))
        #expect(error as? ExtractionError<DiskError, DecodingFailure> == expected, "\(error)")
        #expect(!source.hasStarted(1), "the replacement was written")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// Many replacements racing their earlier files (sources yielding 0–7 times at random), with one writer and many: every later
    /// file wins, nothing hangs (a watchdog cancels after 60 s, which fails the test).
    @Test(.timeLimit(.minutes(2)), arguments: [1, 8, 24])
    func replacementsUnderStress(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let pairs = 400
        var generator = SplitMix64(seed: UInt64(writers))
        let files = (0..<(2 * pairs)).map { Array("stress \($0)".utf8) }
        var yields: [Int: Int] = [:]
        for index in files.indices where generator.next() % 3 != 0 {
            yields[index] = Int(generator.next() % 8)
        }
        var steps: [Step] = []
        for pair in 0..<pairs {
            steps.append(.file("s\(pair % 7)/p\(pair)", 2 * pair))
            if pair % 5 == 0 { steps.append(.file("other/o\(pair)", 2 * pair + 1)) }
            steps.append(.file(spelled("s\(pair % 7)/P\(pair)", as: "s\(pair % 7)/p\(pair)"), 2 * pair + 1))
        }
        let source = GatedSource(files, yields: yields)
        let planned = steps
        let task = Task { try await extract(planned, source: source, into: destination, settings: duplicateSettings(.keepLast, writers: writers, stops: true)) }
        // A hang lasts until the time limit, whose cancellation reaches the extraction (and fails the test).
        let report = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        #expect(report.duplicatesDropped == pairs)
        #expect(source.events.value.released.count == steps.count)
        for pair in 0..<pairs {
            let found = try readItem(at: directory.path("out/s\(pair % 7)/p\(pair)"))
            #expect(found.contents == files[2 * pair + 1], "\(pair)")
        }
    }

    /// The job states alone: a finish and a wait racing for each of many jobs, every wait ends (no lost wake-up).
    ///
    /// Nothing measures time: a hang lasts until the time limit, whose cancellation stops the waits, and is reported
    /// once, naming a wait it ended. (A watchdog that stopped after 30 s without a wait ending once failed every wait
    /// left, 39,558 issues, under five packages' test runs at once.)
    @Test(.ownThreads(timeLimit: .minutes(5)))
    func jobStatesLoseNoWakeUp() async {
        let jobs = 40_000
        let states = JobStates(waiters: 64)
        for _ in 0..<jobs {
            _ = states.next()
        }
        let ended = Atomic<Int>(0)
        let stopped = Atomic<Int>(0)
        let firstStopped = Atomic<Int>(.max)
        // A hang lasts until the time limit cancels the test: that stops the waits left.
        await withTaskCancellationHandler {
            await withDiscardingTaskGroup { group in
                for lane in 0..<16 {
                    group.addTask {
                        var sequence = lane
                        while sequence < jobs {
                            #expect(states.start(sequence))
                            // A little work, so the wait sometimes comes first and sometimes after.
                            if sequence % 3 == 0 { await Task.yield() }
                            states.finish(sequence, made: sequence % 2 == 0)
                            sequence += 16
                        }
                    }
                    group.addTask {
                        var sequence = lane
                        while sequence < jobs {
                            let outcome = await states.wait(sequence)
                            if outcome == .stopped {
                                stopped.add(1, ordering: .relaxed)
                                firstStopped.min(sequence, ordering: .relaxed)
                            } else {
                                #expect(outcome == (sequence % 2 == 0 ? .made : .unmade), "\(sequence)")
                            }
                            ended.add(1, ordering: .relaxed)
                            sequence += 16
                        }
                    }
                }
            }
        } onCancel: {
            states.stop()
        }
        #expect(stopped.load(ordering: .relaxed) == 0, "the time limit stopped \(stopped.load(ordering: .relaxed)) waits, the first job \(firstStopped.load(ordering: .relaxed))")
        #expect(ended.load(ordering: .relaxed) == jobs)
    }

    /// A kind of entry, for ``everyPairOfKindsAtOnePath(_:)``.
    enum EntryKind: CaseIterable { case file, large, folder, symbolicLink, hardLink, copy, pipe }

    /// Two entries at one path, of every kind and every other: the policy says which is there in the end, whole and as its entry said, and
    /// which fails. Folders merge; a folder and what isn't one never replace each other, but for a folder after a symbolic link.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func everyPairOfKindsAtOnePath(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let contents = ["first", "second", "base"].map { Array($0.utf8) }, large = ["large first", "large second"].map { Array($0.utf8) }
        let pairs = EntryKind.allCases.flatMap { first in EntryKind.allCases.map { (first, $0) } }
        let source = ArraySource(contents, pieces: large)
        func describe(_ kind: EntryKind, turn: Int) -> TreeItem {
            switch kind {
            case .file: TreeItem(kind: .file, mode: 0o644, contents: contents[turn])
            case .large: TreeItem(kind: .file, mode: 0o644, contents: large[turn])
            case .hardLink, .copy: TreeItem(kind: .file, mode: 0o644, contents: contents[2])
            case .folder: TreeItem(kind: .directory, mode: turn == 0 ? 0o750 : 0o700)
            case .symbolicLink: TreeItem(kind: .symbolicLink, mode: 0, linkTarget: "target \(turn)")
            case .pipe: TreeItem(kind: .fifo, mode: turn == 0 ? 0o600 : 0o640)
            }
        }
        @Sendable func plan(_ kind: EntryKind, _ name: String, turn: Int, tag: Int, _ planner: inout Planner<ArraySource>) async throws(DiskError) {
            let metadata = EntryMetadata(mode: 0o644)
            switch kind {
            case .file: _ = try await planFile(&planner, name, index: turn, size: contents[turn].count, metadata: metadata, tag: tag)
            case .large:
                let file = try await withPathAsync(name) { path async throws(DiskError) in
                    try await planner.beginLargeFile(path, size: large[turn].count, metadata: metadata, first: RawSpan(), minimumPieceSize: large[turn].count, tag: tag)
                }
                try await planner.piece(-1 - turn, of: file, at: 0, count: large[turn].count)
            case .folder: try withPath(name) { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: turn == 0 ? 0o750 : 0o700), tag: tag) }
            case .symbolicLink:
                try withPath(name) { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("target \(turn)".utf8).span.bytes, tag: tag) }
            case .hardLink, .copy:
                try withPath(name) { path throws(DiskError) in
                    try withPath("base") { base throws(DiskError) in
                        if kind == .copy { try planner.fileCopy(path, ofPath: base, metadata: metadata, tag: tag) } else { try planner.hardLink(path, toPath: base, tag: tag) }
                    }
                }
            case .pipe: try withPath(name) { path throws(DiskError) in try planner.specialFile(path, .fifo, metadata: EntryMetadata(mode: turn == 0 ? 0o600 : 0o640), tag: tag) }
            }
        }
        var settings = duplicateSettings(policy)
        settings.progress = ExtractionProgress()
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "base", index: 2, size: contents[2].count, metadata: EntryMetadata(mode: 0o644))
            for (number, pair) in pairs.enumerated() {
                try await plan(pair.0, "pair\(number)", turn: 0, tag: number, &planner)
                try await plan(pair.1, "pair\(number)", turn: 1, tag: 1_000 + number, &planner)
            }
        }
        var tree = try readTree(directory.path("out")), failing: [Int] = [], dropped = 0
        for (number, (first, second)) in pairs.enumerated() {
            var winner = policy == .keepLast ? 1 : 0, fails = policy == .fail
            if first == .folder, second == .folder {
                fails = false
            } else if policy == .keepLast, (first == .folder) != (second == .folder), first != .symbolicLink {
                (winner, fails) = (0, true)
            }
            if fails { failing.append(1_000 + number) } else if first != .folder || second != .folder { dropped += 1 }
            var item = tree.removeValue(forKey: "pair\(number)")
            if item?.kind == .symbolicLink { item!.mode = 0 }
            #expect(item == describe(winner == 0 ? first : second, turn: winner), "\(first), then \(second)")
        }
        #expect(report.failures.map(\.tag).sorted() == failing, "\(report.failures)")
        #expect(report.duplicatesDropped == dropped && settings.progress!.entries == 1 + 2 * pairs.count, "\(report.duplicatesDropped), \(settings.progress!.entries)")
        #expect(tree.keys.sorted() == ["base"] && tree["base"]?.contents == contents[2], "\(tree.keys.sorted())")
        #expect(source.releaseCount == source.retainCount + 1 + 4 * EntryKind.allCases.count)
    }

    // MARK: The review's findings

    /// A tar link to a link whose name a later link replaces (`t/a`, `t/b` → `t/a`, `t/A` → `t/b`): `A` replaces `a`,
    /// which `b` links to, so `a` is hidden and both links are made from it.
    @Test(arguments: Ordering.allCases)
    func aLinkChainAtItsOwnFilesItem(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [Array("chain".utf8)]
        let steps: [Step] = [.file("t/a", 0), .hardLinkPath("t/b", target: "t/a"), .hardLinkPath(spelled("t/A", as: "t/a"), target: "t/b")]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
        let found = listedItems(in: directory.path("out/t"))
        #expect(found.count == 2 && found.allSatisfy { $0.contents == files[0] }, "\(found.map(\.name))")
        #expect(report.failures.isEmpty && report.duplicatesDropped == 1, "\(report.failures)")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// `._NAME` after an entry `.fail` refuses goes with it, not onto the first entry.
    @Test func attachmentsOfARefusedEntryGoWithIt() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = (0..<2).map { Array("refused \($0)".utf8) }
        let steps: [Step] = [.file("n/x", 0), .file(spelled("n/X", as: "n/x"), 1), .attachments(spelled("n/X", as: "n/x"), attribute: Array("late".utf8))]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.fail))
        let tree = try readTree(directory.path("out"), including: [.contents, .attributes])
        #expect(tree["n/x"]?.contents == files[0] && tree["n/x"]?.attributes?["com.example.t"] == nil, "\(tree)")
        #expect(report.failures.count == 1)
    }

    /// Attachments by a hard link's path (a tar's `._l` for `l -> f`, before or after the link, through a link to the
    /// link) go to the inode the names share: no failure for the file's extra names.
    @Test(.needs(.extendedAttributes), arguments: [false, true])
    func attachmentsByAHardLinksPathReachItsFile(_ before: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("shared".utf8)]
        let attachment = Step.attachments("l2", attribute: Array("linked".utf8))
        let links: [Step] = [.hardLinkPath("l", target: "f"), .hardLinkPath("l2", target: "l")]
        let steps: [Step] = before ? [attachment, .file("f", 0)] + links : [.file("f", 0)] + links + [attachment]
        let out = try Destination(directory.filePath("out"))
        defer { out.close() }
        let report = try await extract(steps, source: GatedSource(files), into: out, settings: duplicateSettings(.fail))
        #expect(report.failures.isEmpty, "\(report.failures)")
        let tree = try readTree(directory.path("out"), including: [.contents, .attributes])
        for name in ["f", "l", "l2"] {
            #expect(tree[name]?.contents == files[0] && tree[name]?.attributes?["com.example.t"] == Array("linked".utf8), "\(name): \(tree)")
        }
    }

    /// A hidden item locked by its deferred flags: removing the probe directory doesn't clear the flags its links share.
    @Test(.needs(.fileFlags), arguments: [DuplicatePolicy.keepFirst, .keepLast])
    func hiddenItemsKeepTheirLinksFlags(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = (0..<2).map { Array("locked \($0)".utf8) }
        let locked = EntryMetadata(flags: FileFlags([.immutable, .noDump]).rawValue)
        // `.keepFirst`: the second `h/a` drops, written hidden, `h/b` linked to it. `.keepLast`: the first is replaced,
        // hidden for `h/b`.
        let steps: [Step] = policy == .keepFirst
            ? [.file("h/a", 0), .file(spelled("h/A", as: "h/a"), 1, metadata: locked, hardLinked: true), .hardLink("h/b", to: 1)]
            : [.file("h/a", 0, metadata: locked, hardLinked: true), .hardLink("h/b", to: 0), .file(spelled("h/A", as: "h/a"), 1)]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy))
        let tree = try readTree(directory.path("out"), including: [.contents, .flags])
        #expect(tree["h/b"]?.flags.map { $0 & FileFlags([.immutable, .noDump]).rawValue } == FileFlags([.immutable, .noDump]).rawValue, "\(tree)")
        #expect(tree["h/b"]?.contents == files[policy == .keepFirst ? 1 : 0] && report.failures.isEmpty, "\(report.failures)")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// A hard link at its own file's item (by token, by path, or the same path) is already there: done, in the
    /// progress.
    @Test func linksAtTheirOwnItemCountInTheProgress() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [Array("self".utf8)]
        let progress = ExtractionProgress(expectedEntries: 4, expectedBytes: files[0].count)
        let steps: [Step] = [.file("s/a", 0, hardLinked: true), .hardLink(spelled("s/A", as: "s/a"), to: 0), .hardLinkPath("s/a", target: "s/a"), .hardLinkPath(spelled("s/A", as: "s/a"), target: "s/a")]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast, progress: progress))
        #expect(progress.entries == 4 && progress.fractionCompleted == 1)
        #expect(report.failures.isEmpty && report.duplicatesDropped == 0)
    }

    /// An entry replaced for one whose create then fails is counted once: the next entry there finds nothing planned.
    @Test func aReplacementThatFailsIsCountedOnce() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        // Someone's file where the directory `s` would go.
        try Data("theirs".utf8).write(to: directory.path("out/s"))
        let files = (0..<2).map { Array("beneath \($0)".utf8) }
        let steps: [Step] = [.link("s", target: "elsewhere"), .file("s/x", 0), .file("s/y", 1)]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        #expect(report.duplicatesDropped == 1 && report.failures.count == 2, "\(report.failures)")
        #expect(try readItem(at: directory.path("out/s")).contents == Array("theirs".utf8))
    }

    // MARK: The whole-change review's findings (review 2)

    /// An aar cluster whose first name drops because its parent collides (a file `DATA`, then `data/x.txt` with `y.txt`
    /// linked to it): the extraction goes on, the cluster's contents kept under a hidden name for `y.txt`; the same
    /// for a large file. Under `.fail` the first name fails (without stopping), the link is still made.
    @Test(arguments: [DuplicatePolicy.keepFirst, .fail])
    func aClusterWhoseParentCollides(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = (0..<2).map { Array("cluster \($0)".utf8) }
        let source = GatedSource(files, pieces: [Array(repeating: 5, count: 70_000)])
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(policy)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try await plan([.file("c/DATA", 0), .file(spelled("c/data/x.txt", as: "c/DATA/x.txt"), 1, hardLinked: true), .hardLink("c/y.txt", to: 1)], files: files, &planner)
            let large = try await withPathAsync(spelled("c/data/big", as: "c/DATA/big")) { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: 70_000, first: RawSpan(), minimumPieceSize: 70_000, hardLinked: true)
            }
            try await planner.piece(-1, of: large, at: 0, count: 70_000)
            try withPath("c/big") { path throws(DiskError) in try planner.hardLink(path, to: large.entry) }
        }
        let tree = try readTree(directory.path("out"), including: [.contents])
        #expect(tree["c/DATA"]?.contents == files[0] && tree["c/y.txt"]?.contents == files[1], "\(tree)")
        #expect(tree["c/big"]?.contents == Array(repeating: 5, count: 70_000), "\(tree.keys)")
        #expect(policy == .keepFirst ? report.duplicatesDropped == 2 && report.failures.isEmpty : report.failures.count == 2, "\(report.failures)")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// A tar link by path to an entry dropped (or refused) because its parent collides goes with it: dropped, or
    /// failing without stopping; the extraction doesn't stop at `linkat`.
    @Test(arguments: [DuplicatePolicy.keepFirst, .fail])
    func aLinkToADroppedEntry(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = (0..<2).map { Array("tar \($0)".utf8) }
        let steps: [Step] = [.file("t/DATA", 0), .file(spelled("t/data/x.txt", as: "t/DATA/x.txt"), 1), .hardLinkPath("t/l", target: spelled("t/data/x.txt", as: "t/DATA/x.txt"))]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy, stops: policy == .keepFirst))
        let found = listedItems(in: directory.path("out/t"))
        #expect(found.count == 1 && found.first?.contents == files[0], "\(found.map(\.name))")
        #expect(policy == .keepFirst ? report.duplicatesDropped == 2 : report.failures.count == 2, "\(report.failures)")
    }

    /// A tar hard link to a symbolic link links the link itself (bsdtar's: link count 2), made after the symbolic links.
    @Test func aHardLinkToASymbolicLink() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("s/t.txt", 0), .link("s/l", target: "t.txt"), .hardLinkPath("s/h", target: "s/l"), .hardLinkPath("s/h2", target: "s/h")]
        let report = try await extract(steps, source: GatedSource([Array("x".utf8)]), into: destination, settings: duplicateSettings(.keepLast, stops: true))
        let out = directory.path("out/s")
        for name in ["l", "h", "h2"] {
            let info = try #require(stat(out.appending(path: name)), "\(name)")
            #expect(info.st_mode & S_IFMT == S_IFLNK && info.st_nlink == 3, "\(name): \(info.st_nlink)")
        }
        #expect(report.hardLinks == 2 && report.failures.isEmpty)
    }

    /// A hidden item with a deny-delete ACL (its deferred record's): the probe directory is still removed, and the
    /// links keep the ACL.
    @Test(.needs(.accessControlLists)) func hiddenItemsWithADenyDeleteACL() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let text = Array("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n".utf8)
        let parsed = AccessControlListBlob(text: text.span.bytes)
        let acl = try #require(parsed)
        let files = (0..<2).map { Array("acl \($0)".utf8) }
        let source = GatedSource(files)
        try await Extraction.run(into: destination, source: source, settings: duplicateSettings(.keepFirst)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try await plan([.file("h/a", 0)], files: files, &planner)
            let hidden = try await withPathAsync(spelled("h/A", as: "h/a")) { path async throws(DiskError) in
                try await planner.file(path, size: files[1].count, contents: 1, attachments: true, hardLinked: true)
            }
            try planner.addAccessControlList(acl.bytes.span.bytes, to: hidden)
            try withPath("h/b") { path throws(DiskError) in try planner.hardLink(path, to: hidden) }
        }
        #expect(noProbeLeft(directory.path("out")))
        let tree = try readTree(directory.path("out"), including: [.contents, .accessControlList])
        #expect(tree["h/b"]?.contents == files[1] && tree["h/b"]?.accessControlList?.contains("deny:delete") == true, "\(tree)")
    }

    /// A reserved link that replaced a written file, then couldn't take its target: the file it replaced is gone too
    /// (it was counted replaced), and the link's failure listed.
    @Test func aReservedLinkWhoseTargetFails() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [Array("replaced".utf8)]
        let source = GatedSource(files)
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(.keepLast)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try await plan([.file("r/x", 0)], files: files, &planner)
            await source.events.until { $0.released.contains(0) }
            let link = try withPath(spelled("r/X", as: "r/x")) { path throws(DiskError) in try planner.reserveSymbolicLink(path) }
            try planner.fillSymbolicLink(link, target: Array(repeating: 0x61, count: 5_000).span.bytes)
        }
        #expect(listedItems(in: directory.path("out/r")).isEmpty)
        #expect(report.duplicatesDropped == 1 && report.failures.count == 1, "\(report.failures)")
    }

    /// A target that's too long is an error that names the link, listed or thrown (where nothing else says which it was).
    @Test(arguments: [false, true]) func aTargetThatIsTooLong(stopsOnFirstFailure: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var settings = duplicateSettings(.keepLast)
        settings.stopsOnFirstFailure = stopsOnFirstFailure
        let expected = DiskError.invalidMetadata("a link target of 5000 bytes, d/link")
        do {
            let report = try await Extraction.run(into: destination, source: GatedSource([]), settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
                try withPath("d/link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array(repeating: 0x61 as UInt8, count: 5_000).span.bytes) }
            }
            #expect(!stopsOnFirstFailure)
            let failure = try #require(report.failures.first)
            #expect(report.failures.count == 1 && failure.path == "d/link")
            guard case .disk(expected) = failure.error else {
                Issue.record("\(failure.error)")
                return
            }
        } catch {
            // (Wrapped, as the error of the extraction.)
            #expect(stopsOnFirstFailure && "\(error)".contains("\(expected)"), "\(error)")
        }
    }

    // Injected failures: debug builds only.
    #if DEBUG
    /// The probe directory made but not opened (out of descriptors) is removed, and its failure names the destination,
    /// not Disk's own directory.
    @Test func aProbeDirectoryThatFailsToOpen() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let faults = SyscallFaults(failing: [.openat: EMFILE])
        let report = try await faults.run {
            try await extract([.file("a", 0), .file("A", 1)], source: GatedSource([[1], [2]]), into: destination, settings: duplicateSettings(.keepFirst))
        }
        #expect(noProbeLeft(directory.path("out")))
        let failure = try #require(report.failures.first { $0.path == "A" }, "\(report.failures)")
        #expect(!"\(failure.error)".contains(".probe"), "\(failure.error)")
    }

    /// Flags a volume refuses, every retry refused too: a failure, not a trap (the retries replaced flags already
    /// dropped when none were kept).
    @Test(.needs(.fileFlags)) func refusedFlagsEverywhereFail() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let metadata = EntryMetadata(times: EntryTimes(modification: Timestamp(seconds: 1_500_000_000)), flags: FileFlags.noDump.rawValue)
        let faults = SyscallFaults(failing: [.fsetattrlist: EINVAL])
        let report = try await faults.run {
            try await extract([.file("f", 0, metadata: metadata)], source: GatedSource([Array("flags".utf8)]), into: destination, settings: duplicateSettings(.keepLast))
        }
        #expect(report.failures.count == 1, "\(report.failures)")
    }

    /// exFAT's `EINVAL` is a full volume only on exFAT and FAT: the same code elsewhere stays what it is.
    @Test func invalidArgumentIsntAFullVolumeOnAPFS() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let faults = SyscallFaults(failing: [.pwrite: EINVAL])
        do {
            try await faults.run {
                try await extract([.file("big", 0)], source: GatedSource([Array(repeating: 7, count: 100_000)]), into: destination, settings: duplicateSettings(.keepLast, stops: true))
            }
            Issue.record("expected a failure")
        } catch let failure as ExtractionError<DiskError, DecodingFailure> {
            guard case let .disk(error) = failure else { throw failure }
            #expect(!error.isVolumeFull && error == .system("write", path: "big", Errno(rawValue: EINVAL)), "\(error)")
        }
    }
    #endif
}

@Suite(.bulk, .diskLifetimes, .needs(.diskImages)) struct DuplicateBulkTests {
    /// On every volume type, one image each: the name pairs (and names that aren't UTF-8) collide exactly where the
    /// volume makes one item of them, and the collision cases come out as the volume's names say, in every mode and
    /// ordering.
    @Test(arguments: TestVolume.FileSystem.allCases)
    func duplicatesOnEveryVolume(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        for policy in [DuplicatePolicy.keepFirst, .keepLast] {
            let root = volume.path("pairs-\(policy)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try await checkPairs(in: root, policy: policy, invalidUTF8: true)
        }
        for policy in [DuplicatePolicy.keepFirst, .keepLast, .fail] {
            for ordering in Ordering.allCases {
                let root = volume.path("cases-\(policy)-\(ordering)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try await checkCollisionCases(in: root, policy: policy, ordering: ordering)
            }
        }
    }

    /// `.replace` of an item an earlier extraction made under another spelling (`é` composed, then decomposed; `Ä`, then
    /// `ä`), on every volume: exFAT and FAT unlink only through the spelling that made it, so the item is removed
    /// through the name its directory lists. One item with the later contents where the volume makes one name of the
    /// two, two where it doesn't. Also files, symbolic links, and FIFOs.
    @Test(arguments: TestVolume.FileSystem.allCases)
    func replacingThroughAnotherSpelling(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        var options = DestinationOptions()
        options.existingItems = .replace
        let destination = try Destination(FilePath(volume.path("out").path(percentEncoded: false)), options: options)
        defer { destination.close() }
        let truth = volume.path("truth")
        try FileManager.default.createDirectory(at: truth, withIntermediateDirectories: true)
        let pairs: [([UInt8], [UInt8])] = [
            (Array("\u{E9}.txt".utf8), Array("e\u{301}.txt".utf8)), (Array("\u{C4}.txt".utf8), Array("\u{E4}.txt".utf8)),
        ]
        for (round, pair) in pairs.enumerated() {
            let same = volumeNames(pair.0, pair.1, in: truth.path(percentEncoded: false)).same
            for (index, name) in [pair.0, pair.1].enumerated() {
                let prefix = Array("r\(round)/".utf8)
                let steps: [Step] = [.file(prefix + Array("f".utf8) + name, index), .link(prefix + Array("l".utf8) + name, target: "t\(index)")]
                try await extract(steps, source: GatedSource([[0], [1]]), into: destination, settings: duplicateSettings(.keepLast, stops: true))
            }
            let found = listedItems(in: volume.path("out/r\(round)"))
            #expect(found.count == (same ? 2 : 4), "\(fileSystem) \(round): \(found.map(\.name))")
            if same { #expect(found.contains { $0.contents == [1] } && !found.contains { $0.contents == [0] }, "\(fileSystem) \(round)") }
        }
    }

    /// On exFAT and FAT (no hard links), a tar link to a symbolic link becomes another symbolic link with its target.
    @Test(arguments: [TestVolume.FileSystem.exFAT, .fat32])
    func aHardLinkToASymbolicLinkWithoutHardLinks(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let destination = try Destination(FilePath(volume.path("out").path(percentEncoded: false)))
        defer { destination.close() }
        let steps: [Step] = [.file("s/t.txt", 0), .link("s/l", target: "t.txt"), .hardLinkPath("s/h", target: "s/l")]
        let report = try await extract(steps, source: GatedSource([Array("x".utf8)]), into: destination, settings: duplicateSettings(.keepLast, stops: true))
        let tree = try readTree(volume.path("out"))
        #expect(tree["s/h"]?.linkTarget == "t.txt" && tree["s/l"]?.linkTarget == "t.txt", "\(fileSystem): \(tree)")
        #expect(report.shortfalls.copiedHardLinks == 1 && report.failures.isEmpty, "\(fileSystem)")
    }

    /// Names beneath a mount point inside the destination are confirmed on that volume, not the destination's: a
    /// case-sensitive image keeps `x` and `X` apart (the boot volume would fold them), and on a case-insensitive image a
    /// replaced item is removed where it is (it can't be moved into the probe directory: `EXDEV`).
    @Test func namesBeneathAMountPoint() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let sensitive = try TestVolume(.caseSensitiveAPFS, in: directory.url)
        defer { sensitive.remove() }
        let insensitive = try TestVolume(.apfs, in: directory.url)
        defer { insensitive.remove() }
        let destination = try Destination(directory.filePath(""))
        defer { destination.close() }
        let first = sensitive.url.lastPathComponent, second = insensitive.url.lastPathComponent
        let files = (0..<4).map { Array("mounted \($0)".utf8) }
        let steps: [Step] = [.file("\(first)/x", 0), .file("\(first)/X", 1), .file("\(second)/y", 2), .file("\(second)/Y", 3)]
        let report = try await extract(steps, files: files, ordering: .done, into: destination, settings: duplicateSettings(.keepLast))
        #expect(listedItems(in: sensitive.url).filter { $0.name.first != 0x2E }.count == 2)
        let replaced = listedItems(in: insensitive.url).filter { $0.name.first != 0x2E }
        #expect(replaced.count == 1 && replaced.first?.contents == files[3], "\(replaced.map(\.name))")
        #expect(report.duplicatesDropped == 1 && report.failures.isEmpty, "\(report.failures)")
        #expect(noProbeLeft(directory.url) && noProbeLeft(sensitive.url) && noProbeLeft(insensitive.url))
    }

    /// exFAT and FAT out of room answer `EINVAL` as often as `ENOSPC`: either way the extraction says the volume is
    /// full, on small images of each (made one at a time).
    @Test func aFullVolumeIsFullOnEveryVolume() async throws {
        let big = Array(repeating: UInt8(7), count: 64 << 20)
        let files = [Array(repeating: UInt8(1), count: 20_000), big] + (0..<200).map { _ in Array(repeating: UInt8(3), count: 32_768) }
        let steps: [Step] = (0..<files.count).map { .file("f\($0)", $0) }
        for (fileSystem, size) in [(TestVolume.FileSystem.exFAT, "256k"), (.exFAT, "8m"), (.fat32, "40m"), (.apfs, "16m")] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let volume = try TestVolume(fileSystem, in: directory.url, size: size)
            defer { volume.remove() }
            let destination = try Destination(FilePath(volume.path("out").path(percentEncoded: false)))
            defer { destination.close() }
            do {
                try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast, stops: true))
                Issue.record("expected \(fileSystem) \(size) to fill")
            } catch let failure as ExtractionError<DiskError, DecodingFailure> {
                guard case let .disk(error) = failure else { throw failure }
                #expect(error.isVolumeFull, "\(fileSystem) \(size): \(error)")
            }
        }
    }
}

/// What exFAT's and FAT's free space says about their `EINVAL`.
@Suite struct VolumeSpaceTests {
    /// An overfilled exFAT volume answers a free count below 0 (`f_bavail` 0xFFFFFFFD, on a 256 KB image): that's no
    /// room, so its `EINVAL` is a full volume. It was taken for 16 GB free, and the write's `EINVAL` went unexplained.
    @Test func aFreeCountBeyondTheVolumeIsNone() {
        func volume(_ type: String, free: UInt64) -> (free: Int, cluster: Int)? {
            VolumeSpace.fatSpace(type: type, blocks: 64, available: free, blockSize: 4096)
        }
        let overfilled = volume("exfat", free: 0xFFFF_FFFD)
        #expect(overfilled?.free == 0 && overfilled?.cluster == 4096)
        #expect(VolumeSpace.code(EINVAL, space: overfilled, needed: 1) == ENOSPC)
        let roomy = volume("msdos", free: 8)
        #expect(roomy?.free == 8 * 4096)
        #expect(VolumeSpace.code(EINVAL, space: roomy, needed: 4096) == EINVAL)
        #expect(VolumeSpace.code(EINVAL, space: roomy, needed: 9 * 4096) == ENOSPC)
        #expect(volume("apfs", free: 0xFFFF_FFFD) == nil)
    }
}
