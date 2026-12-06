import Disk
import Foundation
import NativeArchives
import Synchronization
import System

/// The folders where expansions run, in a file in Application Support, so a launch after the app ended without
/// finishing them (a crash, a force quit, a log out) sweeps what they left: a staging directory still `.partial-`, or a
/// discarded one still being removed (`Destination.sweepAbandoned`, which takes only what an ended process left).
///
/// A folder is written before its expansion makes anything there and stays until its expansion has ended and no
/// removal is running: removals aren't tracked by folder, so the journal is pruned whenever none is.
public final class SweepJournal: Sendable {
    /// The app's journal, in a folder named after the build ("Nunarchiver", "Nunarchiver Debug"): a Debug build running
    /// beside the Release one keeps its own, so neither overwrites the other's folders or sweeps after it.
    static let shared = SweepJournal(
        file: URL.applicationSupportDirectory.appending(path: "\(appName)/Sweep Folders.json")
    )

    /// The bundle's name (`CFBundleName`, the build's product name).
    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Nunarchiver"
    }

    private let file: URL
    /// The journal's folders, with how many expansions of this process run in each.
    private let folders: Mutex<[String: Int]>

    /// The journal kept in `file` (read now; written as folders come and go).
    public init(file: URL) {
        self.file = file
        let saved = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
        folders = Mutex(Dictionary(saved.map { ($0, 0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The folders written down, sorted.
    public var savedFolders: [String] {
        folders.withLock { $0.keys.sorted() }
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
    public func prune() {
        folders.withLock { pruneLocked(&$0) }
    }

    /// Sweeps every folder written down by an earlier process (at launch), the removals registered with
    /// `ArchiveExpansion` (quitting waits for them); the journal is pruned when they finish.
    public func sweepLeftovers() {
        let earlier = folders.withLock { $0.filter { $0.value == 0 }.map(\.key) }
        guard !earlier.isEmpty else { return }
        for folder in earlier {
            for removal in Destination.sweepAbandoned(in: FilePath(folder)) {
                ArchiveExpansion.keep(removal)
            }
        }
        Task.detached(priority: .utility) {
            await ArchiveExpansion.waitForRemovals()
            self.prune()
        }
    }

    /// Checked under the lock, so an expansion ending meanwhile (its removal registered before it decrements) is either
    /// seen as pending or still counted.
    private func pruneLocked(_ folders: inout [String: Int]) {
        guard !ArchiveExpansion.hasPendingRemovals else { return }
        let before = folders.count
        folders = folders.filter { $0.value > 0 }
        if folders.count != before { save(folders) }
    }

    private func save(_ folders: [String: Int]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(folders.keys.sorted()).write(to: file, options: .atomic)
        } catch {
            // Without the journal, a folder is still swept when something is next expanded there.
        }
    }
}
