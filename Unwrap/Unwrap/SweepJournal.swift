import Disk
import Foundation
import NativeArchives
import Synchronization
import System

/// The folders where expansions run, in a file in Application Support for each running copy of the app, so a launch after
/// one ended without finishing them (a crash, a force quit, a log out) sweeps what they left: a staging directory still
/// `.partial-`, or a discarded one still being removed (`Destination.sweepAbandoned`, which takes only what an ended
/// process left).
///
/// A copy changes only its own file, `NAME PROCESS.json` (Disk's `ProcessMarker`), and a launch takes up only those of
/// copies that have ended (and `NAME.json`, which 1.4 and earlier kept for them all): two running at once don't forget
/// each other's folders. An ended copy's file stays until its folders are swept.
///
/// Its calls wait for the disk: nothing here is for the main actor, and what the app asks from there is `@concurrent`.
///
/// A folder is written before its expansion makes anything there and stays until its expansion has ended and no
/// removal is running: removals aren't tracked by folder, so the journal is pruned whenever none is.
public final class SweepJournal: Sendable {
    /// The app's journal, in a folder named after the build ("Unwrap", "Unwrap Debug"): a Debug build running
    /// beside the Release one keeps its own, so neither overwrites the other's folders or sweeps after it.
    static let shared = SweepJournal(
        file: URL.applicationSupportDirectory.appending(path: "\(appName)/Sweep Folders.json")
    )

    /// The bundle's name (`CFBundleName`, the build's product name).
    public static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Unwrap"
    }

    /// The journals' name: each process's file is beside it.
    private let file: URL
    private let process: ProcessMarker
    /// This process's folders, with how many expansions run in each.
    private let folders = Mutex<[String: Int]>([:])

    /// The journal of `process` beside `file`.
    public init(file: URL, process: ProcessMarker = .current) {
        self.file = file
        self.process = process
    }

    /// The folders written down, by this process and by ended ones, sorted.
    public var savedFolders: [String] {
        Set((leftFiles() + [ownFile]).flatMap(Self.folders(in:))).sorted()
    }

    private var ownFile: URL {
        file.deletingLastPathComponent().appending(path: "\(file.deletingPathExtension().lastPathComponent) \(process.name).json")
    }

    /// The files of ended processes, and the one earlier versions shared.
    private func leftFiles() -> [URL] {
        MainThreadCalls.note("the sweep journal")
        let directory = file.deletingLastPathComponent(), prefix = file.deletingPathExtension().lastPathComponent + " "
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter { name in
            if name == file.lastPathComponent { return true }
            guard name.hasPrefix(prefix), name.hasSuffix(".json") else { return false }
            return ProcessMarker(name: String(name.dropFirst(prefix.count).dropLast(5))).map { $0 != process && $0.hasEnded } ?? false
        }.map { directory.appending(path: $0) }
    }

    private static func folders(in file: URL) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
    }

    /// An expansion is starting in `folder`: written down before anything is made there.
    public func begin(_ folder: FilePath) {
        folders.withLock { folders in
            let isNew = folders[folder.string] == nil
            folders[folder.string, default: 0] += 1
            if isNew { save(folders) }
        }
    }

    /// The expansion in `folder` ended (its discard's removal, if any, already registered with `ArchiveExpansion`).
    public func end(_ folder: FilePath) {
        folders.withLock { folders in
            folders[folder.string] = max((folders[folder.string] ?? 1) - 1, 0)
            pruneLocked(&folders)
        }
    }

    /// Drops the folders no expansion runs in, if no removal is running.
    @concurrent
    public func prune() async {
        folders.withLock { pruneLocked(&$0) }
    }

    /// Sweeps every folder written down by an ended process (at launch), the removals registered with `ArchiveExpansion`
    /// (quitting waits for them); drops those processes' files when they finish, and returns then. If this process ends
    /// first, they're the next launch's.
    @concurrent
    public func sweepLeftovers() async {
        let files = leftFiles()
        guard !files.isEmpty else { return }
        for folder in Set(files.flatMap(Self.folders(in:))).sorted() {
            for removal in Destination.sweepAbandoned(in: FilePath(folder)) {
                ArchiveExpansion.keep(removal)
            }
        }
        await ArchiveExpansion.waitForRemovals()
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    /// Checked under the lock, so an expansion ending meanwhile (its removal registered before it decrements) is either
    /// seen as pending or still counted.
    private func pruneLocked(_ folders: inout [String: Int]) {
        guard !ArchiveExpansion.hasPendingRemovals else { return }
        let before = folders.count
        folders = folders.filter { $0.value > 0 }
        if folders.count != before { save(folders) }
    }

    /// No folders, no file: what each copy leaves when it quits.
    private func save(_ folders: [String: Int]) {
        MainThreadCalls.note("the sweep journal")
        do {
            guard !folders.isEmpty else { return try FileManager.default.removeItem(at: ownFile) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(folders.keys.sorted()).write(to: ownFile, options: .atomic)
        } catch {
            // Without the journal, a folder is still swept when something is next expanded there.
        }
    }
}
