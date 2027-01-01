import Bytes
import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An arena shared read-only by a pass's lanes: the planner's, complete when the passes run.
@safe
struct SharedArena: @unchecked Sendable {
    // Unchecked: read only, by the lanes of one pass, while the planner (which owns it) waits for them.
    let base: UnsafeRawPointer

    init(_ base: UnsafeRawPointer) {
        // Unsafe: stores the arena's base pointer. Safe: read only by `cString` and `span`, during the passes, while
        // `Planner.finish` keeps the array it points into alive and unchanged.
        unsafe self.base = base
    }

    @inline(__always)
    func cString(_ offset: Int) -> UnsafePointer<CChar> {
        // Unsafe: a C string at `offset` in the arena. Safe: callers pass only offsets the planner recorded
        // (`storePath`, a link's target), each the start of bytes it appended with a NUL after them; the arena
        // outlives the pass, and bytes are `CChar`-compatible.
        unsafe (base + offset).assumingMemoryBound(to: CChar.self)
    }

    @inline(__always) @_lifetime(borrow self)
    func span(_ range: Range<Int>) -> RawSpan {
        // Unsafe (the next two): a span over `range` of the arena, its lifetime set by hand to a borrow of `self`.
        // Safe: callers pass only ranges the planner recorded for blobs it appended (`addBlob`), within the arena;
        // the arena outlives the pass, as does every copy of this value used in it.
        let span = unsafe RawSpan(_unsafeStart: base + range.lowerBound, byteCount: range.count)
        return unsafe _overrideLifetime(span, borrowing: self)
    }
}

// Arrays of records here are asked for their `count`, never `isEmpty` or `indices`: on an array of a type of our own
// those are calls into the standard library's unspecialized code, which first looks up the array's conformance (6 to 9
// mallocs a type, once a process, before a pass with nothing to do returns).

extension Planner {
    /// The passes after the writers: file copies, hard links, special files, symbolic links, deferred metadata,
    /// refused hard links' copies, directories (each timed as its ``ExtractionPhase``).
    mutating func finish() async throws(DiskError) {
        unmarkedFolders()
        // Links leaving the destination are refused first: struck before the passes (what such a link replaced is set
        // aside all the same, as for a link whose target failed).
        try refuseLinksLeavingDestination()
        try resolveAttachmentTargets()
        var phaseStarted = MonotonicClock.now
        func phase(_ name: ExtractionPhase, _ phases: inout [ExtractionPhase: Double]) {
            let now = MonotonicClock.now
            phases[name] = Double(now - phaseStarted) / 1e9
            phaseStarted = now
        }
        arena.append(0) // Never empty: lanes take its base.
        let arena = arena
        let width = max(1, context.options.passWidth)
        let progress = context.options.progress?.slot(0)
        // Unsafe: the array's base address, taken out of `withUnsafeBytes` and kept for the passes. Safe: `arena` is a
        // constant holding the array's storage (not empty: a byte was just appended, so the base isn't `nil`), never
        // mutated, and kept alive past the last pass by the `defer` below; a native array's storage doesn't move
        // while that holds, and the lanes only read it.
        let shared = unsafe SharedArena(arena.withUnsafeBytes { $0.baseAddress! })
        defer { withExtendedLifetime(arena) {} }
        do {
            // Files the links and special files replace (`.keepLast`), set aside before anything takes their names.
            try setAsideReplaced(shared)
            // Copies before the hard links: a link to a copy links the copy.
            try await fileCopyPass(shared, width: width, progress: progress)
            phase(.fileCopies, &phases)
            let refused = try await hardLinkPass(shared, width: width, progress: progress)
            phase(.hardLinks, &phases)
            try specialPass(shared, progress: progress)
            phase(.specialFiles, &phases)
            try await linkPass(shared, width: width, progress: progress)
            // Hard links to symbolic links (tar's), now that the links are there: each links the link itself.
            let refusedToLinks = try await hardLinkPass(shared, width: width, progress: progress, toLinks: true)
            phase(.symbolicLinks, &phases)
            try await deferredPass(shared, width: width)
            phase(.deferred, &phases)
            // After the deferred pass (the files they copy are finished), before the directories' (their times).
            try await refusedLinkCopyPass(refused + refusedToLinks, shared, width: width, progress: progress)
            phase(.refusedLinkCopies, &phases)
            // Hidden names are linked and copied by now; removed before the directories' times are set (the
            // destination's own included).
            context.probe.remove(from: destination)
            try await directoryPass(shared, width: width)
            directoriesDone = true
            phase(.directories, &phases)
        }
    }

    /// Runs `body` for items `0..<count` on up to `width` workers (`forEachClaimed`), checking for cancellation and a
    /// stop before each item. Their work is file system calls, each blocking its thread: `width` is the passes' width
    /// (``ExtractionSettings/passWidth``).
    ///
    /// Claimed, so a slow call (a copy) holds up no other worker, but spread: claim `k` is item
    /// `(k % workers) * stride + k / workers`, so the workers start `stride` items apart and stay apart. Claimed in
    /// order, they'd all work on neighbouring items, which share folders and files: a `.xip`'s consecutive hard links
    /// mostly name the same file from sibling SDKs. The Xcode 27.3 RC's 26,164 links took 5.9–6.3 s claimed in order,
    /// 3.2 s spread, 2.8 s spread over six workers (Disk/RESULTS.md, 2026-12-18).
    ///
    /// - Parameter itemsPerWorker: Items worth another worker (a task: 3 mallocs, and tens of microseconds until it
    ///   runs): 1 where one can be long (a copy), more for a few short calls each. One worker's worth runs here, without
    ///   a task.
    private func inLanes(
        _ count: Int, width: Int, itemsPerWorker: Int = 1, _ body: @escaping @Sendable (Int) throws(DiskError) -> Void
    ) async throws(DiskError) {
        guard count > 0 else { return }
        // The first failure of the pass, over its lanes.
        let failure = FirstFailure<DiskError>()
        let context = context
        let workers = min(max(width, 1), (count + itemsPerWorker - 1) / itemsPerWorker)
        let stride = (count + workers - 1) / workers
        // Every claim is made after cancellation too (`forEachClaimed`): each returns at once. The claims past the last
        // item (fewer than `workers`: the last stride's shortfall) do nothing.
        await forEachClaimed(workers * stride, workers: workers, state: {}) { claim, _ in
            let index = (claim % workers) * stride + claim / workers
            guard index < count else { return }
            if Task.isCancelled {
                failure.record(.cancelled)
                return
            }
            if context.isStopped { return }
            do throws(DiskError) {
                try body(index)
            } catch {
                if context.options.stopsOnFirstFailure { failure.record(error) }
            }
        }
        if let error = failure.failure {
            context.fail(.disk(error), path: "", tag: -1, stopping: true)
            throw error
        }
        if let stopping = context.stoppingDiskFailure { throw stopping }
    }

    private static func record(_ context: ExtractionContext<Source>, _ error: DiskError, path: UnsafePointer<CChar>, tag: Int) throws(DiskError) {
        if !context.options.stopsOnFirstFailure {
            // Unsafe: `path` as a `PathRef` (`strlen`, then its bytes). Safe: the caller's NUL-terminated string in
            // the arena, which outlives the pass; read at once, into the failure's string.
            context.fail(.disk(error), path: unsafe PathRef(cString: path).string, tag: tag)
            return
        }
        throw error
    }

    // MARK: Replaced files

    /// The files that links, hard links, and special files replace (``DuplicatePolicy/keepLast``), finished by the
    /// writers: each set aside through its own spelling (removed, or kept under a hidden name for the links to it).
    /// One at a time: rare.
    private func setAsideReplaced(_ arena: SharedArena) throws(DiskError) {
        guard let states = context.jobStates, asides.count > 0 else { return }
        let destination = destination, probe = context.probe, asides = asides
        func setAside(_ index: Int, path: Int, tag: Int) throws(DiskError) {
            guard index >= 0, states.isMade(asides[index].after) else { return }
            if Task.isCancelled { throw .cancelled }
            let earlier = asides[index]
            do throws(DiskError) {
                // Unsafe: the earlier item's path, and the replacing entry's (for messages), from the arena, to
                // `setAside`. Safe: `storePath`'s NUL-terminated copies, in the arena, which outlives the pass.
                try unsafe destination.setAside(
                    destination.root, arena.cString(earlier.path), sequence: earlier.after, hidden: earlier.hide, probe: probe, path: PathRef(cString: arena.cString(path))
                )
            } catch {
                // Unsafe: the path to `record`. Safe: as above.
                try unsafe Self.record(context, error, path: arena.cString(path), tag: tag)
            }
        }
        // (A link whose target failed still takes what it replaced away: that was counted replaced.)
        for link in links where !link.struck || link.targetFailed {
            try setAside(link.aside, path: link.path, tag: link.tag)
        }
        for link in hardLinks where !link.struck {
            try setAside(link.aside, path: link.path, tag: link.tag)
        }
        for special in specials where !special.struck {
            try setAside(special.aside, path: special.path, tag: special.tag)
        }
    }

    // MARK: Hard links

    /// - Parameter toLinks: Only the links to symbolic links (made after the symbolic links), or only the others.
    /// - Returns: The links the volume refused (indexes in `hardLinks`), for ``refusedLinkCopyPass(_:_:width:progress:)``.
    private mutating func hardLinkPass(_ arena: SharedArena, width: Int, progress: ExtractionProgress.Slot?, toLinks: Bool = false) async throws(DiskError) -> [Int] {
        let links = hardLinks, destination = destination
        let context = context
        // Nothing to make: return before the counters, the lock, and the closure allocate.
        if links.count == 0 { return [] }
        if toLinks {
            // An index loop: `contains(where: \.toLink)` ran the standard library's unspecialized `Sequence` code, which
            // boxed every record twice (2 mallocs a hard link: LESSONS, 2026-11-28).
            var any = false
            for index in 0..<links.count where links[index].toLink {
                any = true
                break
            }
            if !any { return [] }
        }
        let counter = RelaxedCounter(), skipped = RelaxedCounter()
        let refused = Mutex<[Int]>([])
        try await inLanes(links.count, width: width, itemsPerWorker: 4) { index throws(DiskError) in
            let link = links[index]
            // Replaced by a later entry at the same item; not this pass's; or a copy (made before).
            if link.struck || link.toLink != toLinks || link.isFileCopy { return }
            do throws(DiskError) {
                // Unsafe: two C strings from the arena to `makeHardLink`. Safe: `link.path` and `link.target` are
                // offsets `storePath` returned (the link's path, and the path of the file it names: from the token
                // this planner gave for it, or the earlier entry's path `hardLink(_:toPath:tag:)` took):
                // NUL-terminated strings in the arena, which outlives the pass.
                switch try unsafe destination.makeHardLink(arena.cString(link.path), to: arena.cString(link.target)) {
                case .made:
                    counter.add()
                    progress?.add(entries: 1, bytes: 0)
                case .skipped:
                    // Something kept there (`ExistingItemPolicy.skip`): done all the same.
                    skipped.add()
                    progress?.add(entries: 1, bytes: 0)
                case .unsupported:
                    refused.withLock { $0.append(index) }
                }
            } catch {
                // Unsafe: the link's path, from the arena, to `record`. Safe: the same NUL-terminated string.
                try unsafe Self.record(context, error, path: arena.cString(link.path), tag: link.tag)
            }
        }
        report.hardLinks += counter.value
        report.skipped += skipped.value
        return refused.withLock { $0 }
    }

    /// The copies (``Planner/fileCopy(_:ofPath:metadata:tag:)``), each a file of its own with its own metadata
    /// (``Destination/makeFileCopy(_:of:metadata:made:)``). Counted in ``ExtractionReport/files``.
    private mutating func fileCopyPass(_ arena: SharedArena, width: Int, progress: ExtractionProgress.Slot?) async throws(DiskError) {
        guard copies.count > 0 else { return }
        // A copy whose source had nothing planned may copy what was in the destination, not what a later entry made
        // there (unrar refuses a reference to a later entry): those fail.
        var later: Set<Int> = []
        // Copies whose check failed (the volume's probe of a name that folds like the source's): each fails with that
        // error, as it might copy what a later entry makes.
        var unchecked: [Int: DiskError] = [:]
        for index in 0..<hardLinks.count where hardLinks[index].sourceUnplanned && !hardLinks[index].struck {
            let count = setPath(stored: hardLinks[index].target)
            do throws(DiskError) {
                if try findClaim(count, hash: fold(count)) >= 0 { later.insert(index) }
            } catch {
                unchecked[index] = error
            }
        }
        let links = hardLinks, copies = copies, destination = destination
        let context = context
        let counter = RelaxedCounter(), skipped = RelaxedCounter()
        try await inLanes(links.count, width: width) { [later, unchecked] index throws(DiskError) in
            let link = links[index]
            if link.struck || !link.isFileCopy { return }
            do throws(DiskError) {
                if let error = unchecked[index] { throw error }
                if later.contains(index) {
                    // Unsafe: the source's path, from the arena. Safe: as below.
                    throw .refused("a copy of \(unsafe PathRef(cString: arena.cString(link.target)).string), which a later entry makes")
                }
                let made = link.targetIdentity >= 0 ? context.identities[link.targetIdentity] : nil
                // Unsafe: two C strings from the arena to `makeFileCopy`. Safe: as in the hard-link pass.
                if try unsafe destination.makeFileCopy(arena.cString(link.path), of: arena.cString(link.target), metadata: copies[link.copy], made: made) == .made {
                    counter.add()
                } else {
                    skipped.add()
                    context.noteNotMade(link.path)
                }
                progress?.add(entries: 1, bytes: 0)
            } catch {
                context.noteNotMade(link.path)
                // Unsafe: the copy's path, from the arena, to `record`. Safe: the same NUL-terminated string.
                try unsafe Self.record(context, error, path: arena.cString(link.path), tag: link.tag)
            }
        }
        report.files += counter.value
        report.skipped += skipped.value
    }

    /// The hard links the volume refused, made as copies of their files (``Destination/copyRefusedHardLink(_:to:)``).
    private mutating func refusedLinkCopyPass(_ refused: [Int], _ arena: SharedArena, width: Int, progress: ExtractionProgress.Slot?) async throws(DiskError) {
        guard !refused.isEmpty else { return }
        let links = hardLinks, destination = destination
        let context = context
        let counter = RelaxedCounter(), skipped = RelaxedCounter()
        try await inLanes(refused.count, width: width) { index throws(DiskError) in
            let link = links[refused[index]]
            do throws(DiskError) {
                // Unsafe: two C strings from the arena to `copyRefusedHardLink`. Safe: as in the hard-link pass.
                let made = link.targetIdentity >= 0 ? context.identities[link.targetIdentity] : nil
                if try unsafe destination.copyRefusedHardLink(arena.cString(link.path), to: arena.cString(link.target), toLink: link.toLink, made: made) == .made {
                    counter.add()
                    progress?.add(entries: 1, bytes: 0)
                } else {
                    skipped.add()
                    progress?.add(entries: 1, bytes: 0)
                }
            } catch {
                // Unsafe: the link's path, from the arena, to `record`. Safe: the same NUL-terminated string.
                try unsafe Self.record(context, error, path: arena.cString(link.path), tag: link.tag)
            }
        }
        report.hardLinks += counter.value
        report.skipped += skipped.value
    }

    // MARK: Special files

    private mutating func specialPass(_ arena: SharedArena, progress: ExtractionProgress.Slot?) throws(DiskError) {
        for special in specials where !special.struck {
            if Task.isCancelled { throw .cancelled }
            do throws(DiskError) {
                // Unsafe: a C string from the arena to `makeSpecialFile`. Safe: `special.path` is the offset
                // `storePath` returned for its path: `special.count` bytes and a NUL, in the arena, which outlives
                // the pass.
                switch try unsafe destination.makeSpecialFile(arena.cString(special.path), count: special.count, special.kind, metadata: special.metadata) {
                case .made:
                    report.specialFiles += 1
                    progress?.add(entries: 1, bytes: 0)
                case .skipped:
                    report.skipped += 1
                    progress?.add(entries: 1, bytes: 0)
                case .unsupported:
                    // Counted in the destination's shortfalls; done as far as progress goes.
                    progress?.add(entries: 1, bytes: 0)
                }
            } catch {
                // Unsafe: the file's path, from the arena, to `record`. Safe: the same NUL-terminated string.
                try unsafe Self.record(context, error, path: arena.cString(special.path), tag: special.tag)
            }
        }
    }

    // MARK: Symbolic links

    private mutating func linkPass(_ arena: SharedArena, width: Int, progress: ExtractionProgress.Slot?) async throws(DiskError) {
        let links = links, deferred = deferred, destination = destination
        let context = context
        // Nothing to make: return before the counters and the closure allocate.
        if links.count == 0 { return }
        let counter = RelaxedCounter(), skipped = RelaxedCounter()
        try await inLanes(links.count, width: width, itemsPerWorker: 4) { index throws(DiskError) in
            let link = links[index]
            // Replaced by a later entry at the same item.
            if link.struck { return }
            let blob = link.deferred >= 0 && !deferred[link.deferred].extendedAttributes.isEmpty ? arena.span(deferred[link.deferred].extendedAttributes) : nil
            do throws(DiskError) {
                // Unsafe: the link's path, from the arena, into the error. Safe: `storePath`'s NUL-terminated copy.
                guard link.target >= 0 else { throw .invalidMetadata("a symbolic link reserved without a target: \(unsafe PathRef(cString: arena.cString(link.path)).string)") }
                // Unsafe: two C strings from the arena to `makeSymbolicLink`. Safe: `link.path` is the offset
                // `storePath` returned (`link.count` bytes and a NUL) and `link.target` where `symbolicLink` appended
                // the target and a NUL: both in the arena, which outlives the pass.
                switch try unsafe destination.makeSymbolicLink(arena.cString(link.path), count: link.count, target: arena.cString(link.target), metadata: link.metadata, attributes: blob) {
                case .made:
                    counter.add()
                    progress?.add(entries: 1, bytes: 0)
                case .skipped:
                    skipped.add()
                    progress?.add(entries: 1, bytes: 0)
                case .unsupported:
                    // Counted in the destination's shortfalls; done as far as progress goes.
                    progress?.add(entries: 1, bytes: 0)
                }
            } catch {
                // Unsafe: the link's path, from the arena, to `record`. Safe: the same NUL-terminated string.
                try unsafe Self.record(context, error, path: arena.cString(link.path), tag: link.tag)
            }
        }
        report.symbolicLinks += counter.value
        report.skipped += skipped.value
    }

    // MARK: Deferred files

    /// Files that waited for the writers: extended attributes and ACLs, then mode, times, owner, and flags in one call.
    /// Attachments given by path come after the rest (one may name a file another record finishes).
    ///
    /// Only what a file's writer couldn't set (``WriterCore/finish(_:metadata:mode:compressed:deferred:attributes:)``, with no
    /// file opened again): attributes unknown when the file was planned, a resource fork or more than 64 KB of them, an
    /// ACL, a large file's, and a hard-linked file's locking flags. A file whose attributes can't be set is finished as
    /// its writer finishes one: it stays, with its mode, times, and flags, and the entry's failure is recorded once.
    private func deferredPass(_ arena: SharedArena, width: Int) async throws(DiskError) {
        // Indices, not filtered copies: `filter` on these records runs unspecialized and boxes every element (about
        // four mallocs a file for the two passes).
        var full: [Int] = []
        var attachmentsOnly: [Int] = []
        // What's at the path of a file not made isn't the extraction's.
        let notMade = context.notMade.withLock { $0.isEmpty ? nil : Set($0) }
        for index in 0..<deferred.count where deferred[index].kind == .file && !deferred[index].struck {
            if let notMade, notMade.contains(deferred[index].attachmentsOnly ? deferred[index].file : deferred[index].path) { continue }
            if deferred[index].attachmentsOnly {
                attachmentsOnly.append(index)
            } else {
                full.append(index)
            }
        }
        try await deferredPass(full, arena, width: width)
        try await deferredPass(attachmentsOnly, arena, width: width)
    }

    /// The deferred records at `indices`, in parallel.
    private func deferredPass(_ indices: [Int], _ arena: SharedArena, width: Int) async throws(DiskError) {
        guard !indices.isEmpty else { return }
        let destination = destination
        let context = context
        let deferred = deferred
        // The names each file may have: itself and the hard links planned to it. One with more isn't the file the
        // extraction made (another name for someone else's file, put at its path since).
        var linksTo: [Int: Int] = [:]
        for link in hardLinks where !link.struck && !link.isFileCopy {
            linksTo[link.target, default: 0] += 1
        }
        var names: [Int] = []
        names.reserveCapacity(indices.count)
        for index in indices {
            let entry = deferred[index]
            let file = entry.attachmentsOnly ? (entry.file >= 0 ? linkTarget(entry.file) : -1) : entry.path
            names.append(1 + (file >= 0 ? linksTo[file] ?? 0 : 0))
        }
        let allowedNames = names
        try await inLanes(indices.count, width: width, itemsPerWorker: 4) { index throws(DiskError) in
            let entry = deferred[indices[index]]
            // Unsafe: a C string from the arena, kept for this item. Safe: `entry.path` is the offset `storePath`
            // returned for the file's path: NUL-terminated, in the arena, which outlives the pass. Every `PathRef` of
            // it below is read before this closure returns.
            let path = unsafe arena.cString(entry.path)
            do throws(DiskError) {
                // Unsafe: `path` to `openForMetadata`. Safe: NUL-terminated (above); read only during the call.
                let (descriptor, lentRead) = try unsafe Self.openForMetadata(destination, path, attachmentsOnly: entry.attachmentsOnly)
                // A file the writers skipped or that failed isn't there: nothing to finish.
                guard descriptor >= 0 else { return }
                defer { Sys.close(descriptor) }
                var info = stat()
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read at once, into the error.
                guard Sys.fstat(descriptor, &info) == 0 else { throw .system("stat", path: unsafe PathRef(cString: path), code: errno) }
                // What the extraction made, and no other names than planned (another user who can write the directory
                // can unlink it and link one of the user's files there instead: `O_NOFOLLOW_ANY` doesn't stop that).
                var made = true
                var replaced = false
                if entry.identity >= 0 {
                    if let identity = context.identities[entry.identity] {
                        replaced = identity.device != info.st_dev || identity.inode != info.st_ino
                    } else {
                        // Its writer didn't make it (skipped: something kept there; or failed): not the extraction's.
                        made = false
                    }
                }
                // A folder's link count is its subfolders' (APFS: its items'), and it has no other names: one given attachments by
                // path is itself. One where a file was planned isn't.
                let isDirectory = info.st_mode & S_IFMT == S_IFDIR
                replaced = replaced || (isDirectory ? !entry.attachmentsOnly || entry.file >= 0 : info.st_mode & S_IFMT != S_IFREG || Int(info.st_nlink) > allowedNames[index])
                guard made, !replaced else {
                    if let lentRead { Self.restoreMode(descriptor, lentRead) }
                    // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read at once, into the error.
                    if replaced { throw .refused("\(unsafe PathRef(cString: path).string) was replaced after it was written: its metadata not applied") }
                    return
                }
                // Attachments by path to a file already finished (made read-only, or locked by its flags, as `ditto`'s
                // `._NAME` after `NAME` finds it): owner-write and the user's locks lent for the calls, then restored.
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read only during the calls.
                var lent = entry.attachmentsOnly ? try unsafe Self.lendWriting(descriptor, info, lentRead: lentRead, path: PathRef(cString: path)) : nil
                // A resource fork set on a compressed file decompresses it (the kernel's doing): counted as it ends up.
                let compressedBefore = info.st_flags & UInt32(UF_COMPRESSED) != 0
                let setsFork = (compressedBefore || entry.attachmentsOnly) && !entry.extendedAttributes.isEmpty
                    && EntryAttributes.setsResourceFork(arena.span(entry.extendedAttributes))
                let forkDecompresses = compressedBefore && setsFork
                let wasInline = forkDecompresses && Self.isInline(descriptor)
                // Its stored bytes as the writer counted them, for the progress if the kernel decompresses it: two
                // calls, for such a file only.
                let storedBefore = forkDecompresses && context.options.progress != nil ? Self.storedByteCount(descriptor, inline: wasInline) : 0
                // What couldn't be set: thrown once the file is finished without it.
                var failure: DiskError?
                do throws(DiskError) {
                    if !entry.extendedAttributes.isEmpty {
                        // Unsafe: `path` as a `PathRef`, to `applyExtendedAttributes`. Safe: as above; read while it runs.
                        // A fork among them for a file whose source wrote its own is passed over, counted as a duplicate:
                        // the two would overwrite each other's bytes in place.
                        let skippedFork = try unsafe EntryAttributes.applyExtendedAttributes(
                            descriptor, arena.span(entry.extendedAttributes), path: PathRef(cString: path),
                            skippingQuarantine: destination.options.quarantine != nil, skippingResourceFork: entry.forked, destination: destination
                        )
                        if skippedFork { context.counters.duplicateResourceForks.add(1, ordering: .relaxed) }
                    }
                    if !entry.accessControlList.isEmpty {
                        #if canImport(Darwin)
                        // Unsafe: `path` as a `PathRef`, to `applyAccessControlList`. Safe: as above; read while it runs.
                        try unsafe EntryAttributes.applyAccessControlList(descriptor, arena.span(entry.accessControlList), path: PathRef(cString: path))
                        #else
                        destination.countShortfall(.withoutAccessControlList) // No extended ACLs on Linux.
                        #endif
                    }
                } catch {
                    failure = error
                }
                var compressed = compressedBefore
                if forkDecompresses {
                    var after = stat()
                    if Sys.fstat(descriptor, &after) == 0 { compressed = after.st_flags & UInt32(UF_COMPRESSED) != 0 }
                    if !compressed {
                        context.counters.decompressed(inline: wasInline)
                        // Stored at its size now (a compressed file's `st_size` is its own).
                        context.options.progress?.slot(0).addStored(Int(info.st_size) - storedBefore)
                        // The flags put back mustn't claim a compression the file no longer has.
                        if let flags = lent?.flags { lent?.flags = flags & ~UInt32(UF_COMPRESSED) }
                    }
                }
                if entry.attachmentsOnly, setsFork, !isDirectory, let modification = entry.metadata.times.modification {
                    // Writing the fork changed the file's modification time: its own put back. (The one planned, not the one found:
                    // its other names' attachments may be going on beside these.)
                    var times = AttributeList(times: EntryTimes(modification: modification), owner: nil, mode: nil, flags: nil)
                    if times.apply(descriptor) != 0 {
                        let code = errno
                        if let lent { _ = Self.restoreWriting(descriptor, lent) }
                        // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read at once, into the error.
                        throw failure ?? .system("setattrlist", path: unsafe PathRef(cString: path), code: code)
                    }
                }
                if let lent, !Self.restoreWriting(descriptor, lent) {
                    // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read at once, into the error.
                    throw failure ?? .system("setattrlist", path: unsafe PathRef(cString: path), code: errno)
                }
                // An entry finished by its writer, given attachments afterwards: nothing more.
                if entry.attachmentsOnly {
                    if let failure { throw failure }
                    return
                }
                // The writer set `UF_COMPRESSED` if it compressed the file.
                let final = destination.finalMode(entry.metadata.mode, default: 0o644)
                // The mode always: the file was made owner-writable.
                var attributes = destination.attributes(entry.metadata, mode: final, created: ~final, compressed: compressed)
                do throws(DiskError) {
                    // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated, in the arena; read only during the call.
                    try destination.apply(&attributes, descriptor, path: unsafe PathRef(cString: path))
                } catch {
                    throw failure ?? error
                }
                if let failure { throw failure }
            } catch {
                // Unsafe: `path` to `record`. Safe: the same NUL-terminated string; `record` reads it at once.
                try unsafe Self.record(context, error, path: path, tag: entry.tag)
            }
        }
    }

    /// What ``lendWriting(_:_:lentRead:path:)`` changed: the mode and flags to put back.
    struct LentWriting {
        var mode: mode_t?
        var flags: UInt32?
    }

    /// Opens a file the deferred pass finishes, by path, never through a link: read-only; write-only if its mode
    /// denies its owner read (an archive's 0o200: attachments by path come after its writer finished it); or, if it
    /// denies both (0o000), read-only after lending its owner read by path (`fchmodat`, no link followed), the mode
    /// it had returned to be restored.
    ///
    /// Without waiting: a FIFO put at the path since would hold the extraction until someone wrote to it.
    ///
    /// - Returns: -1 if nothing is there (or, for attachments by path, a symbolic link is): passed over.
    private static func openForMetadata(_ destination: Destination, _ path: UnsafePointer<CChar>, attachmentsOnly: Bool) throws(DiskError) -> (descriptor: Int32, lentRead: mode_t?) {
        // The caller's contract: `path` NUL-terminated, valid for the call.
        let flags = O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC | destination.openBeneath
        // Unsafe (the calls below): `path` to `openat`, `fstatat`, and `fchmodat`, and as a `PathRef`. Safe: as above;
        // read only during each call.
        var descriptor = unsafe Sys.openat(destination.root, path, O_RDONLY | flags)
        if descriptor < 0, errno == EACCES { descriptor = unsafe Sys.openat(destination.root, path, O_WRONLY | flags) }
        var lentRead: mode_t?
        if descriptor < 0, errno == EACCES {
            var info = stat()
            let at = AT_SYMLINK_NOFOLLOW_ANY | destination.atBeneath
            if unsafe Sys.fstatat(destination.root, path, &info, at) == 0, info.st_mode & S_IFMT == S_IFREG,
               unsafe Sys.fchmodat(destination.root, path, (info.st_mode & 0o7777) | S_IRUSR, at) == 0 {
                Sys.countOther()
                lentRead = info.st_mode & 0o7777
                descriptor = unsafe Sys.openat(destination.root, path, O_RDONLY | flags)
                if descriptor < 0 {
                    let code = errno
                    _ = unsafe Sys.fchmodat(destination.root, path, info.st_mode & 0o7777, at)
                    errno = code
                }
            }
        }
        guard descriptor >= 0 else {
            // (A symbolic link given attachments by path, which can't be opened without following it: passed over.)
            if errno == ENOENT || (attachmentsOnly && errno == ELOOP) { return (-1, nil) }
            throw .system("open", path: unsafe PathRef(cString: path), code: errno)
        }
        return (descriptor, lentRead)
    }

    /// Puts back the mode ``openForMetadata(_:_:attachmentsOnly:)`` lent read with.
    private static func restoreMode(_ descriptor: Int32, _ mode: mode_t) {
        var attributes = AttributeList(times: EntryTimes(), owner: nil, mode: mode, flags: nil)
        _ = attributes.apply(descriptor)
    }

    /// Whether an APFS-compressed file keeps its data inline (in `com.apple.decmpfs`; odd types), not in its fork.
    private static func isInline(_ descriptor: Int32) -> Bool {
        var header = InlineArray<16, UInt8>(repeating: 0)
        var span = header.mutableSpan
        let read = span.withUnsafeMutableBytes { buffer in
            // Unsafe: the attribute's name and the header's 16 bytes to `fgetxattr` (a compressed file shows its
            // `decmpfs` only when asked). Safe: a constant's C string, and a buffer of the size given, valid inside the
            // closure.
            unsafe Sys.fgetxattr(descriptor, Decmpfs.attribute, buffer.baseAddress, buffer.count, 0, XATTR_SHOWCOMPRESSION)
        }
        if read >= 8 { return header[4] & 1 == 1 }
        // An inline file's value is the header and its data. The kernel answers from the header it caches, but without
        // one the file system refuses a buffer smaller than the value (`ERANGE`, about once in 300 runs of
        // `DecmpfsTests.aResourceForkDecompressesAndIsCountedSo`, which then counted the inline file as forked): read
        // it whole. Rare, so an array.
        guard read < 0, errno == ERANGE else { return false }
        // Unsafe: the name to `fgetxattr` for the value's size (no buffer). Safe: a constant's C string.
        let size = unsafe Sys.fgetxattr(descriptor, Decmpfs.attribute, nil, 0, 0, XATTR_SHOWCOMPRESSION)
        guard size >= 8 else { return false }
        var value = [UInt8](repeating: 0, count: size)
        let whole = value.withUnsafeMutableBytes { buffer in
            // Unsafe: the name and the array's `size` bytes to `fgetxattr`. Safe: a constant's C string, and a buffer
            // of the size given, valid inside the closure.
            unsafe Sys.fgetxattr(descriptor, Decmpfs.attribute, buffer.baseAddress, buffer.count, 0, XATTR_SHOWCOMPRESSION)
        }
        return whole >= 8 && value[4] & 1 == 1
    }

    /// A compressed file's stored bytes, as ``ExtractionProgress/storedBytes`` counts them: its `decmpfs` attribute,
    /// and its resource fork unless the data is `inline`.
    private static func storedByteCount(_ descriptor: Int32, inline: Bool) -> Int {
        // Unsafe (both): the attributes' names to `fgetxattr` for their sizes (no buffer; a compressed file shows them
        // only when asked). Safe: constants' C strings, valid for the calls.
        let attribute = unsafe Sys.fgetxattr(descriptor, Decmpfs.attribute, nil, 0, 0, XATTR_SHOWCOMPRESSION)
        let fork = inline ? 0 : unsafe Sys.fgetxattr(descriptor, Decmpfs.resourceFork, nil, 0, 0, XATTR_SHOWCOMPRESSION)
        return max(0, attribute) + max(0, fork)
    }

    /// Makes an open file owner-writable and lifts `UF_IMMUTABLE` and `UF_APPEND`, if it needs that (`info` is its
    /// `fstat`; `lentRead`, the mode it had before ``openForMetadata(_:_:attachmentsOnly:)`` lent it read): what to
    /// restore, or `nil` if nothing changed.
    private static func lendWriting(_ descriptor: Int32, _ info: stat, lentRead: mode_t?, path: PathRef) throws(DiskError) -> LentWriting? {
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        var lent = LentWriting(mode: lentRead, flags: nil)
        if info.st_flags & locks != 0 {
            guard Sys.fchflags(descriptor, info.st_flags & ~locks) == 0 else {
                let code = errno
                if let lentRead { restoreMode(descriptor, lentRead) }
                throw .system("chflags", path: path, code: code)
            }
            lent.flags = info.st_flags
        }
        if info.st_mode & 0o200 == 0 {
            var attributes = AttributeList(times: EntryTimes(), owner: nil, mode: (info.st_mode | 0o200) & 0o7777, flags: nil)
            guard attributes.apply(descriptor) == 0 else {
                let code = errno
                if let lentRead { restoreMode(descriptor, lentRead) }
                if let restore = lent.flags { _ = Sys.fchflags(descriptor, restore) }
                throw .system("setattrlist", path: path, code: code)
            }
            lent.mode = lent.mode ?? info.st_mode & 0o7777
        }
        return lent.mode == nil && lent.flags == nil ? nil : lent
    }

    /// Puts back what ``lendWriting(_:path:)`` changed: the mode, then the flags (which may lock it).
    private static func restoreWriting(_ descriptor: Int32, _ lent: LentWriting) -> Bool {
        var restored = true
        if let mode = lent.mode {
            var attributes = AttributeList(times: EntryTimes(), owner: nil, mode: mode, flags: nil)
            restored = attributes.apply(descriptor) == 0
        }
        if let flags = lent.flags { restored = Sys.fchflags(descriptor, flags) == 0 && restored }
        return restored
    }

    // MARK: Directories

    /// Directories' quarantine, attachments, mode, times, owner, and flags, in parallel: those that end closed to their owner after
    /// everything in them, which couldn't be opened then.
    private func directoryPass(_ arena: SharedArena, width: Int) async throws(DiskError) {
        guard fixes.count > 0 else { return }
        // Indices sorted, not the records: filtering and sorting these records runs unspecialized and boxes them (about
        // 17 mallocs a directory).
        let fixes = fixes
        let context = context
        let deferred = deferred, destination = destination
        // Those that leave the way open first, in any order and together: nearly every one. The others deepest first, a level at a time,
        // each after everything beneath it. (A level at a time for all of them started workers for each: a third of an SDK's
        // allocations.)
        var order: [Int] = []
        order.reserveCapacity(fixes.count)
        for index in 0..<fixes.count where !fixes[index].struck && Self.leavesTheWayOpen(fixes[index], deferred, destination) {
            order.append(index)
        }
        let open = order.count
        for index in 0..<fixes.count where !fixes[index].struck && !Self.leavesTheWayOpen(fixes[index], deferred, destination) {
            order.append(index)
        }
        if order.count - open > 1 { order[open...].sort { fixes[$0].depth > fixes[$1].depth } }
        let deepestFirst = order
        var start = 0
        while start < deepestFirst.count {
            var end = start < open ? open : start
            while start >= open, end < deepestFirst.count, fixes[deepestFirst[end]].depth == fixes[deepestFirst[start]].depth {
                end += 1
            }
            // Deep trees have many levels of a few directories: those run here, without tasks.
            let level = start
            try await inLanes(end - start, width: width, itemsPerWorker: 4) { index throws(DiskError) in
                let fix = fixes[deepestFirst[level + index]]
                // Unsafe: a C string from the arena, kept for this item. Safe: `fix.path` is the offset `storePath`
                // returned for the directory's path: `fix.count` bytes and a NUL, in the arena, which outlives the
                // pass.
                let path = unsafe arena.cString(fix.path)
                do throws(DiskError) {
                    // Unsafe: `path` to `fixDirectory`. Safe: NUL-terminated, `fix.count` bytes before the NUL (above),
                    // valid for the call.
                    try unsafe Self.fixDirectory(destination, fix, path: path, attachments: fix.deferred >= 0 ? deferred[fix.deferred] : nil, arena)
                } catch {
                    // Unsafe: `path` to `record`. Safe: the same NUL-terminated string; `record` reads it at once.
                    try unsafe Self.record(context, error, path: path, tag: fix.tag)
                }
            }
            start = end
        }
    }

    /// Whether finishing a directory changes nothing for the directories in it: they can still be reached through it, and finishing them
    /// afterwards leaves its times as they are. Not one whose mode or ACL may close it to its owner, nor any where an item's
    /// attributes are a file beside it (`._NAME`, on a volume without them), which changes its folder.
    private static func leavesTheWayOpen(_ fix: DirectoryFix, _ deferred: [DeferredEntry], _ destination: Destination) -> Bool {
        guard destination.hasNativeExtendedAttributes, fix.restoresMode == nil else { return false }
        if fix.quarantineOnly { return true }
        if fix.deferred >= 0, !deferred[fix.deferred].accessControlList.isEmpty { return false }
        return destination.finalMode(fix.metadata.mode, default: 0o755) & 0o100 != 0
    }

    /// Puts back the mode of a directory that was there before the extraction (open as `descriptor`, or at `path`).
    static func restoreLentMode(_ destination: Destination, _ descriptor: Int32, path: UnsafePointer<CChar>, mode: mode_t) throws(DiskError) {
        // The caller's contract: `path` NUL-terminated, valid for the call.
        // Unsafe: `path` for messages and to `openat`. Safe: as above; read only during each call.
        let name = unsafe PathRef(cString: path)
        var directory = descriptor
        if directory < 0 {
            directory = unsafe Sys.openat(destination.root, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | destination.openBeneath)
            guard directory >= 0 else { throw .system("open", path: name, code: errno) }
        }
        defer { if descriptor < 0 { Sys.close(directory) } }
        var attributes = AttributeList(times: EntryTimes(), owner: nil, mode: mode, flags: nil)
        try destination.apply(&attributes, directory, path: name)
    }

    /// After a failure that kept the directory pass from running: directories that were there get their own modes back
    /// all the same (deepest first; errors ignored: the extraction's failure is what's reported).
    func restoreLentDirectories() {
        guard fixes.count > 0 else { return }
        var lent: [Int] = []
        for index in 0..<fixes.count where fixes[index].restoresMode != nil && !fixes[index].struck {
            lent.append(index)
        }
        let fixes = fixes
        lent.sort { fixes[$0].depth > fixes[$1].depth }
        arena.withUnsafeBytes { bytes in
            for index in lent {
                // Unsafe: the directory's path, a C string in the arena. Safe: `storePath`'s NUL-terminated copy, in
                // the array's buffer, valid inside this closure.
                let path = unsafe bytes.baseAddress!.advanced(by: fixes[index].path).assumingMemoryBound(to: CChar.self)
                // Unsafe: `path` to `restoreLentMode`. Safe: as above.
                try? unsafe Self.restoreLentMode(destination, fixes[index].descriptor, path: path, mode: fixes[index].restoresMode!)
            }
        }
    }

    private static func fixDirectory(
        _ destination: Destination, _ fix: DirectoryFix, path: UnsafePointer<CChar>, attachments: DeferredEntry?, _ arena: SharedArena
    ) throws(DiskError) {
        let isRoot = fix.count == 0
        if let mode = fix.restoresMode {
            // A directory that was there (the user's), lent its owner's permissions: its own mode back, nothing else.
            // Unsafe: `path` to `restoreLentMode`. Safe: NUL-terminated in the arena, valid for the call.
            try unsafe Self.restoreLentMode(destination, fix.descriptor, path: path, mode: mode)
            return
        }
        let final = destination.finalMode(fix.metadata.mode, default: 0o755)
        // What it has now, as far as it's known: `~final` (never equal) makes the mode be set.
        let created = fix.setsMode ? ~final : destination.createdMode(final | 0o700)
        let quarantine = isRoot && !destination.options.quarantinesDestination ? nil : destination.options.quarantine
        // A parent the archive didn't list gets the quarantine and nothing else (its mode is what `mkdir` gave it).
        let quarantines = quarantine != nil && !fix.quarantined
        if fix.quarantineOnly, !quarantines { return }
        // Every directory from the destination's descriptor, never by an absolute path: the destination may have been
        // renamed since it was opened (another directory at its old path then got the quarantine, and the extraction
        // failed `ENOENT`).
        // Unsafe: `path` for messages. Safe: NUL-terminated in the arena, which outlives the pass.
        let name = unsafe PathRef(cString: path)
        let attached = attachments.map { !$0.extendedAttributes.isEmpty || !$0.accessControlList.isEmpty } ?? false
        if fix.descriptor < 0, !isRoot, !quarantines, !attached, fix.count + 2 <= 1_024 {
            // Only the attributes: by name (one `setattrlistat`, beneath the destination and following no link, as the
            // `openat` below would), not open, set, close. Several calls (a quarantine, attachments) share a
            // descriptor, so all of them land on one directory. The name ends in `/`, which only a directory
            // resolves: a file hard-linked in its place (one outside the destination, say) fails `ENOTDIR` and a
            // symbolic link `ELOOP`, as `openat` with `O_DIRECTORY | O_NOFOLLOW_ANY` does (without it, `setattrlistat`
            // takes any item there but a link: a probe set an outside file's mode through a hard link).
            var attributes = destination.attributes(fix.metadata, mode: final, created: created, compressed: false)
            // On the stack: at most 1,024 bytes (checked above), `withTemporaryAllocation`'s limit. The path's bytes, a
            // `/`, and a NUL: checked appends into exactly that room.
            try withTemporaryAllocation(byteCount: fix.count + 2, alignment: 1) { (string: inout OutputRawSpan) throws(DiskError) in
                // Unsafe: the path's bytes as a span. Safe: `path` has `fix.count` bytes before its NUL (the arena's copy).
                string.append(copying: unsafe RawSpan(_unsafeStart: path, byteCount: fix.count))
                string.append(0x2F, as: UInt8.self)
                string.append(0, as: UInt8.self)
                try string.bytes.withUnsafeBytes { bytes throws(DiskError) in
                    // Unsafe: the copy as a C string to `apply`. Safe: NUL-terminated just above, read only during the call.
                    try unsafe destination.apply(&attributes, named: bytes.baseAddress!.assumingMemoryBound(to: CChar.self), path: name)
                }
            }
            return
        }
        var descriptor = fix.descriptor
        if descriptor < 0 {
            // Unsafe: C strings passed to `openat`. Safe: a literal, or `path` (NUL-terminated in the arena), valid
            // for the call.
            descriptor = isRoot
                ? unsafe Sys.openat(destination.root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                : unsafe Sys.openat(destination.root, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | destination.openBeneath)
            guard descriptor >= 0 else { throw .system("open", path: name, code: errno) }
        }
        defer { if fix.descriptor < 0 { Sys.close(descriptor) } }
        if let quarantine, !fix.quarantined, let code = quarantine.apply(descriptor) { try destination.quarantineFailed(code, path: name) }
        if fix.quarantineOnly { return }
        if let attachments {
            if !attachments.extendedAttributes.isEmpty {
                try EntryAttributes.applyExtendedAttributes(descriptor, arena.span(attachments.extendedAttributes), path: name, skippingQuarantine: quarantine != nil, destination: destination)
            }
            if !attachments.accessControlList.isEmpty {
                #if canImport(Darwin)
                try EntryAttributes.applyAccessControlList(descriptor, arena.span(attachments.accessControlList), path: name)
                #else
                destination.countShortfall(.withoutAccessControlList) // No extended ACLs on Linux.
                #endif
            }
        }
        var attributes = destination.attributes(fix.metadata, mode: final, created: created, compressed: false)
        try destination.apply(&attributes, descriptor, path: name)
    }
}
