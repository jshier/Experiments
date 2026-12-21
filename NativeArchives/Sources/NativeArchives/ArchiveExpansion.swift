public import Disk
import Foundation
import NativeRar
import Synchronization

/// Archive Utility's expansion, on Disk's staging directories: what the Unwrap app and `unwrap` (without `-d`)
/// do. (Moved from the app, 2026-11-27.)
///
/// 1. The archive is opened with what the user has entered (``ArchiveError/credential(_:)`` is thrown here, before
///    anything is made, if it needs more).
/// 2. Staging directories an ended process left in the archive's folder are swept (`Destination.sweepAbandoned`).
/// 3. A staging directory is made beside the archive (`Destination.staging`), with the archive's quarantine (none for
///    a `.xip`, as Archive Utility and `xip --expand` leave its contents).
/// 4. The archive is extracted into it, counting into `progress`.
/// 5. It's published as Archive Utility publishes (`Destination.publishUnwrapped`): an archive with one top-level name
///    (counted as Archive Utility counts them, duplicates dropped included) has its item moved out under its own name;
///    several go in a folder named after the archive. Taken names become `NAME 2`, `NAME 3`.
///
/// On failure or cancellation the staging directory is discarded at once (renamed aside and removed in the background:
/// ``waitForRemovals()``); nothing appears beside the archive.
public enum ArchiveExpansion {
    /// What an expansion made.
    public struct Result: Sendable {
        /// What was published: the single top-level item, or the folder holding several.
        public var path: FilePath
        public var summary: ArchiveSummary
        /// How long it waited for others to make room (``ExpansionAdmission``) before anything was made: zero without an
        /// admission, or when it started at once.
        public var waited: Duration = .zero
    }

    /// Expands `archive` next to itself.
    ///
    /// - Parameters:
    ///   - options: The extraction's; the expansion sets what Archive Utility does (``ArchiveOptions/archiveUtility``,
    ///     keeping the first of entries with one name) and counts into `progress`.
    ///   - copiesQuarantine: Whether everything expanded gets the archive's quarantine, as Archive Utility gives it (a
    ///     `.xip`'s contents never do).
    ///   - admission: Where other expansions run at once (the app's ``ExpansionAdmission/shared``): this one waits, its
    ///     progress at `.waiting`, after the archive is opened and before anything is made, until it may start.
    @concurrent
    public static func expand(
        _ archive: FilePath, credentials: ArchiveCredentials = .init(), progress: ExtractionProgress = ExtractionProgress(),
        options: ArchiveOptions = .init(), copiesQuarantine: Bool = true, admission: ExpansionAdmission? = nil
    ) async throws(ArchiveError) -> Result {
        progress.setStage(.preparing)
        let opened = try Archive.open(absolute(archive), credentials: credentials)
        return try await expand(opened, progress: progress, options: options, copiesQuarantine: copiesQuarantine, admission: admission)
    }

    /// Expands an archive the caller opened (with keys ``Archive/open(_:credentials:)`` doesn't take: a key from a
    /// server, a signature check left out), next to itself; closes it.
    @concurrent
    package static func expand(
        _ opened: Archive, progress: ExtractionProgress = ExtractionProgress(), options: ArchiveOptions = .init(), copiesQuarantine: Bool = true,
        admission: ExpansionAdmission? = nil
    ) async throws(ArchiveError) -> Result {
        progress.setStage(.preparing)
        defer { opened.close() }
        let archive = absolute(opened.path)
        guard let admission else {
            return try await expandAdmitted(opened, at: archive, progress: progress, options: options, copiesQuarantine: copiesQuarantine, waited: .zero)
        }
        return try await admission.whileAdmitted(opened, into: archive.removingLastComponent(), options: options, progress: progress) { waited async throws(ArchiveError) in
            try await expandAdmitted(opened, at: archive, progress: progress, options: options, copiesQuarantine: copiesQuarantine, waited: waited)
        }
    }

    /// ``expand(_:progress:options:copiesQuarantine:admission:)`` once it may start.
    private static func expandAdmitted(
        _ opened: Archive, at archive: FilePath, progress: ExtractionProgress, options: ArchiveOptions, copiesQuarantine: Bool, waited: Duration
    ) async throws(ArchiveError) -> Result {
        let folder = archive.removingLastComponent().appending(folderName(for: archive))
        var destinationOptions = DestinationOptions()
        destinationOptions.quarantine = opened.format == .xip || !copiesQuarantine ? nil : Quarantine(copyingFrom: archive)
        destinationOptions.quarantinesDestination = true
        for removal in Destination.sweepAbandoned(in: archive.removingLastComponent()) {
            keep(removal)
        }
        let staging: Destination
        do throws(DiskError) {
            staging = try Destination.staging(for: folder, options: destinationOptions)
        } catch {
            // Nothing could be made beside the archive: said about the folder, not the staging directory's name.
            let failure = ArchiveError.disk(error)
            if let code = failure.systemCode, code == .readOnlyFileSystem || code == .permissionDenied || code == .notPermitted {
                throw .notWritable(folder: archive.removingLastComponent(), readOnlyVolume: code == .readOnlyFileSystem)
            }
            throw failure
        }
        var extraction = options
        extraction.archiveUtility = true
        // Collisions in a staging directory are the archive's own (a name twice, or two the volume treats as one): the
        // first is kept, as Archive Utility keeps it. Disk's claims find them all, so an item already there is a bug
        // to see, not a race to lose.
        extraction.disk.duplicates = .keepFirst
        extraction.existingItems = .fail
        extraction.disk.progress = progress
        do throws(ArchiveError) {
            let summary = try await opened.extract(into: staging, options: extraction)
            opened.close()
            if Task.isCancelled { throw .cancelled }
            progress.setStage(.publishing)
            let published: FilePath
            do throws(DiskError) {
                // One item or a folder from the archive's names, as Archive Utility counts them.
                published = try staging.publishUnwrapped(as: folder, topLevel: summary.topLevelNames)
            } catch {
                throw .disk(error)
            }
            progress.setStage(.done)
            return Result(path: published, summary: summary, waited: waited)
        } catch {
            progress.setStage(.discarding)
            opened.close()
            // Discarded at once (renamed aside, removed in the background), so the caller can report now; but a full
            // volume waits for its room back, or trying again fails the same way.
            if let removal = staging.discard() {
                keep(removal)
                if error.isVolumeFull { await removal.wait() }
            }
            progress.setStage(.done)
            throw error
        }
    }

    /// `path` absolute and without `.` or `..`: what's published (and reported) is a full path, and the archive's folder
    /// is never an empty path.
    static func absolute(_ path: FilePath) -> FilePath {
        (path.isAbsolute ? path : FilePath(FileManager.default.currentDirectoryPath).pushing(path)).lexicallyNormalized()
    }

    /// The archive's name without its extension, as Archive Utility names the folder: `Archive.zip` → `Archive`,
    /// `backup.tar.zip` → `backup.tar`; a compressed tar or cpio loses both (`site.tar.gz`, `site.tar.lz`, `site.tgz`,
    /// `site.cpio.gz`, `site.cpgz` → `site`; every compression ``ArchiveFormat`` reads by extension), and so does a
    /// wrapped StuffIt archive (`old.sit.hqx`, `old.sea.bin` → `old`); a RAR volume is named for its set
    /// (`backup.part03.rar` → `backup`, whichever volume was opened).
    public static func folderName(for archive: FilePath) -> String {
        guard let name = archive.lastComponent else { return "Archive" }
        if let set = RarArchive.volumeSet(ofFileNamed: name.string) {
            return usable(set.name, or: name.string)
        }
        // The stem's own extension, under a compression's: `.tar` or `.cpio` go too.
        if let ext = name.extension?.lowercased(), ArchiveFormat.compressionExtensions.contains(ext) {
            let stem = name.stem, lowered = stem.lowercased()
            for inner in [".tar", ".cpio"] where lowered.hasSuffix(inner) {
                return usable(String(stem.dropLast(inner.count)), or: name.string)
            }
        }
        let lowered = name.string.lowercased()
        for compound in [".sit.hqx", ".sit.bin", ".sea.hqx", ".sea.bin", ".sitx.hqx", ".sitx.bin"] where lowered.hasSuffix(compound) {
            return usable(String(name.string.dropLast(compound.count)), or: name.string)
        }
        return usable(name.stem, or: name.string)
    }

    /// The multi-volume set `archive` is named as part of (a RAR set's `name.partN.rar`, or `name.rar` and `name.r00` …
    /// `name.z99`), as a key equal for every volume of the set whatever its number's width or the names' case (the
    /// folder, the set's name, and its numbering, lowercased), or `nil` if the name isn't a volume's: any volume stands
    /// for the set, which expands once.
    ///
    /// - Parameter archive: An archive's path.
    /// - Returns: The set's key, or `nil`.
    public static func volumeSet(of archive: FilePath) -> String? {
        guard let name = archive.lastComponent, let set = RarArchive.volumeSet(ofFileNamed: name.string) else { return nil }
        return archive.removingLastComponent().appending(set.name + (set.isNewNumbering ? ".part#.rar" : ".rar")).string.lowercased()
    }

    /// `stem`, unless it can't name an item (empty, `.`, `..`: `..gz`, `...tar.gz`): then the whole name, as Archive
    /// Utility names it (made unique beside the archive: `..gz 2`).
    static func usable(_ stem: String, or name: String) -> String {
        stem.isEmpty || stem == "." || stem == ".." ? name : stem
    }

    /// The warning for what an expansion's volume couldn't hold that the user should know about, or `nil`: items not
    /// quarantined (Gatekeeper won't check them when they're opened), items not made, and files without their resource
    /// forks. Hard links made as copies and
    /// flags dropped change nothing the user relies on (Archive Utility fails the links): a tool logs those.
    public static func warning(for shortfalls: VolumeShortfalls) -> String? {
        var sentences: [String] = []
        if shortfalls.unquarantinedItems > 0 {
            let note = VolumeShortfalls(unquarantinedItems: shortfalls.unquarantinedItems).notes[0]
            sentences.append(ArchiveError.sentence(note) + " macOS won’t check them for malware when they’re opened.")
        }
        if shortfalls.unsupportedItems > 0 {
            sentences.append(ArchiveError.sentence(VolumeShortfalls(unsupportedItems: shortfalls.unsupportedItems).notes[0]))
        }
        if shortfalls.filesWithoutResourceForks > 0 {
            // A classic Mac application or document without its fork doesn't open.
            let note = VolumeShortfalls(filesWithoutResourceForks: shortfalls.filesWithoutResourceForks).notes[0]
            sentences.append(ArchiveError.sentence(note) + " Classic Mac applications and documents may not open without their forks.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    // MARK: Removals

    /// Removals of discarded and abandoned staging directories still running, for a process about to end to wait on.
    private static let removals = Mutex<[Removal]>([])

    /// Keeps `removal` for ``waitForRemovals()``, dropping finished ones: the expansion's own, and a client's (the app's
    /// sweep at launch of folders its journal names).
    public static func keep(_ removal: Removal) {
        removals.withLock { list in
            list.removeAll(where: \.isFinished)
            list.append(removal)
        }
    }

    /// Whether a removal is still running.
    public static var hasPendingRemovals: Bool { removals.withLock { $0.contains { !$0.isFinished } } }

    /// Waits for every removal started so far (an app quitting, a tool about to exit when it chooses to).
    public static func waitForRemovals() async {
        for removal in removals.withLock({ $0 }) {
            await removal.wait()
        }
    }
}
