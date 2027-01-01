public import Bytes
import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The calling task's side of an extraction: describes the tree, entry by entry, in archive order.
///
/// Directories are made at once (each file's parent exists before the file is queued; parents an archive doesn't list
/// are made too). Files are queued for the writers. Links, special files, extended attributes, ACLs, and directories'
/// final metadata are recorded and made after the writers. Paths, link targets, and blobs are copied into one arena,
/// and the write queue copies each file's path into its own ring: nothing is allocated per entry (an ASCII path's
/// claim included; a non-ASCII one's folding allocates).
///
/// Every planned path is claimed (``ExtractionSettings/duplicates``): an entry that's the same item as an earlier one
/// on the destination's volume is dropped, replaces it, or fails, by the policy.
///
/// Every method checks first whether the extraction has stopped (a failure, cancellation) and throws its error if so.
/// With ``ExtractionSettings/stopsOnFirstFailure`` off, an entry that fails is recorded and the method returns
/// ``EntryToken`` with nothing to add to.
public struct Planner<Source: ContentSource>: ~Copyable {
    let context: ExtractionContext<Source>
    let destination: Destination
    let root: Int32
    private var directories: DirectoryTable
    /// The current entry's path, NUL-terminated.
    private let path = RawStorage(byteCount: Int(PATH_MAX) + 1, alignment: RawStorage.small)
    /// The last file's parent, resolved: its path and where its contents are made.
    private let lastParent = RawStorage(byteCount: Int(PATH_MAX) + 1, alignment: RawStorage.small)
    private var lastParentCount = -1
    private var lastParentResolved: (directory: Int32, leaf: Bool) = (-1, false)
    /// Whether the last `ensureDirectory` made its directory (`false`: it was there).
    private var madeLastDirectory = false
    /// Where the directories this planner makes get the quarantine at once (``quarantineMade(_:descriptor:count:)``):
    /// `/.vol/DEVICE/INODE/` of the destination, the directory by its identity (a rename of it changes nothing).
    /// `nil` without a quarantine, on a volume without persistent identities, or after an attempt failed: the directory
    /// pass sets it then, as it does on the directories that were there.
    private var quarantinePrefix: [UInt8]?
    /// Where the planner puts the folders that lanes give the quarantine (``quarantineLater(_:count:claim:)``), and how much of it
    /// they take.
    private var block: PreparedBlock?
    private var blockUsed = 0
    private let progress: ExtractionProgress.Slot?

    /// NUL-terminated paths, link targets, and blobs, appended.
    var arena: [UInt8] = []
    var links: [LinkRecord] = []
    var hardLinks: [HardLinkRecord] = []
    /// The metadata of the copies among `hardLinks`.
    var copies: [EntryMetadata] = []
    var specials: [SpecialRecord] = []
    var deferred: [DeferredEntry] = []
    var fixes: [DirectoryFix] = []
    var report = ExtractionReport<Source.Failure>()
    /// Room for every phase at once: one allocation, not one per growth (8 phases outgrew the default's 6).
    var phases = [ExtractionPhase: Double](minimumCapacity: ExtractionPhase.allCases.count)
    /// The blob last appended to: its entry, kind, and where it ended in the arena.
    private var lastBlob: (entry: Int, isACL: Bool, end: Int) = (-1, false, -1)
    // The large file being planned.
    private var largeFile = -1
    private var largePiece = 0
    /// Where its next piece starts.
    private var largeNext = 0
    private var largeBridge = Bridge<Source.Contents>()
    /// Bytes of the bridge's pieces that have no job.
    private var largeBridgedBytes = 0
    /// ``Sys/holeBlockSize(_:)`` for the destination, asked at the first sparse file; -1 before.
    private var holeBlockSize = -1
    /// Its pieces' jobs: a sparse file's are of their own kind.
    private var largeKind = WriteJob<Source.Contents>.Kind.piece

    // Duplicates.
    let policy: DuplicatePolicy
    private let restoresTimestamps: Bool
    private var claims = ClaimTable()
    /// A non-ASCII name's folded bytes.
    private var foldScratch: NameFold.Scratch?
    /// What a directory made on the way to the current entry collided with: `parent()` throws its error, and the entry
    /// is dropped or refused (``entryFailed(_:tag:count:bytes:attachments:)``).
    private var collision: Collision?
    /// The claim the last `ensureDirectory` made or merged into.
    private var lastDirectoryClaim = -1
    /// Whether an entry listed the archive's root, and its fix (or -1).
    private var rootListed = false
    private var rootFix = -1
    /// The last entry dropped as a duplicate: its path in the arena (attachments by path for it are dropped too).
    private var lastDropped = (start: -1, count: 0)
    /// Hard-link targets moved to hidden names (a superseded file other names link to): arena offset to arena offset.
    private var redirects: [Int: Int] = [:]
    /// Earlier items later entries set aside (``DuplicatePolicy/keepLast``): a few per archive at most.
    var asides: [PendingAside] = []
    /// Files displaced by a later entry (``DuplicatePolicy/keepLast``) after their writers started them: their
    /// sequence numbers, and the hidden name each was kept under (-1: removed). A displaced file its source deferred
    /// is written under that name, or dropped, when it's queued again (``requeueDeferred(_:)``).
    private var displaced: [Int: Int] = [:]
    /// Parked files taken for queueing again (``deferredTags()``), in push order: what ``requeueDeferred(_:)`` queues.
    private var requeueing: [ParkedJob] = []
    /// Two paths for a job: its own and the earlier item's it sets aside.
    private var twoPaths: RawStorage?
    /// The archive's top-level names (after stripping).
    var topLevel = TopLevelNames()
    /// Leading components every entry path and path-named target loses (``ExtractionSettings/strippedComponents``).
    let strippedComponents: Int
    /// Whether the last ``setPath(_:)`` stripped its path to nothing: the entry is skipped (``strippedEntry(bytes:attachments:)``).
    private var strippedAway = false
    /// Whether the directory pass ran to its end (else directories that were there get their modes back without it).
    var directoriesDone = false

    private enum Collision {
        /// Dropped (``DuplicatePolicy/keepFirst``).
        case drop
        /// Failed without stopping.
        case refuse(DiskError)
    }

    /// What the claims say about an entry.
    private enum Decision {
        /// No earlier entry is the same item: claim it.
        case claim
        /// Directories, merged: the earlier's claim.
        case merge(Int)
        case drop
        case refuse(DiskError)
        /// The entry replaces the earlier one (``DuplicatePolicy/keepLast``): its claim.
        case replace(Int)
    }

    struct LinkRecord {
        var path: Int
        var count: Int
        /// The target in the arena, or -1 while a reserved link has none (``Planner/fillSymbolicLink(_:target:)``).
        var target: Int
        var metadata: EntryMetadata
        var deferred: Int
        var tag: Int
        /// Replaced by a later entry: not made.
        var struck = false
        /// An earlier item to set aside before it's made, after the writers (an index in `asides`), or -1.
        var aside = -1
        /// Struck because its target failed (``Planner/fillSymbolicLink(_:target:)``): what it replaced is still set
        /// aside (it was counted replaced).
        var targetFailed = false
    }

    struct HardLinkRecord {
        var path: Int
        var target: Int
        var tag: Int
        var struck = false
        var aside = -1
        /// Its target is a symbolic link (a tar link to one): made after the symbolic links, linking the link itself.
        var toLink = false
        /// The target file's slot in ``FileIdentities`` (checked before a refused link is copied), or -1.
        var targetIdentity = -1
        /// A copy (``Planner/fileCopy(_:ofPath:metadata:tag:)``): its metadata's index in `copies`; -1 for a link.
        var copy = -1
        /// A link to a copy (or to such a link): the copy's record, so a copy of this link copies the copy's source
        /// (copies are made in parallel, none from another); -1 otherwise.
        var linkedCopy = -1
        /// A copy whose source path had nothing planned when the copy was: it may copy a file already in the
        /// destination, but not one a later entry makes there (checked before the copies are made).
        var sourceUnplanned = false

        /// A file copy (``Planner/fileCopy(_:ofPath:metadata:tag:)``), not a hard link.
        var isFileCopy: Bool { copy >= 0 }
    }

    struct SpecialRecord {
        var path: Int
        var count: Int
        var kind: SpecialFileKind
        var metadata: EntryMetadata
        var tag: Int
        var struck = false
        var aside = -1
    }

    struct DeferredEntry {
        enum Kind { case file, directory, link }
        var kind: Kind
        var path: Int
        var count: Int
        var metadata: EntryMetadata
        var extendedAttributes = 0..<0
        var accessControlList = 0..<0
        var tag: Int
        /// Only attachments, for an entry planned earlier without them (``addAttachments(attributes:accessControlList:toPath:tag:)``):
        /// its mode, times, and flags are left as its writer set them. (`metadata` holds only the file's own modification time, to put
        /// back once a resource fork is written, which changes it.)
        var attachmentsOnly = false
        /// Its entry was dropped or replaced: not applied.
        var struck = false
        /// The attachments-by-path record before this one for the same claim, or -1.
        var previous = -1
        /// The file's slot in ``FileIdentities``, or -1 (attachments by path to a file planned without them).
        var identity = -1
        /// Attachments by path: the path (in the arena) of the file planned there, for the links made to it and whether it was made
        /// (``ExtractionContext/notMade``); or -1 (a directory, or not resolved yet: ``resolveAttachmentTargets()``).
        var file = -1
        /// The file's source writes its resource fork: a fork among these attributes is passed over (a duplicate).
        var forked = false
    }

    struct DirectoryFix {
        var path: Int
        var count: Int
        var descriptor: Int32
        var metadata: EntryMetadata
        var depth: Int
        var deferred: Int
        var tag: Int
        /// The directory wasn't made with this entry's mode (it was there, or was made as an entry's parent before the
        /// archive listed it): its mode is set whatever `mkdir` would have left.
        var setsMode = false
        /// A parent the archive didn't list, made on the way to an entry: it gets the quarantine, nothing else.
        var quarantineOnly = false
        /// It has the quarantine already: the planner saw to it when it made the directory.
        var quarantined = false
        /// A later listing of the same directory replaced it (``DuplicatePolicy/keepLast``).
        var struck = false
        /// A directory that was there, lent its owner's permissions (0700) for its contents: its mode is put back, and
        /// nothing else (it isn't the extraction's).
        var restoresMode: mode_t?
    }

    init(_ context: ExtractionContext<Source>) {
        self.context = context
        destination = context.destination
        root = context.destination.root
        directories = DirectoryTable()
        progress = context.options.progress?.slot(0)
        policy = context.options.duplicates
        restoresTimestamps = context.options.restoresTimestamps
        strippedComponents = max(0, context.options.strippedComponents)
        arena.reserveCapacity(1 << 16)
        var info = stat()
        if context.destination.options.quarantine != nil, context.destination.identifiesFiles, Sys.fstat(root, &info) == 0 {
            quarantinePrefix = Array("/.vol/\(info.st_dev)/\(info.st_ino)/".utf8)
        }
    }

    /// An entry's metadata as it's applied: without its times if the settings say so (``ExtractionSettings/restoresTimestamps``).
    @inline(__always)
    private func dated(_ metadata: EntryMetadata) -> EntryMetadata {
        if restoresTimestamps { return metadata }
        var metadata = metadata
        metadata.times = EntryTimes()
        return metadata
    }

    // MARK: Failures

    /// Throws the extraction's stopping failure, if it has one.
    @inline(__always)
    private func checkStopped() throws(DiskError) {
        if context.isStopped, let failure = context.stoppingDiskFailure { throw failure }
    }

    /// An entry failed: stops (throws) or records it, by the options. An entry whose parent collided with an earlier
    /// entry (``collision``) is dropped or refused instead, as the policy says.
    ///
    /// - Parameters:
    ///   - count: The entry's path length (the path buffer).
    ///   - bytes: Its contents' size, for the progress of a dropped or refused entry.
    ///   - attachments: Whether the entry was planned with attachments: the token returned takes them (and ignores
    ///     them).
    /// - Returns: A token for the attachments of an entry that isn't made, or ``EntryToken/none`` for one planned without.
    @discardableResult
    private mutating func entryFailed(_ error: DiskError, tag: Int, count: Int = 0, bytes: Int = 0, attachments: Bool = false) throws(DiskError) -> EntryToken {
        if let collision {
            self.collision = nil
            switch collision {
            case .drop: return dropped(count, bytes: bytes, attachments: attachments)
            case let .refuse(error): return refused(error, count: count, tag: tag, bytes: bytes, attachments: attachments)
            }
        }
        if context.options.stopsOnFirstFailure {
            context.fail(.disk(error), path: currentPath, tag: tag)
            throw error
        }
        context.fail(.disk(error), path: currentPath, tag: tag)
        return attachments ? ignoredAttachments() : .none
    }

    /// The current entry is dropped as a duplicate: counted (and done, in the progress).
    private mutating func dropped(_ count: Int, bytes: Int, attachments: Bool, countsProgress: Bool = true) -> EntryToken {
        report.duplicatesDropped += 1
        if countsProgress { progress?.add(entries: 1, bytes: bytes) }
        if count > 0 {
            lastDropped = (storePath(count), count)
            claimDropped(count, start: lastDropped.start)
        }
        return attachments ? ignoredAttachments() : .none
    }

    /// The current entry was stripped to nothing (``ExtractionSettings/strippedComponents``): skipped, not counted in
    /// the report, done in the progress; its attachments go nowhere.
    private mutating func strippedEntry(bytes: Int = 0, attachments: Bool = false) -> EntryToken {
        progress?.add(entries: 1, bytes: bytes)
        return attachments ? ignoredAttachments() : .none
    }

    /// The current entry fails without stopping the extraction (done, in the progress). Its attachments by path that
    /// follow go with it, as a dropped entry's do.
    private mutating func refused(_ error: DiskError, count: Int, tag: Int, bytes: Int, attachments: Bool, countsProgress: Bool = true) -> EntryToken {
        context.failWithoutStopping(.disk(error), path: currentPath, tag: tag)
        if countsProgress { progress?.add(entries: 1, bytes: bytes) }
        if count > 0 {
            lastDropped = (storePath(count), count)
            claimDropped(count, start: lastDropped.start)
        }
        return attachments ? ignoredAttachments() : .none
    }

    /// A file planned `hardLinked` whose parent collided (``collision``): dropped or refused as the policy says, but
    /// written under a hidden name (its links made from there), so its progress comes from its writer. `false` if no
    /// collision is pending (the error is the entry's own).
    private mutating func hiddenAfterCollision(_ count: Int, tag: Int, bytes: Int) -> Bool {
        guard let collision else { return false }
        self.collision = nil
        switch collision {
        case .drop: _ = dropped(count, bytes: bytes, attachments: false, countsProgress: false)
        case let .refuse(error): _ = refused(error, count: count, tag: tag, bytes: bytes, attachments: false, countsProgress: false)
        }
        return true
    }

    /// A token whose attachments go nowhere (a struck record): for an entry that won't be made.
    private mutating func ignoredAttachments() -> EntryToken {
        deferred.append(DeferredEntry(kind: .file, path: 0, count: 0, metadata: EntryMetadata(), tag: -1, struck: true))
        return EntryToken(deferred: deferred.count - 1, path: -1)
    }

    // Unsafe (both properties below): the path buffer as a C string, which `PathRef` measures (`strlen`); `currentRef`
    // keeps the pointer. Safe: every entry method calls `setPath`, which writes a path and its NUL, before anything
    // reads these; the buffer is the planner's, `PATH_MAX + 1` bytes, and a reference is read only while the planner
    // is in the call that made it (the path still there).
    /// The path buffer, NUL-terminated (set by `setPath`).
    private var currentPath: String { unsafe PathRef(cString: path.base.assumingMemoryBound(to: CChar.self)).string }
    private var currentRef: PathRef { unsafe PathRef(cString: path.base.assumingMemoryBound(to: CChar.self)) }

    // MARK: Paths

    /// Copies `entry` into the path buffer, NUL-terminated, less its first ``strippedComponents`` components; with
    /// nothing left (the root entry too, when stripping), ``strippedAway`` is set and the buffer holds the empty path.
    @inline(__always)
    private mutating func setPath(_ entry: borrowing EntryPath) -> Int {
        var entryBytes = entry.bytes
        if strippedComponents > 0 {
            guard let start = EntryPath.strippedStart(of: entryBytes, components: strippedComponents) else {
                strippedAway = true
                // Unsafe: stores the empty path's NUL. Safe: offset 0, within the buffer.
                unsafe path.base.storeBytes(of: 0, toByteOffset: 0, as: UInt8.self)
                return 0
            }
            entryBytes = entryBytes.extracting(droppingFirst: start)
        }
        strippedAway = false
        let count = entryBytes.byteCount
        entryBytes.withUnsafeBytes { bytes in
            // Unsafe: copies the entry's bytes into the path buffer. Safe: `count` is under `PATH_MAX` (an
            // `EntryPath`) and the buffer holds `PATH_MAX + 1`; the span's buffer is valid inside `withUnsafeBytes`
            // and, with `count > 0`, not `nil`.
            if count > 0 { unsafe path.base.copyMemory(from: bytes.baseAddress!, byteCount: count) }
        }
        // Unsafe: stores the NUL after the path. Safe: offset `count`, at most `PATH_MAX - 1`, within the buffer.
        unsafe path.base.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        return count
    }

    /// Counts the entry's first component among the archive's top-level names (the root entry left out).
    @inline(__always)
    private mutating func noteTopLevel(_ count: Int) {
        guard count > 0, !topLevel.hasOthers else { return }
        let bytes = Self.prefix(path, count)
        var end = 0
        while end < count, bytes.byte(at: end) != 0x2F {
            end += 1
        }
        topLevel.add(bytes.extracting(0..<end))
    }

    /// The first `count` bytes of `storage` (the path buffer or the last parent's), borrowing the storage, not the
    /// planner, so the planner's tables can change while the span is alive. Callers don't keep one across a change to
    /// the storage's bytes (`setPath`, `ensureDirectory`'s NUL).
    @inline(__always) @_lifetime(borrow storage)
    private static func prefix(_ storage: RawStorage, _ count: Int) -> RawSpan {
        storage.bytes(0..<count)
    }

    /// Appends `count` bytes of the path buffer to the arena, NUL-terminated: its offset.
    private mutating func storePath(_ count: Int) -> Int {
        let offset = arena.count
        arena.append(copying: Self.prefix(path, count))
        arena.append(0)
        return offset
    }

    /// The parent of the entry whose path is the first `count` bytes of the path buffer: its length (the last `/`'s
    /// offset; 0 or less for none), whether it's the last entry's parent, and its descriptor if the table has it
    /// (looked up only when it isn't the last parent).
    @inline(__always)
    private func findParent(_ count: Int) -> (slash: Int, isLast: Bool, known: Int32?) {
        // The path buffer holds the current path's `count` bytes (the caller's contract), `count` under `PATH_MAX`.
        let bytes = Self.prefix(path, count)
        var slash = count - 1
        while slash >= 0, bytes.byte(at: slash) != 0x2F {
            slash -= 1
        }
        guard slash > 0 else { return (slash, false, nil) }
        // The usual case: the same parent as the last entry's (archives keep a directory's entries together).
        let parent = bytes.extracting(0..<slash)
        if slash == lastParentCount, Self.prefix(lastParent, slash).bytesEqual(parent) { return (slash, true, nil) }
        return (slash, false, directories.lookup(parent))
    }

    /// Where the entry whose path is the first `count` bytes of the path buffer is made: its parent's descriptor and
    /// the name's offset, or the destination and 0. Makes parents that aren't there (checking each one that is).
    private mutating func parent(_ count: Int) throws(DiskError) -> (directory: Int32, leaf: Int) {
        let (slash, isLast, known) = findParent(count)
        guard slash > 0 else { return (root, 0) }
        if isLast { return lastParentResolved.leaf ? (lastParentResolved.directory, slash + 1) : (root, 0) }
        var descriptor = known
        if descriptor == nil {
            try ensureAncestors(slash)
            descriptor = try ensureDirectory(slash, mode: 0o755, listed: false)
        }
        let resolved = descriptor ?? -1
        // Unsafe: copies the parent's `slash` bytes into the last parent's buffer. Safe: within the path, under
        // `PATH_MAX`, into a separate buffer of `PATH_MAX + 1` bytes.
        unsafe lastParent.base.copyMemory(from: path.base, byteCount: slash)
        lastParentCount = slash
        lastParentResolved = resolved >= 0 ? (resolved, true) : (root, false)
        return resolved >= 0 ? (resolved, slash + 1) : (root, 0)
    }

    /// Makes (or checks) the directories above the one whose path is the first `count` bytes of the path buffer, from the topmost that isn't
    /// known down: each finds its own parent known then. (Each making its parent first went as deep as the path, and a file some hundred
    /// folders down took more than a task's stack: 2027-01-01.)
    private mutating func ensureAncestors(_ count: Int) throws(DiskError) {
        // The topmost whose parent is known, or is the destination.
        var end = count
        while true {
            let (slash, isLast, known) = findParent(end)
            if slash <= 0 || isLast || known != nil { break }
            end = slash
        }
        while end < count {
            try ensureDirectory(end, mode: 0o755, listed: false)
            end += 1
            while Self.prefix(path, count).byte(at: end) != 0x2F {
                end += 1
                if end == count { return }
            }
        }
    }

    /// Makes (or checks) the directory whose path is the first `count` bytes of the path buffer, and its parents. Its
    /// claim is checked first (only here, on a `DirectoryTable` miss): a file, link, or special file planned at that
    /// path stops it (``collision``), unless the policy replaces it.
    ///
    /// - Parameter listed: Whether the archive lists the directory (``directory(_:metadata:attachments:tag:)`` records
    ///   what it gets at the end). A parent made on the way to an entry isn't listed: if this call makes it, it gets
    ///   the destination's quarantine at the end (as the files in it do), and nothing else.
    /// - Returns: Its descriptor if directories are opened, else -1.
    @discardableResult
    private mutating func ensureDirectory(_ count: Int, mode: mode_t, listed: Bool) throws(DiskError) -> Int32 {
        // Unsafe (the next three): NUL-terminates the prefix in the path buffer, restoring the byte after. Safe: the
        // buffer holds a path longer than `count` (or `count` bytes and its NUL): offset `count` is within it.
        let saved = unsafe path.base.load(fromByteOffset: count, as: UInt8.self)
        unsafe path.base.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        defer { unsafe path.base.storeBytes(of: saved, toByteOffset: count, as: UInt8.self) }
        let (directory, leaf) = try parent(count)
        let hash = fold(count)
        var merged = -1
        var replacing = -1
        switch try decide(findClaim(count, hash: hash), later: .directory, count: count) {
        case .claim: break
        case let .merge(index): merged = index
        case .drop:
            collision = .drop
            throw .notADirectory(currentPath)
        case let .refuse(error):
            collision = .refuse(error)
            throw error
        case let .replace(index):
            // A symbolic link or special file (made after the writers: nothing there yet), struck. One that was to set a
            // file aside first stands for that file, which a directory doesn't replace.
            if pendingAside(of: index) {
                collision = .refuse(.notADirectory(currentPath))
                throw .notADirectory(currentPath)
            }
            _ = try displace(index)
            replacing = index
        }
        // Unsafe: the name's C string in the path buffer. Safe: `leaf` is within the prefix, NUL-terminated above.
        let name = unsafe path.base.advanced(by: leaf).assumingMemoryBound(to: CChar.self)
        let outcome: Destination.DirectoryOutcome
        do throws(DiskError) {
            // Unsafe: passes it on. Safe: valid for the call (the buffer is the planner's).
            outcome = try unsafe destination.makeDirectory(directory, name, mode: mode, path: currentRef)
        } catch {
            // The link it replaced is struck and counted: a later entry there finds nothing planned.
            if replacing >= 0 { claims[replacing].kind = .vacant }
            throw error
        }
        let made = outcome == .made
        madeLastDirectory = made
        var descriptor: Int32 = -1
        if destination.options.directoryResolution == .descriptors {
            // Unsafe and safe as above.
            descriptor = unsafe Sys.openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | destination.openBeneath)
            // At the descriptor limit: its contents use paths from the destination.
            if descriptor < 0 { descriptor = -1 }
        }
        directories.insert(Self.prefix(path, count), descriptor: descriptor, isNew: made)
        var stored = -1
        if merged >= 0 {
            lastDirectoryClaim = merged
        } else {
            stored = storePath(count)
            let claim = Claim(hash: hash, start: stored, count: count, kind: .directory, index: -1)
            if replacing >= 0 {
                claims[replacing] = claim
                lastDirectoryClaim = replacing
            } else {
                lastDirectoryClaim = claims.insert(claim)
            }
        }
        // A directory just made gets the quarantine now: one call while its path is at hand, not three (open, set, close) in
        // the directory pass.
        var quarantined = false
        if made, let quarantine = destination.options.quarantine, quarantinePrefix != nil {
            quarantined = descriptor >= 0 ? quarantineMade(quarantine, descriptor: descriptor) : quarantineLater(count, claim: lastDirectoryClaim)
            if quarantined { claims[lastDirectoryClaim].flags |= Claim.quarantined }
        }
        if made, !listed, destination.options.quarantine != nil, !quarantined {
            fixes.append(DirectoryFix(
                path: stored >= 0 ? stored : storePath(count), count: count, descriptor: descriptor, metadata: EntryMetadata(), depth: depth(count),
                deferred: -1, tag: -1, quarantineOnly: true
            ))
        }
        if case let .lent(mode) = outcome, !listed {
            // One that was there, read-only (the user's): its mode put back at the end, unless the archive lists it
            // (then the listing's mode is set, and this fix struck: `directory(_:metadata:attachments:tag:)`).
            fixes.append(DirectoryFix(
                path: stored >= 0 ? stored : storePath(count), count: count, descriptor: descriptor, metadata: EntryMetadata(), depth: depth(count),
                deferred: -1, tag: -1, restoresMode: mode
            ))
            if claims[lastDirectoryClaim].flags & Claim.listed == 0, claims[lastDirectoryClaim].index < 0 {
                claims[lastDirectoryClaim].index = Int32(fixes.count - 1)
            }
        }
        return descriptor
    }

    /// Sets the quarantine on the directory this planner just made and has open.
    ///
    /// - Returns: Whether it's set. If not, the directory pass sets it as before, and reports the failure (or counts the volume's
    ///   shortfall) then; the planner tries no more.
    private mutating func quarantineMade(_ quarantine: Quarantine, descriptor: Int32) -> Bool {
        if quarantine.apply(descriptor) == nil { return true }
        quarantinePrefix = nil
        return false
    }

    /// Has a lane set the quarantine on the directory this planner just made, its path the path buffer's first `count` bytes: as many
    /// calls as there are folders, which kept everybody waiting for the planner (30,000 of Xcode's; `Disk/RESULTS.md`, 2027-01-01).
    ///
    /// The folder is found from the destination's identity (``quarantinePrefix``) following no link (`XATTR_NOFOLLOW_ANY`; entry paths
    /// have no `..`), as the directory pass would open it from the destination's descriptor.
    ///
    /// - Returns: Whether a lane does it; if that fails, ``unmarkedFolders()`` leaves it to the directory pass. `false` (a path too long,
    ///   or an earlier failure) leaves it to the pass at once.
    private mutating func quarantineLater(_ count: Int, claim: Int) -> Bool {
        guard let prefix = quarantinePrefix, prefix.count + count < Int(PATH_MAX) else { return false }
        guard !context.leavesFolders.load(ordering: .relaxed) else {
            quarantinePrefix = nil
            return false
        }
        let need = PreparedFile.need(pathCount: prefix.count + count, byteCount: 0)
        if let block, block.isIdle { blockUsed = 0 }
        if block == nil || blockUsed + need > PreparedBlock.byteCount {
            block = context.lanes.blockAtOnce(after: block.take())
            blockUsed = 0
        }
        guard let block else { return false }
        let start = blockUsed + MemoryLayout<PreparedFile>.size
        // Unsafe (the three below): the prefix, the path, and a NUL into the block. Safe: `need` bytes from `blockUsed` are within it
        // (just checked) and hold the record and them, and are the planner's own until the record is published; the path buffer holds
        // `count` bytes.
        prefix.withUnsafeBytes { unsafe (block.base + start).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        unsafe (block.base + start + prefix.count).copyMemory(from: path.base, byteCount: count)
        unsafe (block.base + start + prefix.count + count).storeBytes(of: 0, as: UInt8.self)
        let record = PreparedFile.markingFolder(at: start, count: prefix.count + count, claim: claim)
        block.append(record, at: blockUsed)
        let offset = blockUsed
        blockUsed = record.end
        context.lanes.publish(block, at: offset, first: true)
        return true
    }

    /// After a stop, when no directory pass comes: the folders whose quarantine no lane has set get it now. They may have their files,
    /// which have it, and a bundle is judged by its folder's. Errors are ignored: the extraction's failure is what's reported.
    mutating func quarantineFoldersLeft() {
        guard let quarantine = destination.options.quarantine else { return }
        let folders = context.foldersLeft.withLock { folders in defer { folders = [] }; return folders }
        arena.withUnsafeBytes { bytes in
            for index in folders {
                // Unsafe (the two below): the folder's path, a C string in the arena, to `openat`. Safe: `storePath`'s NUL-terminated copy, in
                // the array's buffer, valid inside this closure.
                let path = unsafe bytes.baseAddress!.advanced(by: claims[index].start).assumingMemoryBound(to: CChar.self)
                let folder = unsafe Sys.openat(destination.root, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | destination.openBeneath)
                guard folder >= 0 else { continue }
                _ = quarantine.apply(folder)
                Sys.close(folder)
            }
        }
    }

    /// Folders whose quarantine a lane couldn't set get it in the directory pass: after the lanes are done, before the passes.
    mutating func unmarkedFolders() {
        for index in context.foldersLeft.withLock({ folders in defer { folders = [] }; return folders }) {
            claims[index].flags &= ~Claim.quarantined
            let claim = claims[index]
            if claim.index >= 0 {
                fixes[Int(claim.index)].quarantined = false
            } else {
                let count = Int(claim.count)
                let depth = arena[claim.start..<(claim.start + count)].count { $0 == 0x2F } + 1
                fixes.append(DirectoryFix(
                    path: claim.start, count: count, descriptor: -1, metadata: EntryMetadata(), depth: depth, deferred: -1, tag: -1, quarantineOnly: true
                ))
            }
        }
    }

    /// How deep the directory at the first `count` bytes of the path buffer is: its components.
    private func depth(_ count: Int) -> Int {
        let bytes = Self.prefix(path, count)
        var slashes = 0
        for index in 0..<count where bytes.byte(at: index) == 0x2F {
            slashes += 1
        }
        return slashes + (count > 0 ? 1 : 0)
    }

    // MARK: Claims

    /// The generous fold's hash of the path buffer's first `count` bytes.
    @inline(__always)
    mutating func fold(_ count: Int) -> UInt64 {
        NameFold.hash(Self.prefix(path, count), scratch: &foldScratch)
    }

    /// The claim the volume says is the same item as the path buffer's first `count` bytes (NUL-terminated there), or
    /// -1. Candidates are claims with the same hash; each is confirmed by the volume (`Destination.sameItem`).
    ///
    /// - Parameter dropped: Find only entries dropped or refused as duplicates (else they're passed over).
    mutating func findClaim(_ count: Int, hash: UInt64, dropped: Bool = false) throws(DiskError) -> Int {
        var cursor = claims.cursor(hash)
        while let index = claims.next(hash, &cursor) {
            let kind = claims[index].kind
            guard kind != .vacant, (kind == .dropped) == dropped else { continue }
            if try sameItem(count, as: index) { return index }
        }
        return -1
    }

    /// Claims the current entry (its first `count` bytes in the path buffer, stored at `start`) as dropped or refused.
    private mutating func claimDropped(_ count: Int, start: Int) {
        claims.insert(Claim(hash: fold(count), start: start, count: count, kind: .dropped, index: -1))
    }

    /// Whether claim `index`'s path and the path buffer's first `count` bytes are one item on the volume.
    private func sameItem(_ count: Int, as index: Int) throws(DiskError) -> Bool {
        let claim = claims[index]
        let earlierCount = Int(claim.count)
        let earlier = arena.span.bytes.extracting(claim.start..<(claim.start + earlierCount))
        // The same bytes: one item on every volume.
        if earlierCount == count, earlier.bytesEqual(Self.prefix(path, count)) { return true }
        let destination = destination, probe = context.probe
        // Unsafe: the path buffer as a C string. Safe: it holds `count` bytes and a NUL (the caller's contract), and
        // nothing changes it during the call below.
        let current = unsafe path.base.assumingMemoryBound(to: CChar.self)
        // Unsafe (the next two): the earlier path's NUL-terminated copy, and `current`, to `sameItem`. Safe: the copy
        // is valid inside the body; `current` as above.
        return try unsafe CString.with(earlier) { earlierPath throws(DiskError) -> Bool in
            try unsafe destination.sameItem(earlierPath, count: earlierCount, current, count: count, probe: probe)
        }
    }

    /// What the policy does with an entry of kind `later` given the claim it collides with (`found`, or -1).
    private func decide(_ found: Int, later: ClaimKind, count: Int) -> Decision {
        guard found >= 0 else { return .claim }
        let earlier = claims[found].kind
        if earlier == .directory, later == .directory { return .merge(found) }
        switch policy {
        case .keepFirst:
            return .drop
        case .fail:
            return .refuse(later == .directory ? .notADirectory(currentPath) : .exists(currentPath))
        case .keepLast:
            // A file never replaces a directory, and a directory never replaces a file (a symbolic link, yes: the
            // plan's rule; a special file isn't a link, so it stays and the directory fails).
            if earlier == .directory { return .refuse(.exists(currentPath)) }
            if later == .directory, earlier != .symbolicLink { return .refuse(.notADirectory(currentPath)) }
            // The large file being planned can't be waited for by a file (its pieces come after this entry); links and
            // special files set it aside after the writers.
            if later == .file, earlier == .largeFile, largeFile >= 0, context.largeFiles[largeFile].sequence == Int(claims[found].index) {
                return .refuse(.exists(currentPath))
            }
            return .replace(found)
        }
    }

    /// Whether the entry of claim `index` (a link, hard link, or special file) is to set an earlier file aside first.
    private func pendingAside(of index: Int) -> Bool {
        let claim = claims[index]
        let record = Int(claim.index)
        return switch claim.kind {
        case .symbolicLink: links[record].aside >= 0
        case .hardLink: hardLinks[record].aside >= 0
        case .special: specials[record].aside >= 0
        default: false
        }
    }

    /// Takes the entry of claim `index` out of the plan, for the later entry that replaces it
    /// (``DuplicatePolicy/keepLast``): a queued file superseded (its writer skips it), one under way to be waited for
    /// and set aside, a link or special file struck; whatever it carried (its deferred record, attachments by path)
    /// struck with it. A file other names link to is kept, under a hidden name.
    ///
    /// - Returns: What the later entry sets aside before it's made (an index in `asides`), or -1: nothing.
    private mutating func displace(_ index: Int) throws(DiskError) -> Int {
        let claim = claims[index]
        report.duplicatesDropped += 1
        let inherited: Int
        switch claim.kind {
        case .file, .largeFile:
            let sequence = Int(claim.index)
            _ = try context.probe.make(in: destination)
            let hidden = claim.flags & Claim.linked != 0 ? try hide(index) : -1
            if hidden < 0 {
                strike(claim)
                if claim.kind == .file, let states = context.jobStates, states.supersede(sequence) {
                    // Its writer skips it (counting it done); what it was to set aside first is the later entry's now.
                    return Int(claim.aside)
                }
                if claim.kind == .file, let states = context.jobStates, states.supersedeParked(sequence) {
                    // Deferred by its source (nothing there; it set aside what it replaced before its source wrote):
                    // dropped instead of queued again, and counted done then (`deferredTags`).
                    displaced[sequence] = -1
                    return -1
                }
            }
            // Under way, or parked and kept under a hidden name: if its source defers it, it's dropped or written
            // there when it's queued again.
            if claim.kind == .file { displaced[sequence] = hidden }
            asides.append(PendingAside(after: sequence, hide: hidden, path: claim.start, count: Int(claim.count)))
            return asides.count - 1
        case .symbolicLink:
            let record = Int(claim.index)
            links[record].struck = true
            if links[record].deferred >= 0 { deferred[links[record].deferred].struck = true }
            inherited = links[record].aside
        case .hardLink:
            let record = Int(claim.index)
            hardLinks[record].struck = true
            inherited = hardLinks[record].aside
        case .special:
            let record = Int(claim.index)
            specials[record].struck = true
            inherited = specials[record].aside
        case .directory, .vacant, .dropped:
            preconditionFailure("a directory isn't replaced, and vacant and dropped claims aren't found")
        }
        // A link or special file: struck (done, as far as progress goes); a file it was to set aside first is the later
        // entry's to set aside now.
        strike(claim)
        progress?.add(entries: 1, bytes: 0)
        return inherited
    }

    /// Strikes a replaced entry's deferred record and its attachments by path.
    private mutating func strike(_ claim: Claim) {
        if claim.deferred >= 0 { deferred[Int(claim.deferred)].struck = true }
        var record = Int(claim.attachments)
        while record >= 0 {
            deferred[record].struck = true
            record = deferred[record].previous
        }
    }

    /// A replaced file that other names link to: kept as a hidden name in the probe directory, its links (planned, and
    /// planned later through its token) made from there, its deferred metadata and attachments applied there.
    ///
    /// - Returns: The hidden name's number.
    private mutating func hide(_ index: Int) throws(DiskError) -> Int {
        let number = context.probe.nextHidden()
        let (offset, count) = storeHiddenPath(number)
        let from = claims[index].start
        redirects[from] = offset
        for link in 0..<hardLinks.count where hardLinks[link].target == from {
            hardLinks[link].target = offset
        }
        // Its metadata and attachments by path go where it goes.
        if claims[index].deferred >= 0 {
            deferred[Int(claims[index].deferred)].path = offset
            deferred[Int(claims[index].deferred)].count = count
        }
        var record = Int(claims[index].attachments)
        while record >= 0 {
            deferred[record].path = offset
            deferred[record].count = count
            record = deferred[record].previous
        }
        return number
    }

    /// Appends the probe directory's hidden name `number` (`PROBE/hN`) to the arena, NUL-terminated: its offset and
    /// length.
    private mutating func storeHiddenPath(_ number: Int) -> (offset: Int, count: Int) {
        let offset = arena.count
        arena.append(contentsOf: context.probe.name)
        arena.append(0x2F)
        // Unsafe: the name's C string, measured and copied. Safe: NUL-terminated, valid inside the body.
        unsafe ProbeDirectory.withName(0x68, number) { name in
            let length = unsafe strlen(name)
            unsafe arena.append(contentsOf: UnsafeRawBufferPointer(start: name, count: length))
        }
        let count = arena.count - offset
        arena.append(0)
        return (offset, count)
    }

    /// Puts the probe directory's next hidden name (`PROBE/hN`) in the path buffer, for an entry that's written though
    /// it's dropped (other names link to it): its length, and where it's made (the probe directory, and the name's
    /// offset).
    private mutating func setHiddenPath() throws(DiskError) -> (count: Int, directory: Int32, leaf: Int) {
        let probe = try context.probe.make(in: destination)
        let number = context.probe.nextHidden()
        let name = context.probe.name
        name.span.bytes.withUnsafeBytes { bytes in
            // Unsafe: copies the probe directory's name into the path buffer. Safe: a staging name, under 255 bytes,
            // into the buffer's `PATH_MAX + 1`; valid inside `withUnsafeBytes`.
            unsafe path.base.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        // Unsafe: the slash after it. Safe: within the buffer (as above).
        unsafe path.base.storeBytes(of: 0x2F, toByteOffset: name.count, as: UInt8.self)
        // Unsafe: the name's C string (below). Safe: as there.
        let count = unsafe ProbeDirectory.withName(0x68, number) { hidden in
            // Unsafe: measures the name and copies it, with its NUL, after the slash. Safe: NUL-terminated, at most 22
            // bytes, within the buffer after the probe directory's name.
            let length = unsafe strlen(hidden)
            unsafe (path.base + name.count + 1).copyMemory(from: hidden, byteCount: length + 1)
            return name.count + 1 + length
        }
        return (count, probe, name.count + 1)
    }

    /// Where a hard link to the file of claim `index` points: its path, or the hidden name it was moved to.
    func linkTarget(_ offset: Int) -> Int {
        redirects.isEmpty ? offset : redirects[offset] ?? offset
    }

    /// What the extraction has planned at `entry` so far (folded and confirmed by the volume as entries are), or `nil`:
    /// for a client's own decisions about a later entry (NativeZip's `-n`, `-f`, `-u`, its prompt) before it looks at
    /// the disk.
    public mutating func claim(at entry: EntryPath) throws(DiskError) -> PlannedItem? {
        try checkStopped()
        let count = setPath(entry)
        guard count > 0 else { return nil }
        let found = try findClaim(count, hash: fold(count))
        guard found >= 0 else { return nil }
        let claim = claims[found]
        let kind: PlannedItem.Kind = switch claim.kind {
        case .directory: .directory
        case .file, .largeFile: .file
        case .symbolicLink: .symbolicLink
        case .hardLink: hardLinks[Int(claim.index)].isFileCopy ? .file : .hardLink
        case .special, .vacant, .dropped: .other
        }
        return PlannedItem(kind: kind, modification: claim.modification)
    }

    // MARK: Entries

    /// What was at an entry's path before this extraction, less the components Disk strips (``ExtractionSettings/strippedComponents``; none
    /// left: nothing), for a client's own policies; an earlier entry's item is ``claim(at:)``'s to say.
    ///
    /// In a folder that the extraction made itself nothing was: that's known without asking the disk, which a new folder's every file would
    /// cost a call. (Nor is it asked about what someone else puts there meanwhile: that's an item like any that appears between this answer
    /// and the entry's writing, and the destination's policy for existing items decides.)
    ///
    /// - Throws: ``DiskError/escapesDestination(_:)`` if the path goes through a link; what asking throws.
    public func existingItem(at entry: EntryPath) throws(DiskError) -> Destination.ExistingItem? {
        guard let start = EntryPath.strippedStart(of: entry.bytes, components: strippedComponents) else { return nil }
        let bytes = entry.bytes.extracting(droppingFirst: start)
        var slash = bytes.byteCount - 1
        while slash >= 0, bytes.byte(at: slash) != 0x2F {
            slash -= 1
        }
        if slash > 0, directories.isNew(bytes.extracting(first: slash)) { return nil }
        return try destination.existingItem(at: EntryPath(validating: bytes))
    }

    /// Makes a directory (and missing parents) now; its permissions, times, flags, and attachments are applied after
    /// everything else, deepest first. A directory the volume already has from an earlier entry (the same path, or a
    /// spelling it folds together) merges with it: the first listing's metadata applies (the last's under
    /// ``DuplicatePolicy/keepLast``).
    ///
    /// - Parameters:
    ///   - entry: Its path in the destination.
    ///   - metadata: Its mode, times, flags, and owner.
    ///   - attachments: Extended attributes or an ACL will be added (``addExtendedAttributes(_:to:)``).
    ///   - tag: The caller's tag for failures.
    @discardableResult
    public mutating func directory(_ entry: EntryPath, metadata: EntryMetadata = .init(), attachments: Bool = false, tag: Int = 0) throws(DiskError) -> EntryToken {
        let metadata = dated(metadata)
        try checkStopped()
        let count = setPath(entry)
        if strippedAway { return strippedEntry(attachments: attachments) }
        noteTopLevel(count)
        let final = destination.finalMode(metadata.mode, default: 0o755)
        var descriptor: Int32 = -1
        // Whether its mode is what `mkdir` made of this entry's: so for a directory this call makes. One that was
        // there, or was made as some entry's parent before the archive listed it, or the destination itself (an
        // entry for the archive's root: a staging directory is 0700), has another mode: it's set at the end.
        var hasItsMode = count > 0
        var claimIndex = -1
        if count > 0 {
            do throws(DiskError) {
                if let known = directories.lookup(Self.prefix(path, count)) {
                    descriptor = known
                    hasItsMode = false
                    claimIndex = try findClaim(count, hash: fold(count))
                } else {
                    descriptor = try ensureDirectory(count, mode: final & 0o777, listed: true)
                    hasItsMode = madeLastDirectory
                    claimIndex = lastDirectoryClaim
                }
            } catch {
                return try entryFailed(error, tag: tag, count: count, attachments: attachments)
            }
        }
        report.directories += 1
        progress?.add(entries: 1, bytes: 0)
        // A directory that was there, lent its owner's permissions on the way to an earlier entry: the listing's mode is
        // set instead of the one it had.
        if claimIndex >= 0, claims[claimIndex].flags & Claim.listed == 0, claims[claimIndex].index >= 0 {
            fixes[Int(claims[claimIndex].index)].struck = true
            claims[claimIndex].index = -1
        }
        // One fix per folded path: the first listing's, or under `.keepLast` the last's.
        let listedBefore = count > 0 ? claimIndex >= 0 && claims[claimIndex].flags & Claim.listed != 0 : rootListed
        if listedBefore {
            guard policy == .keepLast else { return attachments ? ignoredAttachments() : .none }
            let earlierFix = count > 0 ? Int(claims[claimIndex].index) : rootFix
            if earlierFix >= 0 {
                fixes[earlierFix].struck = true
                if fixes[earlierFix].deferred >= 0 { deferred[fixes[earlierFix].deferred].struck = true }
            }
        }
        if claimIndex >= 0 {
            claims[claimIndex].flags |= Claim.listed
            claims[claimIndex].index = -1
            claims[claimIndex].modification = metadata.times.modification
        } else if count == 0 {
            rootListed = true
            rootFix = -1
        }
        let created = destination.createdMode(final | 0o700)
        // Quarantined already if the planner made it (``quarantineMade(_:descriptor:count:)``).
        let quarantinedEarly = claimIndex >= 0 && claims[claimIndex].flags & Claim.quarantined != 0
        let quarantined = destination.options.quarantine != nil && (count > 0 || destination.options.quarantinesDestination)
            && !quarantinedEarly
        let needsFix = !hasItsMode || final != created || !metadata.times.isEmpty || destination.finalFlags(metadata.flags, compressed: false) != 0
            || destination.finalOwner(metadata.owner) != nil || quarantined || attachments
        guard needsFix else { return .none }
        let stored = storePath(count)
        var deferredIndex = -1
        if attachments {
            deferred.append(DeferredEntry(kind: .directory, path: stored, count: count, metadata: metadata, tag: tag))
            deferredIndex = deferred.count - 1
        }
        fixes.append(DirectoryFix(
            path: stored, count: count, descriptor: descriptor, metadata: metadata, depth: depth(count), deferred: deferredIndex,
            tag: tag, setsMode: !hasItsMode, quarantined: quarantinedEarly
        ))
        if claimIndex >= 0 { claims[claimIndex].index = Int32(fixes.count - 1) }
        if count == 0 { rootFix = fixes.count - 1 }
        return EntryToken(deferred: deferredIndex, path: -1)
    }

    /// Flags that would stop `link` on a file.
    private static var lockingFlags: UInt32 { UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) }

    /// Queues a file for the writers, suspending while the queue is full.
    ///
    /// The call takes `contents`: they're released (``ContentSource/release(_:)``) exactly once, whether or not it
    /// succeeds.
    ///
    /// - Parameters:
    ///   - entry: Its path in the destination.
    ///   - size: The file's size, if known (a file of unknown size is streamed, and stored plain).
    ///   - contents: What the source's ``ContentSource/write(_:to:)`` is given to write it.
    ///   - metadata: Its mode, times, flags, and owner.
    ///   - storage: Plain, or APFS-compressed by a policy.
    ///   - attachments: Extended attributes or an ACL will be added (``addExtendedAttributes(_:to:)``,
    ///     ``addAccessControlList(_:to:)``): the file is finished after the writers, opened again, and its mode, times, and
    ///     flags wait for that.
    ///   - extendedAttributes: Its extended attributes (an `XAT` blob, ``ExtendedAttributeBlob``), copied. Give them here
    ///     where they're known: its writer sets them on the file it has open, four calls a file fewer than `attachments`.
    ///     What a writer can't set (a resource fork, more than ``ExtendedAttributeBlob/maximumWriterByteCount``, any with
    ///     `attachments` too, a hard-linked file with locking flags) is set after the writers, with the same result. One
    ///     that can't be set is the entry's failure; the file stays, without it.
    ///   - hardLinked: Other names will be linked to it (``hardLink(_:to:tag:)``).
    ///   - resourceForkSize: The size of the resource fork the source writes (``FileOutput/writeResourceFork(_:)``),
    ///     0 for none, at most `UInt32.max` (the fork's offsets are 32-bit). A file with a fork is stored plain: setting
    ///     the fork would decompress it. Its bytes count in the progress with the data's; a fork in the file's
    ///     attachments is passed over (a duplicate: ``ExtractionReport/duplicatesDropped``).
    ///   - tag: The caller's tag for failures.
    /// - Throws: ``DiskError/invalidMetadata(_:)`` for a fork size out of range, as a failure of the entry (recorded
    ///   without stopping, if the settings say so); what planning throws.
    @discardableResult
    public mutating func file(
        _ entry: EntryPath, size: Int?, contents: Source.Contents, metadata: EntryMetadata = .init(), storage: Storage = .plain,
        attachments: Bool = false, extendedAttributes: RawSpan = RawSpan(), hardLinked: Bool = false, resourceForkSize: Int = 0, tag: Int = 0
    ) async throws(DiskError) -> EntryToken {
        let metadata = dated(metadata)
        do throws(DiskError) {
            try checkStopped()
        } catch {
            context.source.release(contents)
            throw error
        }
        var count = setPath(entry)
        // Stripped to nothing: skipped, unless other names link to it (then written under a hidden name, as below).
        let stripped = strippedAway
        if !stripped { noteTopLevel(count) }
        // The fork counts with the data, for the progress of a file dropped, refused, or failed here.
        let bytes = max(0, size ?? 0).addingSaturating(max(0, resourceForkSize))
        guard resourceForkSize >= 0, resourceForkSize <= Int(UInt32.max) else {
            context.source.release(contents)
            return try entryFailed(
                .invalidMetadata("a resource fork of \(resourceForkSize) bytes, \(currentPath)"), tag: tag, count: count, bytes: bytes,
                attachments: attachments
            )
        }
        if stripped, !hardLinked {
            context.source.release(contents)
            return strippedEntry(bytes: bytes, attachments: attachments)
        }
        var resolved: (directory: Int32, leaf: Int) = (root, 0)
        // A dropped or refused file other names link to (its own path, or its parent's, collides) is written under a
        // hidden name, its links made from there.
        var hidden = stripped
        do throws(DiskError) {
            if !hidden {
                guard count > 0 else { throw .unsafePath("") }
                resolved = try parent(count)
            }
        } catch {
            guard hardLinked, hiddenAfterCollision(count, tag: tag, bytes: bytes) else {
                context.source.release(contents)
                return try entryFailed(error, tag: tag, count: count, bytes: bytes, attachments: attachments)
            }
            hidden = true
        }
        // The claims: dropped, refused, replacing an earlier entry, or new.
        var hash: UInt64 = 0
        var replacing = -1
        var aside = -1
        do throws(DiskError) {
            if !hidden { hash = fold(count) }
            switch hidden ? .claim : try decide(findClaim(count, hash: hash), later: .file, count: count) {
            case .claim: break
            case .merge: preconditionFailure("a file doesn't merge")
            case let .replace(index):
                aside = try displace(index)
                replacing = index
            case .drop:
                guard hardLinked else {
                    context.source.release(contents)
                    return dropped(count, bytes: bytes, attachments: attachments)
                }
                _ = dropped(count, bytes: bytes, attachments: false, countsProgress: false)
                hidden = true
            case let .refuse(error):
                guard hardLinked else {
                    context.source.release(contents)
                    return refused(error, count: count, tag: tag, bytes: bytes, attachments: attachments)
                }
                _ = refused(error, count: count, tag: tag, bytes: bytes, attachments: false, countsProgress: false)
                hidden = true
            }
            if hidden {
                let place = try setHiddenPath()
                count = place.count
                resolved = (place.directory, place.leaf)
            }
        } catch {
            context.source.release(contents)
            return try entryFailed(error, tag: tag, count: count, bytes: bytes, attachments: attachments)
        }
        let stored = storePath(count)
        var token = EntryToken.none
        let locksLinks = hardLinked && metadata.flags & Self.lockingFlags != 0
        let defers = attachments || locksLinks || !Self.writerSets(extendedAttributes)
        var deferredIndex = -1
        // A file the deferred pass reopens by path: its writer records what it made (where the volume's inodes are
        // stable). A hard-link target that isn't deferred records nothing: only a copy for a link the volume refuses
        // (`EMLINK` on APFS: the target then has 65,535 names) would check it, and a `fstat` a file measured +1%.
        let identity = defers && destination.identifiesFiles ? context.identities.next() : -1
        if defers || hardLinked {
            if defers {
                deferred.append(DeferredEntry(kind: .file, path: stored, count: count, metadata: metadata, tag: tag, identity: identity))
                deferred[deferred.count - 1].forked = resourceForkSize > 0
                deferredIndex = deferred.count - 1
                if extendedAttributes.byteCount > 0 { appendBlob(extendedAttributes, to: deferredIndex, isACL: false) }
            }
            token = EntryToken(deferred: deferredIndex, path: hardLinked ? stored : -1, identity: identity)
        }
        var job = WriteJob<Source.Contents>(kind: .file, contents: contents)
        if !defers, extendedAttributes.byteCount > 0 { job.attributes = context.attributeBlobs.add(extendedAttributes) }
        job.identity = identity
        job.directory = resolved.directory
        job.leaf = resolved.leaf
        job.size = size ?? -1
        job.metadata = metadata
        // Plain where the volume can't hold compression (exFAT, FAT): `UF_COMPRESSED` would fail there. Plain with a
        // resource fork: setting `com.apple.ResourceFork` on a compressed file decompresses it.
        job.storage = destination.compresses && resourceForkSize == 0 ? storage : .plain
        // A file job's `count` is unused otherwise (pieces' only): the fork's size rides there, the ring unchanged.
        job.count = resourceForkSize
        job.deferred = defers
        job.tag = tag
        job.order = stored
        if !hidden {
            if let states = context.jobStates { job.sequence = states.next() }
            var claim = Claim(hash: hash, start: stored, count: count, kind: .file, index: job.sequence)
            claim.flags = (hardLinked ? Claim.linked : 0) | (resourceForkSize > 0 ? Claim.forked : 0)
            claim.deferred = Int32(deferredIndex)
            claim.aside = Int32(aside)
            claim.modification = metadata.times.modification
            if replacing >= 0 { claims[replacing] = claim } else { claims.insert(claim) }
        }
        guard aside >= 0 else {
            // Closed only after the plan: the push lands.
            // Unsafe: a buffer over the path buffer's first `count` bytes, to `push`, across its waits. Safe: the
            // entry's path (`setPath`), in the planner's own buffer, which nothing changes until `push` returns (the
            // planner is suspended in this call); the queue copies the bytes into its ring before then.
            _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: path.base, count: count))
            return token
        }
        // The earlier item's path goes with the job, after its own and a NUL: its writer sets it aside through it.
        let earlier = asides[aside]
        job.after = earlier.after
        job.hide = earlier.hide
        job.asidePath = count + 1
        let paths = twoPaths ?? RawStorage(byteCount: 2 * (Int(PATH_MAX) + 1), alignment: RawStorage.small)
        twoPaths = paths
        // Unsafe (the next three): the entry's path, a NUL, and the earlier path into `paths`. Safe: each under
        // `PATH_MAX` bytes (the arena's copy of an entry's path, `earlier.count` bytes at `earlier.path`), so both and
        // the NUL fit its `2 * (PATH_MAX + 1)`; the arena isn't changed during the copy.
        unsafe paths.base.copyMemory(from: path.base, byteCount: count)
        unsafe paths.base.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        arena.withUnsafeBytes { unsafe (paths.base + count + 1).copyMemory(from: $0.baseAddress! + earlier.path, byteCount: earlier.count) }
        // Unsafe: a buffer over `paths`' first bytes, to `push`, across its waits. Safe: the planner's own storage,
        // written just above, unchanged until `push` returns (the planner is suspended in this call).
        _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: paths.base, count: count + 1 + earlier.count))
        return token
    }

    /// Whether a file's writer sets `blob` (or there's nothing to set), not the pass after the writers: no resource fork
    /// (it decompresses a file, which the pass counts), and no more than a writer's blob may hold.
    private static func writerSets(_ blob: RawSpan) -> Bool {
        blob.byteCount == 0 || (blob.byteCount <= ExtendedAttributeBlob.maximumWriterByteCount && !EntryAttributes.setsResourceFork(blob))
    }

    /// Queues a file under a hidden name in the destination's probe directory, at no entry's path: an unselected entry
    /// that selected ones link to or copy (an ``EntrySubset``'s source). Its token names it to
    /// ``hardLink(_:to:tag:)`` and ``fileCopy(_:of:metadata:tag:)``; the hidden name goes with the probe directory,
    /// after the links and copies are made. Nothing is claimed: no duplicate or existing item is decided for it, and it
    /// isn't a top-level name.
    ///
    /// The call takes `contents`: they're released (``ContentSource/release(_:)``) exactly once, whether or not it
    /// succeeds.
    ///
    /// - Parameters:
    ///   - size: The file's size, if known (a file of unknown size is streamed, and stored plain).
    ///   - contents: What the source's ``ContentSource/write(_:to:)`` is given to write it.
    ///   - metadata: Its mode, times, flags, and owner (what its hard links share).
    ///   - storage: Plain, or APFS-compressed by a policy.
    ///   - attachments: Whether extended attributes or an ACL will be added to its token
    ///     (``addExtendedAttributes(_:to:)``), as for ``file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)``.
    ///   - extendedAttributes: Its extended attributes, known now, as for that method.
    ///   - resourceForkSize: The size of the resource fork its writer writes (`FileOutput.writeResourceFork(_:)`), 0 for
    ///     none.
    ///   - tag: The caller's tag for failures.
    /// - Returns: The file's token.
    /// - Throws: What planning throws: ``DiskError/stopped`` once stopped; the probe directory's failure, or a resource
    ///   fork over 4 GiB, as a failure of the entry (recorded without stopping, if the settings say so: then the token
    ///   names nothing).
    @discardableResult
    public mutating func hiddenFile(
        size: Int?, contents: Source.Contents, metadata: EntryMetadata = .init(), storage: Storage = .plain, attachments: Bool = false,
        extendedAttributes: RawSpan = RawSpan(), resourceForkSize: Int = 0, tag: Int = 0
    ) async throws(DiskError) -> EntryToken {
        let metadata = dated(metadata)
        let place: (count: Int, directory: Int32, leaf: Int)
        do throws(DiskError) {
            try checkStopped()
        } catch {
            context.source.release(contents)
            throw error
        }
        let bytes = max(0, size ?? 0).addingSaturating(max(0, resourceForkSize))
        do throws(DiskError) {
            guard resourceForkSize >= 0, resourceForkSize <= Int(UInt32.max) else {
                throw .invalidMetadata("a resource fork of \(resourceForkSize) bytes, a hidden file")
            }
            place = try setHiddenPath()
        } catch {
            context.source.release(contents)
            return try entryFailed(error, tag: tag, bytes: bytes)
        }
        let stored = storePath(place.count)
        // Deferred as a file planned `hardLinked` is: flags that stop `link` wait until its links are made; and for its
        // attachments, as any file's.
        let defers = attachments || metadata.flags & Self.lockingFlags != 0 || !Self.writerSets(extendedAttributes)
        let identity = defers && destination.identifiesFiles ? context.identities.next() : -1
        var deferredIndex = -1
        if defers {
            deferred.append(DeferredEntry(kind: .file, path: stored, count: place.count, metadata: metadata, tag: tag, identity: identity))
            deferred[deferred.count - 1].forked = resourceForkSize > 0
            deferredIndex = deferred.count - 1
            if extendedAttributes.byteCount > 0 { appendBlob(extendedAttributes, to: deferredIndex, isACL: false) }
        }
        var job = WriteJob<Source.Contents>(kind: .file, contents: contents)
        if !defers, extendedAttributes.byteCount > 0 { job.attributes = context.attributeBlobs.add(extendedAttributes) }
        job.identity = identity
        job.directory = place.directory
        job.leaf = place.leaf
        job.size = size ?? -1
        job.metadata = metadata
        // Plain with a resource fork, as for any file.
        job.storage = destination.compresses && resourceForkSize == 0 ? storage : .plain
        job.count = resourceForkSize
        job.deferred = defers
        job.tag = tag
        job.order = stored
        // Unsafe: a buffer over the path buffer's first `count` bytes, to `push`, across its waits. Safe: the hidden
        // name (`setHiddenPath`), in the planner's own buffer, which nothing changes until `push` returns (the planner is
        // suspended in this call); the queue copies the bytes into its ring before then.
        _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: path.base, count: place.count))
        return EntryToken(deferred: deferredIndex, path: stored, identity: identity)
    }

    /// Records a copy of the file a token names under a hidden name in the probe directory, at no entry's path, as
    /// ``hiddenFile(size:contents:metadata:storage:attachments:extendedAttributes:resourceForkSize:tag:)`` writes a file: an unselected file copy that a selected hard
    /// link links (an ``EntrySubset`` source), with its own `metadata`. Made with the other copies, after the writers and
    /// before the hard links; its token names it to ``hardLink(_:to:tag:)``.
    ///
    /// - Returns: The copy's token (``EntryToken/none`` if the source's token names no file: nothing is recorded).
    /// - Throws: What planning throws: ``DiskError/stopped`` once stopped; the probe directory's failure, as a failure of
    ///   the entry (recorded without stopping, if the settings say so: then the token names nothing).
    @discardableResult
    public mutating func hiddenCopy(of file: EntryToken, metadata: EntryMetadata = .init(), tag: Int = 0) throws(DiskError) -> EntryToken {
        let metadata = dated(metadata)
        try checkStopped()
        guard file.path >= 0 else { return .none }
        let place: (count: Int, directory: Int32, leaf: Int)
        do throws(DiskError) {
            place = try setHiddenPath()
        } catch {
            return try entryFailed(error, tag: tag)
        }
        let stored = storePath(place.count)
        var record = HardLinkRecord(path: stored, target: linkTarget(file.path), tag: tag, targetIdentity: file.identity)
        record.copy = copies.count
        copies.append(metadata)
        hardLinks.append(record)
        return EntryToken(deferred: -1, path: stored)
    }

    /// Records a copy of the file a token names (one planned `hardLinked`, or ``hiddenFile(size:contents:metadata:storage:attachments:extendedAttributes:resourceForkSize:tag:)``),
    /// as ``fileCopy(_:ofPath:metadata:tag:)`` records one of a path: a file of its own at `entry` with the file's data
    /// and `metadata`, made after the writers and before the hard links. The duplicate policy and
    /// ``DestinationOptions/existingItems`` apply to its own path.
    ///
    /// - Throws: What planning throws: ``DiskError/stopped`` once stopped; for the entry (recorded without stopping, if
    ///   the settings say so), ``DiskError/refused(_:)`` for a token that names no file to copy.
    public mutating func fileCopy(_ entry: EntryPath, of file: EntryToken, metadata: EntryMetadata = .init(), tag: Int = 0) throws(DiskError) {
        let metadata = dated(metadata)
        try checkStopped()
        let count = setPath(entry)
        if strippedAway {
            _ = strippedEntry()
            return
        }
        noteTopLevel(count)
        var token = EntryToken.none
        let checked: (replacing: Int, hash: UInt64, aside: Int)?
        do throws(DiskError) {
            guard count > 0 else { throw .unsafePath("") }
            guard file.path >= 0 else { throw .refused("a copy of a file not planned as hardLinked: \(currentPath)") }
            _ = try parent(count)
            checked = try checkRecorded(count, kind: .hardLink, tag: tag, attachments: false, token: &token)
        } catch {
            try entryFailed(error, tag: tag, count: count)
            return
        }
        guard let checked else { return }
        let stored = storePath(count)
        var record = HardLinkRecord(path: stored, target: linkTarget(file.path), tag: tag, aside: checked.aside, targetIdentity: file.identity)
        record.copy = copies.count
        copies.append(metadata)
        hardLinks.append(record)
        var claim = Claim(hash: checked.hash, start: stored, count: count, kind: .hardLink, index: hardLinks.count - 1)
        claim.modification = metadata.times.modification
        if checked.replacing >= 0 { claims[checked.replacing] = claim } else { claims.insert(claim) }
    }

    /// Checks a link's or special file's path (its parent made) against the claims: `nil` if it's dropped or refused
    /// (done), else the claim it replaces (-1: none), its hash, and what it sets aside first.
    private mutating func checkRecorded(
        _ count: Int, kind: ClaimKind, tag: Int, attachments: Bool, token: inout EntryToken, found known: (hash: UInt64, claim: Int)? = nil
    ) throws(DiskError) -> (replacing: Int, hash: UInt64, aside: Int)? {
        let hash = known?.hash ?? fold(count)
        let found = if let known { known.claim } else { try findClaim(count, hash: hash) }
        switch decide(found, later: kind, count: count) {
        case .claim: return (-1, hash, -1)
        case .merge: preconditionFailure("only directories merge")
        case let .replace(index):
            return try (index, hash, displace(index))
        case .drop:
            token = dropped(count, bytes: 0, attachments: attachments)
            return nil
        case let .refuse(error):
            token = refused(error, count: count, tag: tag, bytes: 0, attachments: attachments)
            return nil
        }
    }

    /// Records a symbolic link, made after everything else (so nothing is written through it).
    @discardableResult
    public mutating func symbolicLink(_ entry: EntryPath, target: RawSpan, metadata: EntryMetadata = .init(), attachments: Bool = false, tag: Int = 0) throws(DiskError) -> EntryToken {
        let metadata = dated(metadata)
        let reservation = try reserveSymbolicLink(entry, metadata: metadata, attachments: attachments, tag: tag)
        try fillSymbolicLink(reservation, target: target)
        return reservation.entry
    }

    /// Claims a symbolic link's path now, in archive order, for a link whose target comes later
    /// (``fillSymbolicLink(_:target:)``; Native7z decodes links' targets after the files around them): it drops,
    /// replaces, or fails as any entry does here, and a later entry at the same item replaces or loses to it.
    ///
    /// A reservation never filled fails when the links are made.
    public mutating func reserveSymbolicLink(_ entry: EntryPath, metadata: EntryMetadata = .init(), attachments: Bool = false, tag: Int = 0) throws(DiskError) -> LinkReservation {
        let metadata = dated(metadata)
        try checkStopped()
        let count = setPath(entry)
        if strippedAway { return LinkReservation(record: -1, entry: strippedEntry(attachments: attachments)) }
        noteTopLevel(count)
        var token = EntryToken.none
        let checked: (replacing: Int, hash: UInt64, aside: Int)?
        do throws(DiskError) {
            guard count > 0 else { throw .unsafePath("") }
            _ = try parent(count)
            checked = try checkRecorded(count, kind: .symbolicLink, tag: tag, attachments: attachments, token: &token)
        } catch {
            return try LinkReservation(record: -1, entry: entryFailed(error, tag: tag, count: count, attachments: attachments))
        }
        guard let checked else { return LinkReservation(record: -1, entry: token) }
        let stored = storePath(count)
        var deferredIndex = -1
        if attachments {
            deferred.append(DeferredEntry(kind: .link, path: stored, count: count, metadata: metadata, tag: tag))
            deferredIndex = deferred.count - 1
        }
        links.append(LinkRecord(path: stored, count: count, target: -1, metadata: metadata, deferred: deferredIndex, tag: tag, aside: checked.aside))
        var claim = Claim(hash: checked.hash, start: stored, count: count, kind: .symbolicLink, index: links.count - 1)
        claim.modification = metadata.times.modification
        let claimIndex: Int
        if checked.replacing >= 0 {
            claims[checked.replacing] = claim
            claimIndex = checked.replacing
        } else {
            claimIndex = claims.insert(claim)
        }
        return LinkReservation(record: links.count - 1, entry: EntryToken(deferred: deferredIndex, path: -1), claim: claimIndex)
    }

    /// Gives a reserved symbolic link (``reserveSymbolicLink(_:metadata:attachments:tag:)``) its target. A reservation
    /// for a link that was dropped or failed takes it and does nothing.
    public mutating func fillSymbolicLink(_ reservation: LinkReservation, target: RawSpan) throws(DiskError) {
        try checkStopped()
        // Dropped, failed, or already replaced by a later entry (which took over what it was to set aside).
        guard reservation.record >= 0, reservation.record < links.count, !links[reservation.record].struck else { return }
        guard target.byteCount < Int(PATH_MAX) else {
            let link = links[reservation.record]
            links[reservation.record].struck = true
            links[reservation.record].targetFailed = true
            // Nothing will be there: a later entry at its path isn't a duplicate (unless a later entry replaced it).
            let claim = reservation.claim
            if claim >= 0, claims[claim].kind == .symbolicLink, Int(claims[claim].index) == reservation.record { claims[claim].kind = .vacant }
            // Unsafe: the link's path, from the arena. Safe: `storePath`'s NUL-terminated copy.
            let name = arena.withUnsafeBytes { unsafe PathRef(cString: $0.baseAddress!.advanced(by: link.path).assumingMemoryBound(to: CChar.self)).string }
            let error = DiskError.invalidMetadata("a link target of \(target.byteCount) bytes, \(name)")
            context.fail(.disk(error), path: name, tag: link.tag)
            if context.options.stopsOnFirstFailure { throw error }
            return
        }
        let targetOffset = arena.count
        arena.append(copying: target)
        arena.append(0)
        links[reservation.record].target = targetOffset
    }

    /// Records another name for a file planned with `hardLinked` (so only files this extraction writes can be linked),
    /// made after the writers (`linkat` relative to the destination, following no link in either path). A link that's
    /// the same item as its file is already there.
    public mutating func hardLink(_ entry: EntryPath, to file: EntryToken, tag: Int = 0) throws(DiskError) {
        try checkStopped()
        let count = setPath(entry)
        if strippedAway {
            _ = strippedEntry()
            return
        }
        noteTopLevel(count)
        var token = EntryToken.none
        let checked: (replacing: Int, hash: UInt64, aside: Int)?
        do throws(DiskError) {
            guard count > 0 else { throw .unsafePath("") }
            guard file.path >= 0 else { throw .refused("a hard link to a file not planned as hardLinked: \(currentPath)") }
            _ = try parent(count)
            // A link at its own file's item: the file is there.
            let hash = fold(count)
            let found = try findClaim(count, hash: hash)
            if found >= 0, claims[found].start == file.path, claims[found].kind == .file || claims[found].kind == .largeFile {
                progress?.add(entries: 1, bytes: 0)
                return
            }
            checked = try checkRecorded(count, kind: .hardLink, tag: tag, attachments: false, token: &token, found: (hash, found))
        } catch {
            try entryFailed(error, tag: tag, count: count)
            return
        }
        guard let checked else { return }
        let stored = storePath(count)
        hardLinks.append(HardLinkRecord(path: stored, target: linkTarget(file.path), tag: tag, aside: checked.aside, targetIdentity: file.identity))
        let claim = Claim(hash: checked.hash, start: stored, count: count, kind: .hardLink, index: hardLinks.count - 1)
        if checked.replacing >= 0 { claims[checked.replacing] = claim } else { claims.insert(claim) }
    }

    /// Adds extended attributes (Disk's blob form) and an ACL to an entry planned earlier without attachments, by its
    /// path: what an archive's AppleDouble entry after its file carries (`ditto`'s cpio writes `._NAME` after `NAME`).
    /// Applied after the writers, with the other deferred files' attachments; the entry's mode, times, and flags are
    /// left as they were made. Only what the extraction made is given them: an entry that failed or was skipped is passed
    /// over, whatever is at its path (an item of the user's, kept), and so is a path no entry has, a symbolic link, or a
    /// special file (neither holds them). One dropped as a duplicate just before, or replaced later, takes its attachments
    /// with it.
    public mutating func addAttachments(attributes: RawSpan, accessControlList: RawSpan, toPath entry: EntryPath, tag: Int = 0) throws(DiskError) {
        try checkStopped()
        let count = setPath(entry)
        guard count > 0, attributes.byteCount > 0 || accessControlList.byteCount > 0 else { return }
        // The entry just dropped: its attachments go with it.
        if lastDropped.start >= 0, lastDropped.count == count,
           arena.span.bytes.extracting(lastDropped.start..<(lastDropped.start + count)).bytesEqual(Self.prefix(path, count)) {
            return
        }
        let found = try findClaim(count, hash: fold(count))
        var record = DeferredEntry(kind: .file, path: storePath(count), count: count, metadata: EntryMetadata(), tag: tag, attachmentsOnly: true)
        if found >= 0 {
            // Struck with its entry if that's replaced.
            record.previous = Int(claims[found].attachments)
            claims[found].attachments = Int32(deferred.count)
            // Checked as its entry is: what its writer made (if it recorded that), with the names linked to it.
            if claims[found].kind == .file || claims[found].kind == .largeFile {
                record.file = claims[found].start
                record.metadata.times.modification = claims[found].modification
                record.forked = claims[found].flags & Claim.forked != 0
                if claims[found].deferred >= 0 { record.identity = deferred[Int(claims[found].deferred)].identity }
            }
        }
        if attributes.byteCount > 0 {
            let start = arena.count
            arena.append(copying: attributes)
            record.extendedAttributes = start..<arena.count
        }
        if accessControlList.byteCount > 0 {
            let start = arena.count
            arena.append(copying: accessControlList)
            record.accessControlList = start..<arena.count
        }
        deferred.append(record)
    }

    /// Once the plan is complete: what each attachments-by-path record without a file yet goes to.
    ///
    /// Those recorded before anything was planned at their path (a tar's `._NAME` before a later, not adjoining `NAME`) take
    /// the file planned there since, as if it had come first (its identity checked, and the names linked to it allowed:
    /// without them, a hard-linked file looked replaced, and its attachments were refused). Those by the path of a hard link (a
    /// tar's `._l` for a link `l` to `f`) go to the link's file through its own path: the inode they share, whether or not the
    /// link is made. The rest have nothing the extraction makes to go to (no entry at the path, a link to a file it didn't make,
    /// a symbolic link, a special file) and are struck: what's at their path by then is the user's.
    mutating func resolveAttachmentTargets() throws(DiskError) {
        for index in 0..<deferred.count where deferred[index].attachmentsOnly && deferred[index].file < 0 && !deferred[index].struck {
            var count = setPath(stored: deferred[index].path)
            var found = try findClaim(count, hash: fold(count))
            // A hard link's file: its target's claim, through links to links (bounded, as a file system bounds links).
            var target = -1
            var steps = 0
            while found >= 0, claims[found].kind == .hardLink, steps < 32 {
                let link = hardLinks[Int(claims[found].index)]
                if link.isFileCopy { break }
                target = link.target
                deferred[index].identity = link.targetIdentity
                count = setPath(stored: target)
                found = try findClaim(count, hash: fold(count))
                steps += 1
            }
            if target >= 0 {
                deferred[index].path = target
                deferred[index].count = count
            }
            guard found >= 0 else {
                // Kept under a hidden name for its links: no claim, and the extraction's all the same.
                if target >= 0, isHidden(target) { deferred[index].file = target } else { deferred[index].struck = true }
                continue
            }
            let claim = claims[found]
            switch claim.kind {
            case .file, .largeFile:
                deferred[index].forked = claim.flags & Claim.forked != 0
                if claim.deferred >= 0 { deferred[index].identity = deferred[Int(claim.deferred)].identity }
            case .hardLink where hardLinks[Int(claim.index)].isFileCopy: break
            case .directory: continue
            default:
                deferred[index].struck = true
                continue
            }
            deferred[index].file = claim.start
            deferred[index].metadata.times.modification = claim.modification
        }
    }

    /// Whether the path at `offset` in the arena is one of the probe directory's hidden names.
    private func isHidden(_ offset: Int) -> Bool {
        let name = context.probe.name
        guard !name.isEmpty, arena.count - offset > name.count else { return false }
        let bytes = arena.span.bytes
        return bytes.byte(at: offset + name.count) == 0x2F && bytes.extracting(offset..<(offset + name.count)).bytesEqual(name.span.bytes)
    }

    /// Records another name for the entry at `target`, an earlier entry's path (a tar archive's hard links name their
    /// target by path, not by a planned file), made after the writers as ``hardLink(_:to:tag:)``'s are: `linkat` within
    /// the destination, following no link in either path. The target is the entry the volume says is at that path now
    /// (the survivor of duplicates), a link to a link links its file, and a link to a copy
    /// (``fileCopy(_:ofPath:metadata:tag:)``) links the copy. A target the extraction didn't make (or that isn't there by
    /// then) fails the link, as `tar` fails it.
    public mutating func hardLink(_ entry: EntryPath, toPath target: EntryPath, tag: Int = 0) throws(DiskError) {
        try byPath(entry, target: target, copy: nil, tag: tag)
    }

    /// Records a copy of the file at `source`, an earlier entry's path (RAR's file copies): a file of its own at `entry`
    /// with the source's data and `metadata` (mode, times, flags, owner; not the source's extended attributes or ACL),
    /// made after the writers and before the hard links, so a hard link to the copy's path links the copy.
    ///
    /// The copy is an entry like a file: the duplicate policy and ``DestinationOptions/existingItems`` apply to its own
    /// path. The source is resolved as ``hardLink(_:toPath:tag:)`` resolves a target: the entry at that path when the
    /// copy is planned (one a later entry replaces is copied from the hidden name it's kept under), a hard link's file,
    /// a copy's source, a link to a copy's source; all resolved when the copy is planned, as copies are made in
    /// parallel and none reads another. A path with nothing planned yet may name a file already in the destination,
    /// copied as it is by then; if a later entry makes something there, the copy fails (unrar refuses a reference to a
    /// later entry). A symbolic link or anything but a file isn't copied (a FIFO is opened without waiting). A copy
    /// that a later entry replaces takes nothing with it: hard links planned to it link what's at its path then.
    ///
    /// A copy of the user's own file (one `.skip` or `.fail` kept, or one no entry names) is a new file with
    /// `metadata`'s mode and times, not the user's file's (unrar's too); outside staging, the user sees it beside theirs.
    public mutating func fileCopy(_ entry: EntryPath, ofPath source: EntryPath, metadata: EntryMetadata = .init(), tag: Int = 0) throws(DiskError) {
        let metadata = dated(metadata)
        try byPath(entry, target: source, copy: metadata, tag: tag)
    }

    /// ``hardLink(_:toPath:tag:)`` and, with `copy`, ``fileCopy(_:ofPath:metadata:tag:)``.
    private mutating func byPath(_ entry: EntryPath, target: EntryPath, copy: EntryMetadata?, tag: Int) throws(DiskError) {
        try checkStopped()
        let isCopy = copy != nil
        // Stripped to nothing: skipped (a target stripped to nothing fails the link below, as one not extracted).
        _ = setPath(entry)
        if strippedAway {
            _ = strippedEntry()
            return
        }
        let targetCount = setPath(target)
        guard targetCount > 0 else {
            // The failure names the link.
            let count = setPath(entry)
            try entryFailed(.unsafePath(""), tag: tag, count: count)
            return
        }
        // A link to itself: the file is already there (bsdtar leaves it). A copy of itself too.
        if entry.bytes.bytesEqual(target.bytes) {
            progress?.add(entries: 1, bytes: 0)
            return
        }
        let targetClaim: Int
        let targetOffset: Int
        // The target was dropped or refused as a duplicate (or beneath one): its name, for the link's failure.
        var droppedTarget: String?
        do throws(DiskError) {
            let hash = fold(targetCount)
            targetClaim = try findClaim(targetCount, hash: hash)
            if targetClaim < 0, try findClaim(targetCount, hash: hash, dropped: true) >= 0 { droppedTarget = currentPath }
        } catch {
            let count = setPath(entry)
            try entryFailed(error, tag: tag, count: count)
            return
        }
        // A link to a symbolic link links the link itself (bsdtar's), so it's made after the symbolic links.
        var toLink = false
        // The target file's slot, if it was planned deferred (a copy, where the volume refuses the link, checks it).
        var targetIdentity = -1
        // A link to a copy, or to such a link: the copy's record.
        var linkedCopy = -1
        var sourceUnplanned = false
        if targetClaim >= 0, isCopy {
            do throws(DiskError) {
                (targetOffset, toLink, targetIdentity) = try copySource(claim: targetClaim)
            } catch {
                let count = setPath(entry)
                try entryFailed(error, tag: tag, count: count)
                return
            }
        } else if targetClaim >= 0 {
            let claim = claims[targetClaim]
            switch claim.kind {
            case .file, .largeFile:
                claims[targetClaim].flags |= Claim.linked
                targetOffset = linkTarget(claim.start)
                if claim.deferred >= 0 { targetIdentity = deferred[Int(claim.deferred)].identity }
            case .hardLink where hardLinks[Int(claim.index)].isFileCopy:
                // A link to a copy: the copy (made before the links).
                targetOffset = claim.start
                linkedCopy = Int(claim.index)
            case .hardLink:
                // A chain's first file (the pass makes links in any order).
                let record = hardLinks[Int(claim.index)]
                targetOffset = record.target
                toLink = record.toLink
                targetIdentity = record.targetIdentity
                linkedCopy = record.linkedCopy
            case .symbolicLink:
                targetOffset = claim.start
                toLink = true
            default:
                targetOffset = claim.start
            }
        } else {
            targetOffset = storePath(targetCount)
            sourceUnplanned = isCopy
        }
        let count = setPath(entry)
        noteTopLevel(count)
        if let droppedTarget {
            // Nothing is extracted at the target: the link goes with it (as dropped, or failing without stopping).
            if policy == .keepFirst {
                _ = dropped(count, bytes: 0, attachments: false)
            } else {
                let what = isCopy ? "a copy of" : "a hard link to"
                _ = refused(.refused("\(what) \(droppedTarget), which isn't extracted"), count: count, tag: tag, bytes: 0, attachments: false)
            }
            return
        }
        var token = EntryToken.none
        let checked: (replacing: Int, hash: UInt64, aside: Int)?
        do throws(DiskError) {
            guard count > 0 else { throw .unsafePath("") }
            if isCopy, toLink { throw .refused("a copy of a symbolic link: \(currentPath)") }
            _ = try parent(count)
            // The link is its target's item (a name the volume folds together with it): already there.
            let hash = fold(count)
            let found = try findClaim(count, hash: hash)
            if found >= 0, found == targetClaim {
                progress?.add(entries: 1, bytes: 0)
                return
            }
            checked = try checkRecorded(count, kind: .hardLink, tag: tag, attachments: false, token: &token, found: (hash, found))
        } catch {
            try entryFailed(error, tag: tag, count: count)
            return
        }
        guard let checked else { return }
        let stored = storePath(count)
        var record = HardLinkRecord(
            // Resolved again: replacing an entry (above) may have moved the target to a hidden name (`t/a`, `t/b` →
            // `t/a`, then `t/A` → `t/b`: `A` replaces `a`, which `b` links to).
            path: stored, target: linkTarget(targetOffset), tag: tag, aside: checked.aside, toLink: toLink, targetIdentity: targetIdentity
        )
        record.linkedCopy = linkedCopy
        record.sourceUnplanned = sourceUnplanned
        if let copy {
            record.copy = copies.count
            copies.append(copy)
        }
        hardLinks.append(record)
        var claim = Claim(hash: checked.hash, start: stored, count: count, kind: .hardLink, index: hardLinks.count - 1)
        if let copy { claim.modification = copy.times.modification }
        if checked.replacing >= 0 { claims[checked.replacing] = claim } else { claims.insert(claim) }
    }

    /// What a copy of claim `index` copies, resolved when the copy is planned (copies are made in parallel, so none
    /// reads another): a file; a copy's source; a link's file; for a link to a copy, that copy's source, or what's at
    /// the copy's path now if a later entry replaced it. Its arena offset, whether it's a symbolic link, and the file's
    /// identity slot (or -1). The path buffer is overwritten.
    private mutating func copySource(claim index: Int) throws(DiskError) -> (offset: Int, toLink: Bool, identity: Int) {
        var index = index
        // A replaced copy's path can hold a link to another copy, and so on: bounded, as a file system bounds links.
        for _ in 0..<32 {
            let claim = claims[index]
            switch claim.kind {
            case .file, .largeFile:
                claims[index].flags |= Claim.linked
                return (linkTarget(claim.start), false, claim.deferred >= 0 ? deferred[Int(claim.deferred)].identity : -1)
            case .hardLink:
                let record = hardLinks[Int(claim.index)]
                guard !record.isFileCopy, record.linkedCopy >= 0 else { return (record.target, record.toLink, record.targetIdentity) }
                let copy = hardLinks[record.linkedCopy]
                if !copy.struck { return (copy.target, copy.toLink, copy.targetIdentity) }
                let count = setPath(stored: copy.path)
                let found = try findClaim(count, hash: fold(count))
                guard found >= 0 else { return (copy.path, false, -1) }
                index = found
            case .symbolicLink:
                return (claim.start, true, -1)
            default:
                return (claim.start, false, -1)
            }
        }
        throw .refused("a copy through too many links to copies: \(currentPath)")
    }

    /// Copies the path stored at `offset` in the arena into the path buffer, NUL-terminated: its length.
    mutating func setPath(stored offset: Int) -> Int {
        let bytes = arena.span.bytes
        var end = offset
        while bytes.byte(at: end) != 0 {
            end += 1
        }
        let count = end - offset
        bytes.extracting(offset..<end).withUnsafeBytes { stored in
            // Unsafe: copies a stored path into the path buffer. Safe: the planner stored it from the buffer (under
            // `PATH_MAX`), the buffer holds `PATH_MAX + 1`; the span's buffer is valid inside `withUnsafeBytes`.
            if count > 0 { unsafe path.base.copyMemory(from: stored.baseAddress!, byteCount: count) }
        }
        // Unsafe: the NUL after the path. Safe: offset `count`, under `PATH_MAX`, within the buffer.
        unsafe path.base.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        return count
    }

    /// Records a FIFO or device, made after the writers (devices: as root, with ``DestinationOptions/allowsDevices``).
    public mutating func specialFile(_ entry: EntryPath, _ kind: SpecialFileKind, metadata: EntryMetadata = .init(), tag: Int = 0) throws(DiskError) {
        let metadata = dated(metadata)
        try checkStopped()
        let count = setPath(entry)
        if strippedAway {
            _ = strippedEntry()
            return
        }
        noteTopLevel(count)
        var token = EntryToken.none
        let checked: (replacing: Int, hash: UInt64, aside: Int)?
        do throws(DiskError) {
            guard count > 0 else { throw .unsafePath("") }
            if case .fifo = kind {} else if !destination.options.allowsDevices {
                throw .refused("a device: \(currentPath)")
            }
            _ = try parent(count)
            checked = try checkRecorded(count, kind: .special, tag: tag, attachments: false, token: &token)
        } catch {
            try entryFailed(error, tag: tag, count: count)
            return
        }
        guard let checked else { return }
        let stored = storePath(count)
        specials.append(SpecialRecord(path: stored, count: count, kind: kind, metadata: metadata, tag: tag, aside: checked.aside))
        var claim = Claim(hash: checked.hash, start: stored, count: count, kind: .special, index: specials.count - 1)
        claim.modification = metadata.times.modification
        if checked.replacing >= 0 { claims[checked.replacing] = claim } else { claims.insert(claim) }
    }

    /// Adds extended attributes (an `XAT` blob, ``ExtendedAttributeBlob``) to an entry planned with `attachments`.
    /// A blob may come in several calls, in order.
    public mutating func addExtendedAttributes(_ blob: RawSpan, to entry: EntryToken) throws(DiskError) {
        try addBlob(blob, to: entry, isACL: false)
    }

    /// Adds an ACL (an Apple Archive `ACL` blob) to an entry planned with `attachments`.
    public mutating func addAccessControlList(_ blob: RawSpan, to entry: EntryToken) throws(DiskError) {
        try addBlob(blob, to: entry, isACL: true)
    }

    private mutating func addBlob(_ blob: RawSpan, to entry: EntryToken, isACL: Bool) throws(DiskError) {
        try checkStopped()
        guard entry.deferred >= 0, entry.deferred < deferred.count else { throw .refused("attachments for an entry planned without them") }
        let index = entry.deferred
        // A dropped or replaced entry's: nothing to keep.
        if deferred[index].struck { return }
        appendBlob(blob, to: index, isACL: isACL)
    }

    /// Adds `blob` to deferred record `index`, after what it has.
    private mutating func appendBlob(_ blob: RawSpan, to index: Int, isACL: Bool) {
        var range = isACL ? deferred[index].accessControlList : deferred[index].extendedAttributes
        if !range.isEmpty, !(lastBlob.entry == index && lastBlob.isACL == isACL && lastBlob.end == arena.count) {
            // Not contiguous with the earlier part: move that to the end first (blobs are self-delimiting entries).
            let earlier = Array(arena[range])
            range = arena.count..<arena.count
            arena.append(contentsOf: earlier)
            range = range.lowerBound..<arena.count
        }
        let start = range.isEmpty ? arena.count : range.lowerBound
        arena.append(copying: blob)
        range = start..<arena.count
        if isACL { deferred[index].accessControlList = range } else { deferred[index].extendedAttributes = range }
        lastBlob = (index, isACL, arena.count)
    }

    // MARK: Large files

    /// Opens a file whose contents come in pieces (``piece(_:of:at:count:)``), in order, as they arrive: each piece is a
    /// job, so pieces are written (and compressed, in parallel) while later ones are still coming. Suspends while all
    /// large-file slots (`ExtractionSettings.largeFileSlots`, 128) are in use, and, when it replaces an earlier file
    /// still being written (``DuplicatePolicy/keepLast``), until that's done.
    ///
    /// - Parameters:
    ///   - entry: Its path in the destination.
    ///   - size: The file's size.
    ///   - metadata: Its mode, times, flags, and owner.
    ///   - storage: Plain, or APFS-compressed by a policy.
    ///   - first: The file's first bytes (at least 8, for a policy that skips PNGs).
    ///   - minimumPieceSize: The smallest piece but the last: compressed files need pieces of at least a seventh of a
    ///     64 KiB chunk (a chunk spans at most 8 pieces); smaller ones are stored plain.
    ///   - attachments: Extended attributes or an ACL will be added: the file's mode, times, and flags wait for them.
    ///   - hardLinked: Other names will be linked to it (``hardLink(_:to:tag:)``).
    ///   - tag: The caller's tag for failures.
    public mutating func beginLargeFile(
        _ entry: EntryPath, size: Int, metadata: EntryMetadata = .init(), storage: Storage = .plain, first: RawSpan,
        minimumPieceSize: Int, attachments: Bool = false, hardLinked: Bool = false, tag: Int = 0
    ) async throws(DiskError) -> LargeFileToken where Source: PieceSource {
        let metadata = dated(metadata)
        try checkStopped()
        precondition(largeFile < 0, "a large file is already open")
        var count = setPath(entry)
        // As for `file`: stripped to nothing, skipped unless other names link to it.
        let stripped = strippedAway
        if !stripped { noteTopLevel(count) }
        let bytes = size == LargeFileToken.unknownSize ? 0 : size
        if stripped, !hardLinked {
            return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: strippedEntry(bytes: bytes, attachments: attachments))
        }
        var resolved: (directory: Int32, leaf: Int) = (root, 0)
        // As for `file`: written under a hidden name if its parent collides and other names link to it.
        var hidden = stripped
        do throws(DiskError) {
            if !hidden {
                guard count > 0 else { throw .unsafePath("") }
                resolved = try parent(count)
            }
        } catch {
            guard hardLinked, hiddenAfterCollision(count, tag: tag, bytes: bytes) else {
                let token = try entryFailed(error, tag: tag, count: count, bytes: bytes, attachments: attachments)
                return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
            }
            hidden = true
        }
        var hash: UInt64 = 0
        var replacing = -1
        do throws(DiskError) {
            if !hidden { hash = fold(count) }
            switch hidden ? .claim : try decide(findClaim(count, hash: hash), later: .largeFile, count: count) {
            case .claim: break
            case .merge: preconditionFailure("a file doesn't merge")
            case let .replace(index):
                let aside = try displace(index)
                replacing = index
                if aside >= 0 {
                    // The earlier file is under way: waited for here (on the planner, not a file system lane), then set
                    // aside through its own spelling.
                    let earlier = asides[aside]
                    switch await context.waitForJob(earlier.after) {
                    case .stopped:
                        try checkStopped()
                        throw .stopped
                    case .made:
                        let destination = destination, probe = context.probe, current = currentRef
                        // Unsafe: the earlier path's NUL-terminated copy, and this entry's path (for messages), to
                        // `setAside`. Safe: the copy is valid inside the body; the path buffer holds this entry's path,
                        // unchanged during the call.
                        try unsafe CString.with(arena.span.bytes.extracting(earlier.path..<(earlier.path + earlier.count))) { name throws(DiskError) in
                            try unsafe destination.setAside(destination.root, name, sequence: earlier.after, hidden: earlier.hide, probe: probe, path: current)
                        }
                    case .unmade:
                        break
                    }
                }
            case .drop:
                guard hardLinked else {
                    let token = dropped(count, bytes: bytes, attachments: attachments)
                    return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
                }
                _ = dropped(count, bytes: bytes, attachments: false, countsProgress: false)
                hidden = true
            case let .refuse(error):
                guard hardLinked else {
                    let token = refused(error, count: count, tag: tag, bytes: bytes, attachments: attachments)
                    return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
                }
                _ = refused(error, count: count, tag: tag, bytes: bytes, attachments: false, countsProgress: false)
                hidden = true
            }
            if hidden {
                let place = try setHiddenPath()
                count = place.count
                resolved = (place.directory, place.leaf)
            }
        } catch {
            // Stopped while it waited: the extraction's failure, not this entry's.
            try checkStopped()
            let token = try entryFailed(error, tag: tag, count: count, bytes: bytes, attachments: attachments)
            return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
        }
        let stored = storePath(count)
        var token = EntryToken.none
        let defers = attachments || (hardLinked && metadata.flags & Self.lockingFlags != 0)
        var deferredIndex = -1
        let identity = defers && destination.identifiesFiles ? context.identities.next() : -1
        if defers || hardLinked {
            if defers {
                deferred.append(DeferredEntry(kind: .file, path: stored, count: count, metadata: metadata, tag: tag, identity: identity))
                deferredIndex = deferred.count - 1
            }
            token = EntryToken(deferred: deferredIndex, path: hardLinked ? stored : -1, identity: identity)
        }
        context.makeLargeFileTables()
        // `nil` only from a closed pool, and this one is never closed.
        guard let index = await context.freeLargeFiles.acquire() else { preconditionFailure("the large-file slots were closed") }
        let state = context.largeFiles.make(index)
        // Unsafe: copies the path and its NUL from the path buffer into the slot's path storage. Safe: `count + 1`
        // bytes, at most `PATH_MAX`, which `setPath` (or `setHiddenPath`) wrote (nothing has changed them since); the
        // slot's storage is `PATH_MAX + 1` bytes, and no writer reads it now: the planner holds `index`, and no job
        // names it yet.
        unsafe state.path.base.copyMemory(from: path.base, byteCount: count + 1)
        state.pathCount = count
        state.directory = resolved.directory
        state.leaf = resolved.leaf
        state.size = size
        state.metadata = metadata
        state.mode = destination.finalMode(metadata.mode, default: 0o644)
        state.deferred = defers
        state.tag = tag
        state.sequence = -1
        state.chunkCount = size == LargeFileToken.unknownSize ? 0 : (size + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
        state.policy = nil
        // Fork offsets are 32-bit (`Decmpfs.forkFits`); pieces must be big enough for a chunk's pieces to fit a bridge.
        // (A streamed file's unknown size is past the limit: plain.)
        if case let .compressed(policy) = storage, destination.compresses, Decmpfs.forkFits(size: size, layout: policy.codec.forkLayout),
           minimumPieceSize * (Bridge<Source.Contents>.capacity - 1) >= Decmpfs.chunkSize, policy.allowsFork,
           !policy.skips(size: size, first: first.extracting(first: min(8, first.byteCount))) {
            state.policy = policy
        }
        // A compressed file's chunks start after its table (a plain file's offset is unused).
        state.resetTurns(forkOffset: (state.policy?.codec.forkLayout ?? .offsets).dataStart(chunks: state.chunkCount))
        state.outstanding.store(1, ordering: .relaxed)
        // Opened here, so no piece's writer waits for the file to exist.
        // Unsafe: a C string from `leaf` bytes into the slot's path. Safe: the path copied above, NUL-terminated;
        // `leaf` is where its last component starts (`parent`), before the NUL; bytes are `CChar`-compatible.
        let name = unsafe state.path.base.advanced(by: resolved.leaf).assumingMemoryBound(to: CChar.self)
        // Something was there, and is kept (``ExistingItemPolicy/skip``).
        var isKept = false
        do throws(DiskError) {
            // Unsafe: `name` to `createFile`. Safe: NUL-terminated, in the slot's storage, which lives as long as the
            // extraction and isn't changed during the call; `createFile` doesn't keep it.
            let descriptor = try unsafe destination.createFile(resolved.directory, name, mode: destination.creationMode(state.mode), path: state.pathRef)
            isKept = descriptor < 0
            if !isKept, identity >= 0 {
                var info = stat()
                if Sys.fstat(descriptor, &info) == 0 { context.identities.record(identity, info) }
            }
            if !isKept { state.file.adopt(OwnedDescriptor(adopting: descriptor, kind: .largeFile)) }
        } catch {
            context.freeLargeFiles.release(index)
            if deferredIndex >= 0 { deferred[deferredIndex].struck = true }
            // What it replaced is out of the plan and counted: a later entry there finds nothing planned.
            if replacing >= 0 { claims[replacing].kind = .vacant }
            let token = try entryFailed(error, tag: tag)
            return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
        }
        if !hidden {
            // Under way from here: a later entry at this item waits for it.
            if let states = context.jobStates {
                state.sequence = states.next()
                states.markStarted(state.sequence)
            }
            var claim = Claim(hash: hash, start: stored, count: count, kind: .largeFile, index: state.sequence)
            claim.flags = hardLinked ? Claim.linked : 0
            claim.deferred = Int32(deferredIndex)
            claim.modification = metadata.times.modification
            if replacing >= 0 { claims[replacing] = claim } else { claims.insert(claim) }
        }
        if isKept {
            // As a writer leaves a small file it skips: planned (its links link what's there), not made, done. Its pieces go nowhere.
            context.counters.count(.skipped, bytes: 0)
            context.noteNotMade(stored)
            progress?.add(entries: 1, bytes: bytes)
            if state.sequence >= 0 { context.jobStates?.finish(state.sequence, made: false) }
            context.freeLargeFiles.release(index)
            return LargeFileToken(slot: -1, size: size, isCompressed: false, entry: token)
        }
        largeFile = index
        largePiece = 0
        largeNext = 0
        largeBridge = Bridge()
        largeBridgedBytes = 0
        largeKind = .piece
        return LargeFileToken(slot: index, size: size, isCompressed: state.policy != nil, entry: token)
    }

    /// Opens a sparse file: its pieces (``piece(_:of:at:count:isLast:)``) are the bytes stored, one after another whatever holes are
    /// between them in the file (offsets and ``LargeFileToken``'s size count stored bytes), and `map` says where they go. A hole
    /// reads as zeros and takes no space on a volume that keeps them. Written plain. A file with nothing stored is all planned here.
    ///
    /// The report and the progress count the bytes stored, not the size, which only the archive's word may stand behind: one the
    /// volume refuses fails the file.
    ///
    /// - Parameters:
    ///   - map: Its pieces, ended (``SparseMap/end(at:)``): copied.
    ///   - nothing: Contents that hold nothing (releasing them does nothing), for the job of a file with nothing stored.
    public mutating func beginSparseFile(
        _ entry: EntryPath, map: SparseMap, nothing: Source.Contents, metadata: EntryMetadata = .init(), attachments: Bool = false,
        hardLinked: Bool = false, tag: Int = 0
    ) async throws(DiskError) -> LargeFileToken where Source: PieceSource {
        let file = try await beginLargeFile(
            entry, size: map.storedByteCount, metadata: metadata, storage: .plain, first: RawSpan(), minimumPieceSize: 0, attachments: attachments,
            hardLinked: hardLinked, tag: tag
        )
        guard file.slot >= 0 else {
            context.source.release(nothing)
            return file
        }
        let state = context.largeFiles[file.slot]
        if holeBlockSize < 0 { holeBlockSize = Sys.holeBlockSize(state.descriptor) }
        state.map.copy(map)
        state.cursor = SparseMap.Cursor()
        state.holeBlockSize = holeBlockSize
        // On APFS even without a hole: a file that grows while its pieces come slowly, seconds from first to last, is given more
        // space than it needs, for good (128 KiB for 100,000 bytes); one whose size is set first isn't.
        state.needsSize = holeBlockSize > 0 || map.size > map.storedByteCount
        state.nextHole = 0
        state.writtenEnd = 0
        // Asked for each: the zeros a file holds until they're punched (LargeFile.punchLag) are space other files can't have meanwhile,
        // and one that finds none has nothing to fall back on.
        state.fillsHoles = holeBlockSize > 0 && Sys.freeByteCount(state.descriptor) >= LargeFile.fillingFreeByteCount
        largeKind = .sparsePiece
        guard map.storedByteCount == 0 else {
            context.source.release(nothing)
            return file
        }
        // The last job is the only one: it takes over the planner's hold on the file.
        var job = WriteJob<Source.Contents>(kind: .sparsePiece, contents: nothing)
        job.largeFile = file.slot
        job.tag = tag
        largeFile = -1
        // Unsafe: a raw buffer to `push`. Safe: empty (`nil`, 0 bytes: the job carries no path), so nothing is read
        // through it.
        _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: nil, count: 0))
        return file
    }

    /// Opens a file whose size isn't known until its last piece (a single compressed stream's output): pieces come in
    /// order as they're decoded, the last marked (``piece(_:of:at:count:isLast:)``), and it's written plain (APFS
    /// compression needs the chunk count first). Otherwise as ``beginLargeFile(_:size:metadata:storage:first:minimumPieceSize:attachments:hardLinked:tag:)``.
    public mutating func beginStreamedFile(
        _ entry: EntryPath, metadata: EntryMetadata = .init(), attachments: Bool = false, hardLinked: Bool = false, tag: Int = 0
    ) async throws(DiskError) -> LargeFileToken where Source: PieceSource {
        try await beginLargeFile(
            entry, size: LargeFileToken.unknownSize, metadata: metadata, storage: .plain, first: RawSpan(), minimumPieceSize: 0,
            attachments: attachments, hardLinked: hardLinked, tag: tag
        )
    }

    /// Queues the next piece of a large file: `count` bytes at `fileOffset` (pieces in order, the last ending at the
    /// file's size). Takes `contents`, as ``file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)`` does.
    ///
    /// Each piece starts where the last ended (the first at 0), holds at least a byte (a streamed file's last may be
    /// empty), and ends within the file's size: one that doesn't fails the file (``DiskError/invalidMetadata(_:)``:
    /// thrown, or recorded for its tag), which is removed.
    ///
    /// - Parameter isLast: For a streamed file (``beginStreamedFile(_:metadata:attachments:hardLinked:tag:)``), whether
    ///   this piece is its last: its end is the file's size. Ignored for a file whose size was given.
    public mutating func piece(
        _ contents: Source.Contents, of file: LargeFileToken, at fileOffset: Int, count: Int, isLast streamEnds: Bool = false
    ) async throws(DiskError) where Source: PieceSource {
        guard file.slot >= 0, file.slot == largeFile, !context.isStopped else {
            context.source.release(contents)
            try checkStopped()
            // A streamed file that isn't written (kept, dropped): its size wasn't known when it was counted done.
            if file.slot < 0, file.size == LargeFileToken.unknownSize { progress?.add(entries: 0, bytes: count) }
            return
        }
        let state = context.largeFiles[file.slot]
        let isStreamed = file.size == LargeFileToken.unknownSize
        let (end, overflows) = fileOffset.addingReportingOverflow(count)
        guard fileOffset == largeNext, count > 0 || (isStreamed && streamEnds && count == 0), !overflows, isStreamed || end <= file.size else {
            context.source.release(contents)
            let name = state.pathRef.string
            let expected = isStreamed ? "" : " of \(file.size)"
            let error = DiskError.invalidMetadata("a piece of \(count) bytes at \(fileOffset), where byte \(largeNext)\(expected) was next: \(name)")
            // The file fails (removed once no piece of it is left), and the failure stops the extraction or is listed.
            await abandonOpenFile()
            context.fail(.disk(error), path: name, tag: state.tag)
            if context.options.stopsOnFirstFailure { throw error }
            return
        }
        largeNext = end
        let isLast = isStreamed ? streamEnds : fileOffset + count == file.size
        // A streamed file's size, now that it's known: read by the writer that finishes the file, after this job.
        if isStreamed, isLast { state.size = fileOffset + count }
        let chunkSize = Decmpfs.chunkSize
        if state.policy != nil, !isLast, (fileOffset + count) / chunkSize == fileOffset / chunkSize {
            // No chunk ends in this piece: no job. Its bytes go to the piece that completes the chunk, which counts them
            // in the progress too.
            largeBridge.append(contents, fileOffset: fileOffset, count: count)
            largeBridgedBytes += count
            return
        }
        var job = WriteJob<Source.Contents>(kind: largeKind, contents: contents)
        job.largeFile = file.slot
        job.piece = largePiece
        job.fileOffset = fileOffset
        job.count = count
        job.size = isStreamed && isLast ? fileOffset + count : file.size
        job.tag = state.tag
        if state.policy != nil {
            job.bridge = largeBridge
            job.bridgedBytes = largeBridgedBytes
            largeBridge = Bridge()
            largeBridgedBytes = 0
            if !isLast, (fileOffset + count) % chunkSize != 0 {
                // The next chunk starts here: keep the bytes for the piece that completes it.
                context.source.retain(contents)
                largeBridge.append(contents, fileOffset: fileOffset, count: count)
            }
        }
        largePiece += 1
        // The last piece takes over the planner's hold on the file.
        if !isLast { state.outstanding.add(1, ordering: .relaxed) }
        // Unsafe: a raw buffer to `push`. Safe: empty (`nil`, 0 bytes: a piece job carries no path), so nothing is
        // read through it.
        _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: nil, count: 0))
        if isLast { largeFile = -1 }
    }

    // MARK: Deferred files

    /// The files their sources deferred (``DiskError/deferred``) so far that ``requeueDeferred(_:)`` will queue again:
    /// their tags, in push order. Call it once the writers are done with every file that may be deferred (the source
    /// knows: it deferred them), then make their new contents and call ``requeueDeferred(_:)``.
    ///
    /// A deferred file a later entry replaced (``DuplicatePolicy/keepLast``) is dropped here, done in the progress as a
    /// superseded file is, unless other names link to it: then it's queued again under the hidden name it was kept
    /// under, its links made from there. Each call takes the files deferred since the last.
    ///
    /// - Returns: The tags of the files to queue again, in the order they were planned.
    public mutating func deferredTags() -> [Int] {
        var taken = context.parked.withLock { jobs in
            defer { jobs = [] }
            return jobs
        }
        taken.sort { $0.order < $1.order }
        var tags: [Int] = []
        tags.reserveCapacity(taken.count)
        for job in taken {
            if job.sequence >= 0, let hide = displaced[job.sequence], hide < 0 {
                // Replaced, its item removed: dropped, done as far as progress goes (the data and the fork, saturating
                // as the planner's sum does).
                progress?.add(entries: 1, bytes: max(0, job.size).addingSaturating(max(0, job.resourceForkSize)))
                context.jobStates?.finish(job.sequence, made: false)
                continue
            }
            requeueing.append(job)
            tags.append(job.tag)
        }
        return tags
    }

    /// Queues the files ``deferredTags()`` returned again, in that order, each with the contents `contents` makes for
    /// its tag: written as if planned now, at the item they were planned at (or the hidden name they're kept under),
    /// with their metadata, their claims kept (not duplicates of themselves). What they were to set aside first was set
    /// aside the first time. Run it beside whatever produces the new contents (a pass decoding them): it suspends while
    /// the queue is full.
    ///
    /// - Parameter contents: The new contents for a tag; a failure it throws is that file's (recorded, or stopping the
    ///   extraction, as the settings say).
    /// - Throws: The extraction's failure, if it stopped (cancelled, or a failure with
    ///   ``ExtractionSettings/stopsOnFirstFailure``): the files not queued yet aren't (their tags' contents never
    ///   made).
    public mutating func requeueDeferred(_ contents: (_ tag: Int) throws(EntryError<Source.Failure>) -> Source.Contents) async throws(DiskError) {
        defer { requeueing = [] }
        for index in requeueing.indices {
            try checkStopped()
            let parked = requeueing[index]
            // A replaced file with names linked to it goes to its hidden name: resolved before its contents are
            // made, so a failure here leaves no contents unreleased.
            let hidden: (path: [UInt8], directory: Int32, leaf: Int)? = if parked.sequence >= 0, let hide = displaced[parked.sequence] {
                try hiddenPlace(hide)
            } else {
                nil
            }
            var job: WriteJob<Source.Contents>
            do throws(EntryError<Source.Failure>) {
                job = try WriteJob(kind: .file, contents: contents(parked.tag))
            } catch {
                if parked.sequence >= 0 { context.jobStates?.finish(parked.sequence, made: false) }
                context.noteNotMade(parked.order)
                context.fail(error, path: String(decoding: parked.path, as: UTF8.self), tag: parked.tag)
                continue
            }
            job.directory = parked.directory
            job.leaf = parked.leaf
            job.size = parked.size
            job.metadata = parked.metadata
            job.storage = parked.storage
            job.deferred = parked.deferred
            job.tag = parked.tag
            job.identity = parked.identity
            job.count = parked.resourceForkSize
            job.attributes = parked.attributes
            job.order = parked.order
            var path = parked.path
            if let hidden {
                // Replaced, but other names link to it: straight to its hidden name, outside the job states (the
                // passes after the writers find nothing to set aside for it).
                path = hidden.path
                job.directory = hidden.directory
                job.leaf = hidden.leaf
                context.jobStates?.finish(parked.sequence, made: false)
            } else if parked.sequence >= 0, let states = context.jobStates {
                // `park` stored exactly `parked` and nothing else moves a parked state but `supersedeParked`, whose
                // jobs `deferredTags` dropped: so this always succeeds.
                let requeued = states.requeue(parked.sequence)
                precondition(requeued, "a parked job left its parked state before it was queued again")
                job.sequence = parked.sequence
            }
            // Unsafe: the path's bytes into the planner's path buffer. Safe: a path the planner made (under `PATH_MAX`
            // bytes), into the buffer's `PATH_MAX + 1`.
            path.withUnsafeBytes { unsafe self.path.base.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            // Unsafe: a buffer over the path buffer's first bytes, to `push`, across its waits. Safe: the planner's own
            // buffer, written just above, unchanged until `push` returns (the planner is suspended in this call).
            _ = unsafe await context.queue.push(job, path: unsafe UnsafeRawBufferPointer(start: self.path.base, count: path.count))
        }
    }

    /// The probe directory's hidden name `number` (`PROBE/hN`, as ``storeHiddenPath(_:)`` spells it): its bytes, the
    /// probe directory's descriptor, and where the name starts.
    private func hiddenPlace(_ number: Int) throws(DiskError) -> (path: [UInt8], directory: Int32, leaf: Int) {
        let probe = try context.probe.make(in: destination)
        var path = context.probe.name
        path.append(0x2F)
        let leaf = path.count
        // Unsafe: the name's C string, measured and copied. Safe: NUL-terminated, valid inside the body.
        unsafe ProbeDirectory.withName(0x68, number) { name in
            let length = unsafe strlen(name)
            unsafe path.append(contentsOf: UnsafeRawBufferPointer(start: name, count: length))
        }
        return (path, probe, leaf)
    }

    /// After a failure mid-file, or a plan that ended before a file's last piece: releases what the planner holds and
    /// closes the file if no piece is left (it's removed).
    ///
    /// - Parameter planReturned: The plan returned without a failure: an open file is one the plan didn't finish, a
    ///   failure of its own (recorded for its tag, or stopping the extraction), not dropped silently.
    mutating func abandonOpenFile(planReturned: Bool = false) async {
        for index in 0..<largeBridge.count {
            context.source.release(largeBridge[index].contents)
        }
        largeBridge = Bridge()
        largeBridgedBytes = 0
        guard largeFile >= 0 else { return }
        let state = context.largeFiles[largeFile]
        if planReturned, !context.isStopped {
            let name = state.pathRef.string
            context.fail(.disk(.invalidMetadata("the plan ended before the file's last piece: \(name)")), path: name, tag: state.tag)
        }
        state.failTurns()
        let index = largeFile
        largeFile = -1
        if state.outstanding.subtract(1, ordering: .acquiringAndReleasing).newValue == 0 {
            state.file.close()
            // Unsafe: a C string from `leaf` bytes into the slot's path storage, to `unlinkat`. Safe: `beginLargeFile`
            // copied the path there NUL-terminated, with `leaf` where its last component starts; no piece is left
            // (the count just reached 0), so only the planner uses the slot until its index is released, below.
            _ = unsafe Sys.unlinkat(state.directory, state.path.base.advanced(by: state.leaf).assumingMemoryBound(to: CChar.self), AT_SYMLINK_NOFOLLOW_ANY)
            if state.sequence >= 0 { context.jobStates?.finish(state.sequence, made: false) }
            context.freeLargeFiles.release(index)
        }
    }

    func closeDirectories() {
        directories.closeAll()
    }

    // MARK: Symbolic links that stay inside

    /// With ``SymbolicLinkPolicy/withinDestination`` (after the writers, before any link is made): every planned
    /// symbolic link, and every hard link to one (another name for the link, at its own depth), is followed through the
    /// plan's other links and those already in the destination (``LinkResolution``); one that leaves the destination is
    /// refused: struck (what it replaced still set aside, as for a link whose target failed) and its failure recorded.
    /// Against the whole plan, so the order of the links doesn't matter.
    mutating func refuseLinksLeavingDestination() throws(DiskError) {
        guard destination.options.symbolicLinks == .withinDestination, links.count > 0 else { return }
        for index in 0..<links.count where !links[index].struck && links[index].target >= 0 {
            let link = links[index]
            if try stays(link: Array(arena[link.path..<(link.path + link.count)]), target: arenaString(at: link.target)) { continue }
            links[index].struck = true
            links[index].targetFailed = true
            if link.deferred >= 0 { deferred[link.deferred].struck = true }
            try refuseLink(at: link.path, tag: link.tag)
        }
        for index in 0..<hardLinks.count where hardLinks[index].toLink && !hardLinks[index].struck {
            let link = hardLinks[index]
            guard let target = try linkTarget(at: arenaString(at: link.target)) else { continue }
            if try stays(link: arenaString(at: link.path), target: target) { continue }
            hardLinks[index].struck = true
            try refuseLink(at: link.path, tag: link.tag)
        }
    }

    /// Whether a link at `link` to `target` stays inside, followed through the links it meets.
    private mutating func stays(link: [UInt8], target: [UInt8]) throws(DiskError) -> Bool {
        var resolution = LinkResolution(link: link, target: target)
        while true {
            switch resolution.next() {
            case .inside: return true
            case .outside: return false
            case .lookUp: if let next = try linkTarget(at: resolution.resolved) { resolution.follow(next) }
            }
        }
    }

    /// The target of the symbolic link at `path` once the links are made: the plan's (a hard link to a link has its
    /// link's), else one already in the destination; `nil` if it isn't a link.
    private mutating func linkTarget(at path: [UInt8], depth: Int = 0) throws(DiskError) -> [UInt8]? {
        let count = path.count
        guard count > 0, count < Int(PATH_MAX) else { return nil }
        // Unsafe (the next two): copies the path into the path buffer and stores its NUL. Safe: `count` bytes under
        // `PATH_MAX`, and the NUL, within the buffer's `PATH_MAX + 1`; the array's buffer is valid inside the closure.
        path.withUnsafeBytes { unsafe self.path.base.copyMemory(from: $0.baseAddress!, byteCount: count) }
        unsafe self.path.base.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        let found = try findClaim(count, hash: fold(count))
        if found >= 0 {
            let claim = claims[found]
            switch claim.kind {
            case .symbolicLink:
                let link = links[Int(claim.index)]
                return link.target >= 0 ? arenaString(at: link.target) : nil
            case .hardLink where hardLinks[Int(claim.index)].toLink && depth == 0:
                // A chain names its first link (`hardLink(_:toPath:tag:)`): one step.
                return try linkTarget(at: arenaString(at: hardLinks[Int(claim.index)].target), depth: 1)
            default:
                break
            }
        }
        return destination.existingLinkTarget(path)
    }

    /// The NUL-terminated bytes at `offset` in the arena, without the NUL.
    private func arenaString(at offset: Int) -> [UInt8] {
        var end = offset
        while arena[end] != 0 {
            end += 1
        }
        return Array(arena[offset..<end])
    }

    /// Records a link refused for leaving the destination: it stops the extraction or is listed, as the settings say.
    private func refuseLink(at path: Int, tag: Int) throws(DiskError) {
        let name = String(decoding: arenaString(at: path), as: UTF8.self)
        let error = DiskError.refused("a symbolic link out of the destination: \(name)")
        context.fail(.disk(error), path: name, tag: tag)
        if context.options.stopsOnFirstFailure { throw error }
    }
}

/// What an extraction has planned at a path (``Planner/claim(at:)``).
public struct PlannedItem: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case file, directory, symbolicLink, hardLink, other }
    public var kind: Kind
    /// The entry's modification time, if it had one.
    public var modification: Timestamp?
}

/// A symbolic link's claimed path, waiting for its target (``Planner/reserveSymbolicLink(_:metadata:attachments:tag:)``).
public struct LinkReservation: Sendable, Hashable {
    /// The link's record, or -1 (dropped, or failed).
    let record: Int
    /// The link's entry: to add extended attributes to it (planned with `attachments`).
    public let entry: EntryToken
    /// Its claim, or -1.
    var claim = -1
}

// MARK: - The directory table

/// The directories made or checked so far, by path, each with its descriptor (-1 unless directories are opened):
/// a file's parent is in it, or is made (and checked) before the file. An open-addressed table keyed by the path's
/// bytes, in one arena: no allocation per lookup. Only the planner touches it.
struct DirectoryTable: ~Copyable {
    private var arena: [UInt8] = []
    private var entries: [(hash: UInt64, start: Int, count: Int, descriptor: Int32, isNew: Bool)] = []
    /// Indices into `entries`, plus one; 0 is empty. A power of two, at most half full.
    private var slots: [Int32] = Array(repeating: 0, count: 1 << 10)

    init() {}

    @inline(__always)
    private static func hash(_ bytes: RawSpan) -> UInt64 {
        // FNV-1a.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for index in 0..<bytes.byteCount {
            hash = (hash ^ UInt64(bytes.byte(at: index))) &* 0x100_0000_01B3
        }
        return hash
    }

    /// The directory at `path`: its descriptor (-1: not opened), or `nil` if it isn't known.
    func lookup(_ path: RawSpan) -> Int32? { find(path).map { entries[$0].descriptor } }

    /// Whether the directory at `path` is known to be the extraction's own: it wasn't there before.
    func isNew(_ path: RawSpan) -> Bool { find(path).map { entries[$0].isNew } ?? false }

    private func find(_ path: RawSpan) -> Int? {
        if entries.isEmpty { return nil }
        let hash = Self.hash(path)
        let count = path.byteCount
        let mask = slots.count - 1
        var slot = Int(truncatingIfNeeded: hash) & mask
        while slots[slot] != 0 {
            let index = Int(slots[slot]) - 1, entry = entries[index]
            if entry.hash == hash, entry.count == count,
               arena.span.bytes.extracting(entry.start..<(entry.start + count)).bytesEqual(path) {
                return index
            }
            slot = (slot + 1) & mask
        }
        return nil
    }

    mutating func insert(_ path: RawSpan, descriptor: Int32, isNew: Bool) {
        if (entries.count + 1) * 2 > slots.count { grow() }
        let hash = Self.hash(path)
        let start = arena.count
        arena.append(copying: path)
        entries.append((hash, start, path.byteCount, descriptor, isNew))
        place(entries.count - 1)
    }

    private mutating func place(_ index: Int) {
        let mask = slots.count - 1
        var slot = Int(truncatingIfNeeded: entries[index].hash) & mask
        while slots[slot] != 0 {
            slot = (slot + 1) & mask
        }
        slots[slot] = Int32(index + 1)
    }

    private mutating func grow() {
        slots = Array(repeating: 0, count: slots.count * 2)
        for index in entries.indices {
            place(index)
        }
    }

    func closeAll() {
        for entry in entries where entry.descriptor >= 0 {
            Sys.close(entry.descriptor)
        }
    }
}
