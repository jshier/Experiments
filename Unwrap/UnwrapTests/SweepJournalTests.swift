import BytesTestSupport
import Darwin
import Disk
import Foundation
import NativeArchives
import System
import Testing
import Unwrap

/// The journal of folders where expansions run: written before an expansion makes anything, kept while one runs or a
/// removal is pending, read by the next launch. (What a sweep takes, only what an ended process left, is Disk's
/// `Destination.sweepAbandoned`, tested there.)
@Suite struct SweepJournalTests {
    /// Other suites' discards run in parallel, and the journal is pruned only when no removal is pending anywhere: wait
    /// for them, then prune, until `journal` is empty.
    private static func prunedEmpty(_ journal: SweepJournal) async -> Bool {
        for _ in 0..<100 {
            await ArchiveExpansion.waitForRemovals()
            await journal.prune()
            if journal.savedFolders.isEmpty { return true }
            // A removal started between the wait and the prune: wait for it on the next pass.
            await Task.yield()
        }
        return false
    }

    /// A process with this one's ID that started at another time: gone.
    private static let ended = ProcessMarker(name: ProcessMarker.current.name + "0")!

    @Test func `folders stay while an expansion runs there`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        // In a folder not made yet: the journal makes it.
        let file = directory.url.appending(path: "Support/Sweep Folders.json")
        let journal = SweepJournal(file: file)
        #expect(journal.savedFolders.isEmpty)
        journal.begin("/a/one")
        journal.begin("/a/one")
        journal.begin("/b/two")
        // Written at once: what a launch after a crash reads.
        #expect(SweepJournal(file: file).savedFolders == ["/a/one", "/b/two"])
        journal.end("/a/one")
        journal.end("/b/two")
        // One expansion still runs in `/a/one`: it stays, whatever's pruned (`/b/two` goes unless a removal is pending).
        await ArchiveExpansion.waitForRemovals()
        await journal.prune()
        #expect(journal.savedFolders.contains("/a/one"))
        #expect(SweepJournal(file: file).savedFolders.contains("/a/one"))
        journal.end("/a/one")
        #expect(await Self.prunedEmpty(journal))
        #expect(SweepJournal(file: file).savedFolders.isEmpty)
    }

    /// A launch sweeps the folders an earlier process wrote down, leaves everything else in them, and forgets them once
    /// the sweep's removals finish.
    @Test func `a launch sweeps what an earlier process wrote down`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let folder = directory.url.appending(path: "Expanded here")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept\n".utf8).write(to: folder.appending(path: "Archive.zip"))
        let file = directory.url.appending(path: "Sweep Folders.json")
        SweepJournal(file: file, process: Self.ended).begin(FilePath(folder.path(percentEncoded: false)))

        let launch = SweepJournal(file: file)
        #expect(launch.savedFolders == [folder.path(percentEncoded: false)])
        await launch.sweepLeftovers()
        #expect(await Self.prunedEmpty(launch))
        #expect(SweepJournal(file: file).savedFolders.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Archive.zip"])
    }

    /// The sweep runs beside a launch's expansions: one that ends first, or quitting, doesn't make the journal forget the
    /// folders it hasn't got to.
    @Test func `folders not swept yet stay, whatever ends first`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "Sweep Folders.json")
        SweepJournal(file: file, process: Self.ended).begin("/left")

        let launch = SweepJournal(file: file)
        launch.begin("/new")
        launch.end("/new")
        // `/new` goes once no removal is pending anywhere.
        for _ in 0..<100 where launch.savedFolders != ["/left"] {
            await ArchiveExpansion.waitForRemovals()
            await launch.prune()
        }
        #expect(launch.savedFolders == ["/left"])
        #expect(SweepJournal(file: file).savedFolders == ["/left"])
        await launch.sweepLeftovers()
        #expect(await Self.prunedEmpty(launch))
    }

    /// Two copies of the app at once: a launch and its quit leave the other's folders written down.
    @Test func `a running copy's folders are left to it`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "Sweep Folders.json")
        // Another process that's running: this one's parent.
        let other = try #require(ProcessMarker(runningWithID: getppid()))
        SweepJournal(file: file, process: other).begin("/other")

        let launch = SweepJournal(file: file)
        #expect(launch.savedFolders == [])
        await launch.sweepLeftovers()
        launch.begin("/own")
        launch.end("/own")
        #expect(await Self.prunedEmpty(launch))
        #expect(SweepJournal(file: file, process: other).savedFolders == ["/other"])
    }

    /// The one file earlier versions kept is swept and dropped.
    @Test func `an earlier version's journal is taken up`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "Sweep Folders.json")
        try Data(#"["/left"]"#.utf8).write(to: file)
        let launch = SweepJournal(file: file)
        #expect(launch.savedFolders == ["/left"])
        await launch.sweepLeftovers()
        #expect(launch.savedFolders == [])
    }

    /// A journal that can't be read (damaged, or from another version) is an empty one, not a failure.
    @Test func `an unreadable journal is empty`() throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "Sweep Folders.json")
        try Data("{not json".utf8).write(to: file)
        let journal = SweepJournal(file: file)
        #expect(journal.savedFolders.isEmpty)
        journal.begin("/c")
        #expect(SweepJournal(file: file).savedFolders == ["/c"])
    }
}
