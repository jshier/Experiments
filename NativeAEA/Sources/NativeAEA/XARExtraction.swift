import Bytes
public import BytesAsync
import BytesCrypto
public import Disk

/// Settings for ``XARArchive/extract(into:options:)``.
public struct XARExtractionOptions: Sendable {
    /// Creates options with the defaults below, for a machine with `resources` (this one, unless said).
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = ExtractionSettings(resources: resources)
    }

    /// The machine that large members are shared out on: one that would leave cores idle is decoded by several tasks.
    public var resources: SystemResources
    /// The most tasks decoding one large member, or `nil` for as many as ``resources`` has cores to spare.
    public var decoders: Int?
    /// Disk's settings: the writers (each decodes its files' data), the file-system width, stopping at the first failure
    /// (on by default) or recording failures and going on, duplicates, progress, and timings.
    public var disk: ExtractionSettings
    /// What to do when an item already exists at an entry's path (fail, replace, skip).
    public var existingItems = ExistingItemPolicy.fail
    /// Restore owners and groups (as root).
    public var restoresOwnership = false
    /// Keep setuid, setgid, and sticky bits (as bsdtar does with `-p`).
    public var keepsSpecialBits = false
    /// Apply the archive's modification and access times.
    public var restoresTimestamps = true
    /// The most bytes of extended attributes (decoded) one member may have; past it, the member fails.
    public var maximumMetadataByteCount = 256 << 20
    /// The members to extract, by ``XAREntry/index`` (the TOC's order; `nil`: every member). Others aren't checked
    /// (their claims, names, and attributes' limits fail nothing), planned, announced, or counted. A `source` is the
    /// original of a selected hard link: written under a hidden name (its data, resource fork, and extended attributes)
    /// for the link, and gone afterwards. Folders above a selected member are made with default metadata.
    public var subset: EntrySubset?
    /// Called with the size of a member's data when several tasks are about to decode it (for tests).
    package var onSplit: (@Sendable (Int) -> Void)?
}

/// What an extraction did: every failure, in the TOC's order, and Disk's report.
public typealias XARSummary = ExtractionSummary<XARFailure, XARError>

public extension XARArchive {
    /// Extracts every member into `destination`, a directory the caller opened (a staging directory an app publishes),
    /// on a duplicate of its descriptor with this format's policies. Everything extracted gets the destination's
    /// quarantine.
    ///
    /// Folders are made as planned; files are written in parallel, each by a writer that decodes its data (and its
    /// `com.apple.ResourceFork` attribute, as the resource fork); other extended attributes, BSD flags, modes, and
    /// times as the TOC gives them; symbolic links, FIFOs, devices (as root), and hard links last. Modes are the
    /// TOC's, less setuid, setgid, and sticky bits unless ``XARExtractionOptions/keepsSpecialBits``.
    ///
    /// - Throws: The first failure, with ``XARExtractionOptions/disk``'s `stopsOnFirstFailure` (files extracted before
    ///   it stay; a file that failed is removed); ``XARError/cancelled`` if the task is cancelled; ``XARError/disk(_:)``
    ///   if the destination can't be used.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: XARExtractionOptions = .init()) async throws(XARError) -> XARSummary {
        let target = try rethrowing(as: { XARError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await XARExtractor.extract(self, into: target, options: options)
    }

    /// Extracts every member beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine.
    @concurrent @discardableResult
    func extract(to path: FilePath, options: XARExtractionOptions = .init()) async throws(XARError) -> XARSummary {
        let target = try rethrowing(as: { XARError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await XARExtractor.extract(self, into: target, options: options)
    }

    /// This format's policies for a destination, with `quarantine` on everything extracted.
    internal static func destinationOptions(_ options: XARExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        destination.permissions = .exact
        destination.keepsSpecialBits = options.keepsSpecialBits
        destination.restoresOwnership = options.restoresOwnership
        destination.allowsDevices = true
        destination.quarantine = quarantine
        return destination
    }
}

/// Where Disk's writers get files' bytes: each writer decodes its files with its own ``XARMemberReader``, the
/// `com.apple.ResourceFork` attribute to the resource fork and the data to the contents, each piece written as it's
/// decoded. A checksum that doesn't match fails the file, which Disk then removes.
struct XARContentSource: ContentSource {
    typealias Failure = XARError

    struct Contents: Sendable {
        let record: Int32
        /// The `com.apple.ResourceFork` attribute, if any.
        let resourceFork: Int32
    }

    let archive: XARArchive
    let readers: WriterLocal<XARMemberReader>
    /// What's left to decode, if there's a large member.
    let lanes: XARLanes?

    init(archive: XARArchive, writers: Int, readsWhole: Bool, lanes: XARLanes?) {
        self.archive = archive
        self.lanes = lanes
        readers = WriterLocal(writers: writers) { XARMemberReader(readsWhole: readsWhole) }
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<XARError>) {
        let slot = readers.slot(writer: output.writerIndex)
        let catalog = archive.catalog
        // Pieces decoded synchronously, each written before the next is decoded (the writer's buffer then holds one).
        do throws(XARError) {
            if contents.resourceFork >= 0 {
                try await decode(catalog.attributes[Int(contents.resourceFork)].data, with: &slot.value, to: &output, resourceFork: true)
            }
            if let data = catalog.records[Int(contents.record)].data {
                try await decode(data, with: &slot.value, to: &output, resourceFork: false)
            }
        } catch {
            if case let .disk(error) = error { throw .disk(error) }
            throw .source(error.named(catalog.path(of: Int(contents.record))))
        }
    }

    /// `data`'s pieces written as they're decoded: each piece is copied into the writer before the next is decoded.
    nonisolated(nonsending) func decode(
        _ data: XARDataRef, with reader: inout XARMemberReader, to output: inout FileOutput, resourceFork: Bool
    ) async throws(XARError) {
        if let lanes, try await lanes.decode(data, in: archive, with: &reader, into: .oneFile, { bytes throws(XARError) in
            try await Self.write(bytes, to: &output, resourceFork: resourceFork)
        }) { return }
        // Writing is async and decoding isn't: decoded a step at a time, each piece written before the next step.
        var stepper = XARStepper(data: data)
        // Unsafe: a piece in the reader's buffer or the mapping. Safe: read below, before the next step reuses the buffer.
        while let piece = try unsafe stepper.next(with: &reader, in: archive) {
            // Unsafe: the piece's bytes, in the reader's buffer or the mapping, valid until the next step.
            try await Self.write(unsafe RawSpan(_unsafeBytes: piece), to: &output, resourceFork: resourceFork)
        }
    }

    private nonisolated(nonsending) static func write(_ bytes: RawSpan, to output: inout FileOutput, resourceFork: Bool) async throws(XARError) {
        try await rethrowingAsync(as: { XARError.disk($0) }) { () async throws(DiskError) in
            if resourceFork { try await output.writeResourceFork(bytes) } else { try await output.write(bytes) }
        }
    }

    func release(_: Contents) {}
}

/// A member's data decoded a piece at a time, so each piece can be written (asynchronously) before the next is
/// decoded: the same checks as ``XARMemberReader/decode(_:in:_:)``.
struct XARStepper {
    let data: XARDataRef
    private var started = false
    private var finished = false
    private var consumed = 0
    private var produced = 0
    private var compressed = false
    private var extracted: HashAlgorithm.Hasher?

    init(data: XARDataRef) {
        self.data = data
    }

    /// Checks the checksum of data's stored bytes, `range` of the archive, if it has one.
    static func checkStored(_ data: XARDataRef, _ range: Range<Int>, in archive: XARArchive, readsWhole: Bool) throws(XARError) {
        guard let kind = data.archived.kind else { return }
        let catalog = archive.catalog
        var digest = HashAlgorithm.Hasher(kind)
        archive.file.forEachPiece(in: range, readsWhole: readsWhole) { digest.update($0) }
        guard digest.finalize(matching: catalog.text(data.archived.digest)) else { throw .checksumMismatch("", .archived) }
    }

    /// The next piece (in the reader's buffer, or the mapping), or `nil` once the data ends and checks out.
    mutating func next(with reader: inout XARMemberReader, in archive: XARArchive) throws(XARError) -> UnsafeRawBufferPointer? {
        let catalog = archive.catalog
        let heap = archive.file.bytes.extracting(archive.heapStart...)
        guard XARCatalog.isWithinHeap(data, heapSize: heap.byteCount) else { throw .truncated("") }
        let input = heap.extracting(data.offset..<(data.offset + data.length))
        let start = archive.heapStart + data.offset, end = start + data.length
        if !started {
            started = true
            try Self.checkStored(data, start..<end, in: archive, readsWhole: reader.readAhead.readsWhole)
            extracted = data.extracted.kind.map { HashAlgorithm.Hasher($0) }
            if let (format, skip) = try XARMemberReader.format(data, input, in: catalog) {
                compressed = true
                consumed = skip
                try rethrowing(as: { XARError.decoding($0, "") }) { () throws(BytesError) in try reader.decompressor.reset(for: format) }
            } else {
                guard data.length == data.size else { throw .sizeMismatch("") }
            }
        }
        while !finished {
            reader.readAhead.advance(archive.file, from: start + consumed, to: end)
            if !compressed {
                guard consumed < input.byteCount else {
                    finished = true
                    break
                }
                let piece = input.extracting(consumed..<min(input.byteCount, consumed + XARMemberReader.pieceSize))
                consumed += piece.byteCount
                produced += piece.byteCount
                extracted?.update(piece)
                // Unsafe: the piece's address in the mapping. Safe: the mapping lives as long as the archive.
                return piece.withUnsafeBytes { unsafe $0 }
            }
            // Unsafe: the reader's buffer. Safe: it outlives this step; only spans below use it.
            let buffer = unsafe reader.buffer
            let count: Int, progress: TransformProgress
            do throws(BytesError) {
                // Unsafe: writes the buffer. Safe: this reader's alone; the piece is read after.
                (count, progress) = try unsafe buffer.withOutputRawSpan { output throws(BytesError) in
                    try reader.decompressor.transform(input.extracting(consumed...), into: &output, flush: .finish)
                }
            } catch {
                throw .decoding(error, "")
            }
            consumed += progress.consumed
            switch progress.status {
            case .finished: finished = true
            case .needsOutput: break
            case .needsInput: throw .decoding(.insufficientData, "")
            }
            if count > 0 {
                produced += count
                guard produced <= data.size else { throw .sizeMismatch("") }
                // Unsafe: the bytes just decoded. Safe: `count` bytes initialized, read before the next step.
                let piece = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<count])
                extracted?.update(unsafe RawSpan(_unsafeBytes: piece))
                return unsafe piece
            }
        }
        guard produced == data.size else { throw .sizeMismatch("") }
        if let digest = extracted {
            extracted = nil
            guard digest.finalize(matching: catalog.text(data.extracted.digest)) else { throw .checksumMismatch("", .extracted) }
        }
        return nil
    }
}

/// Plans the members and runs Disk's extraction.
enum XARExtractor {
    static let resourceForkName: StaticString = "com.apple.ResourceFork"

    static func extract(_ archive: XARArchive, into target: Destination, options: XARExtractionOptions) async throws(XARError) -> XARSummary {
        let catalog = archive.catalog
        let records = catalog.records
        // The totals, from the TOC, before anything is written: a size no larger than its stored bytes can expand to
        // (a 2-byte member claiming 2^60 bytes would stall progress).
        // Sockets and types this doesn't know aren't made, nor what's beneath them (no folder is made up for them:
        // review 2026-12-12); a parent comes before its members.
        var expected = ExpectedWork(), work = XARLanes.Work()
        var skipped = [Bool](repeating: false, count: records.count)
        var skippedCount = 0
        for (index, record) in records.enumerated() {
            if record.kind == .socket || record.kind == .other || (record.parent >= 0 && skipped[Int(record.parent)]) {
                skipped[index] = true
                skippedCount += 1
                continue
            }
            // With a subset: selected members, and sources (written hidden, counted as the files they are).
            if let subset = options.subset {
                switch subset.membership(of: index) {
                case .selected: break
                case .source: if record.kind != .file || !record.isReferenced { continue }
                case .none: continue
                }
            }
            switch record.kind {
            case .file:
                // Its data and its resource fork (both written, both in progress's bytes).
                var bytes = record.data.map(XARCatalog.plausibleSize) ?? 0
                if let data = record.data { work.add(data) }
                for attribute in record.attributes {
                    let stored = catalog.attributes[Int(attribute)]
                    if catalog.text(stored.name).bytesEqual(Self.resourceForkName.bytes) {
                        bytes += XARCatalog.plausibleSize(stored.data)
                        work.add(stored.data)
                    }
                }
                expected.addEntry(fileBytes: UInt64(bytes))
            default: expected.addEntry(fileBytes: nil)
            }
        }
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let source = XARContentSource(
            archive: archive, writers: settings.writers, readsWhole: options.subset == nil,
            lanes: XARLanes(work, on: options.resources, atMost: options.decoders, onSplit: options.onSplit)
        )
        var failures = XARFailureList(budget: archive.maximumByteCount)
        var report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: XARError.init) {
            (planner: inout Planner<XARContentSource>) async throws(XARError) in
            var walker = XARPathWalker()
            var blob = ExtendedAttributeBlob()
            var attributeBytes: [UInt8] = []
            // Attributes are decoded here, before their member is made.
            var reader = XARMemberReader()
            // Members that failed (and so their folder's members), and the referenced originals' tokens, made when
            // their files are planned (hard links last).
            var failed = [Bool](repeating: false, count: records.count)
            var originals = [EntryToken?](repeating: nil, count: catalog.referencedOriginals)
            var links: [Int32] = []
            func fail(_ index: Int, _ error: XARError) throws(XARError) {
                if options.disk.stops(for: error) { throw error }
                failed[index] = true
                try failures.append(index: index, path: walker.path, error)
            }
            for index in records.indices {
                if Task.isCancelled { throw .cancelled }
                walker.move(to: index, in: catalog)
                let record = records[index]
                if skipped[index] { continue }
                if let subset = options.subset {
                    switch subset.membership(of: index) {
                    case .selected: break
                    case .source:
                        // The original of a selected hard link: written hidden, for the link.
                        do throws(XARError) {
                            if let token = try await planSource(
                                index, record, in: archive, options: options, blob: &blob, attributeBytes: &attributeBytes, reader: &reader, &planner
                            ) {
                                originals[Int(record.ordinal)] = token
                            }
                        } catch {
                            try fail(index, error)
                        }
                        continue
                    // Not checked, planned, or announced.
                    case .none: continue
                    }
                }
                if record.parent >= 0, failed[Int(record.parent)] {
                    // Beneath a member that failed: not made (its folder isn't), and not reported again.
                    failed[index] = true
                    continue
                }
                do throws(XARError) {
                    try catalog.check(index)
                    if record.kind == .hardLink {
                        links.append(Int32(index))
                        continue
                    }
                    let token = try await plan(
                        index, record, in: archive, path: walker.path, options: options, blob: &blob, attributeBytes: &attributeBytes,
                        reader: &reader, &planner
                    )
                    if record.isReferenced, let token { originals[Int(record.ordinal)] = token }
                } catch {
                    try fail(index, error)
                }
            }
            // Hard links, once every original is planned (the walker made each link's path again).
            for link in links {
                let index = Int(link)
                walker.move(to: index, in: catalog)
                let path = walker.path
                let original = Int(records[index].original)
                guard original >= 0, let token = originals[Int(records[original].ordinal)] else {
                    try fail(index, .invalidArchive("hard link (its original wasn't extracted)"))
                    continue
                }
                do throws(DiskError) {
                    try planner.hardLink(EntryPath(validating: path.span.bytes), to: token, tag: index)
                } catch {
                    try fail(index, XARError(error))
                }
            }
        }
        // Disk's failures (writing, making folders), with the source's own errors for what it failed; all in the TOC's order.
        for failure in report.failures {
            guard failure.tag >= 0, failure.tag < records.count else { continue }
            try failures.append(index: failure.tag, path: failure.path, failure.error.flattened(XARError.init))
        }
        report.skipped += skippedCount
        return XARSummary(failures: failures.sorted(), report: report)
    }

    /// The original of a selected hard link, not itself selected (an ``EntrySubset`` source): its data under a hidden
    /// name, with its mode, flags, owner, and times (what its links share), not announced. `nil` for anything but a
    /// file (its links then fail as links to an original that wasn't extracted).
    static func planSource(
        _ index: Int, _ record: XARRecord, in archive: XARArchive, options: XARExtractionOptions, blob: inout ExtendedAttributeBlob,
        attributeBytes: inout [UInt8], reader: inout XARMemberReader, _ planner: inout Planner<XARContentSource>
    ) async throws(XARError) -> EntryToken? {
        guard record.kind == .file, record.isReferenced else { return nil }
        // Its claims and attributes' names, as its links share them.
        try archive.catalog.check(index)
        let (resourceFork, resourceForkSize) = try decodeAttributes(
            record, in: archive, options: options, blob: &blob, attributeBytes: &attributeBytes, reader: &reader
        )
        var metadata = EntryMetadata(mode: record.mode, flags: record.flags)
        if options.restoresOwnership, let uid = record.uid, let gid = record.gid { metadata.owner = Owner(user: uid, group: gid) }
        if options.restoresTimestamps {
            metadata.times = EntryTimes(
                modification: record.modification.map { Timestamp(seconds: $0) }, access: record.access.map { Timestamp(seconds: $0) }
            )
        }
        let contents = XARContentSource.Contents(record: Int32(index), resourceFork: resourceFork)
        return try await rethrowingAsync(as: { XARError($0) }) { () async throws(DiskError) -> EntryToken in
            try await planner.hiddenFile(
                size: record.data?.size ?? 0, contents: contents, metadata: metadata, extendedAttributes: blob.bytes.span.bytes,
                resourceForkSize: resourceForkSize, tag: index
            )
        }
    }

    /// A member's extended attributes decoded into `blob` (empty for none), all but a file's resource fork, which its
    /// writer decodes: returned as its attribute (-1 for none) and size.
    ///
    /// - Throws: ``XARError/limitExceeded(_:)`` past ``XARExtractionOptions/maximumMetadataByteCount``; what decoding
    ///   throws.
    static func decodeAttributes(
        _ record: XARRecord, in archive: XARArchive, options: XARExtractionOptions, blob: inout ExtendedAttributeBlob,
        attributeBytes: inout [UInt8], reader: inout XARMemberReader
    ) throws(XARError) -> (resourceFork: Int32, resourceForkSize: Int) {
        let catalog = archive.catalog
        blob.removeAll(keepingCapacity: true)
        var resourceFork: Int32 = -1
        var resourceForkSize = 0
        var total = 0
        for attribute in record.attributes {
            let stored = catalog.attributes[Int(attribute)]
            let name = catalog.text(stored.name)
            if record.kind == .file, name.bytesEqual(resourceForkName.bytes) {
                resourceFork = attribute
                resourceForkSize = stored.data.size
                continue
            }
            total += stored.data.size
            guard total <= options.maximumMetadataByteCount else { throw .limitExceeded("extended attributes") }
            attributeBytes.removeAll(keepingCapacity: true)
            try reader.decode(stored.data, in: archive) { (piece: RawSpan) throws(XARError) in attributeBytes.append(copying: piece) }
            blob.append(name: name, value: attributeBytes.span.bytes)
        }
        return (resourceFork, resourceForkSize)
    }

    /// One member: a folder, a file (its writer decodes its data), a symbolic link, a FIFO, or a device, with its
    /// extended attributes. `nil` for what isn't made (sockets, unknown types). Its errors name no member.
    static func plan(
        _ index: Int, _ record: XARRecord, in archive: XARArchive, path bytes: [UInt8], options: XARExtractionOptions,
        blob: inout ExtendedAttributeBlob, attributeBytes: inout [UInt8], reader: inout XARMemberReader, _ planner: inout Planner<XARContentSource>
    ) async throws(XARError) -> EntryToken? {
        let catalog = archive.catalog
        var metadata = EntryMetadata(mode: record.mode, flags: record.flags)
        if options.restoresOwnership, let uid = record.uid, let gid = record.gid { metadata.owner = Owner(user: uid, group: gid) }
        if options.restoresTimestamps {
            metadata.times = EntryTimes(
                modification: record.modification.map { Timestamp(seconds: $0) }, access: record.access.map { Timestamp(seconds: $0) }
            )
        }
        let (resourceFork, resourceForkSize) = try decodeAttributes(
            record, in: archive, options: options, blob: &blob, attributeBytes: &attributeBytes, reader: &reader
        )
        let hasAttributes = !blob.bytes.isEmpty
        return try await rethrowingAsync(as: { XARError($0) }) { () async throws(DiskError) -> EntryToken? in
            let path = try EntryPath(validating: bytes.span.bytes)
            let token: EntryToken
            switch record.kind {
            case .directory:
                token = try planner.directory(path, metadata: metadata, attachments: hasAttributes, tag: index)
            case .file:
                return try await planner.file(
                    path, size: record.data?.size ?? 0, contents: XARContentSource.Contents(record: Int32(index), resourceFork: resourceFork),
                    metadata: metadata, extendedAttributes: blob.bytes.span.bytes, hardLinked: record.isReferenced,
                    resourceForkSize: resourceForkSize, tag: index
                )
            case .symbolicLink:
                token = try planner.symbolicLink(path, target: catalog.text(record.target), metadata: metadata, attachments: hasAttributes, tag: index)
            case .fifo:
                try planner.specialFile(path, .fifo, metadata: metadata, tag: index)
                return nil
            case .characterDevice, .blockDevice:
                let device = record.device ?? 0
                try planner.specialFile(path, record.kind == .characterDevice ? .characterDevice(device) : .blockDevice(device), metadata: metadata, tag: index)
                return nil
            case .hardLink, .socket, .other:
                return nil
            }
            if hasAttributes { try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token) }
            return token
        }
    }
}
