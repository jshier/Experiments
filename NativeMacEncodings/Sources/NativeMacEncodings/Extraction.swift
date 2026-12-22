import Bytes
import BytesAsync
public import Disk
import Synchronization

/// How a Mac-encoded file is extracted.
public struct MacEncodingOptions: Sendable {
    public init() {}

    /// Disk's: writers, file system width, and progress.
    public var disk = ExtractionSettings()
    /// What happens to an item already where a file goes: fail (the default), replace, or skip.
    public var existingItems = ExistingItemPolicy.fail
    /// Archive Utility's choices, which the app makes: a uuencoded (or Base64) input holding one file is named after the
    /// input, less its extension, and its `begin` line's mode isn't applied (Archive Utility runs `uudecode -p` and
    /// writes what it prints). Without it, files are named and moded by their `begin` lines, as `uudecode` does.
    public var archiveUtility = false
    /// The largest resource fork read into memory (BinHex's are decoded into it, and every format's is copied into Disk's
    /// plan as the `com.apple.ResourceFork` attribute). The Resource Manager's own limit was 16 MiB.
    public var maximumResourceForkSize = 256 << 20
}

/// What an extraction did.
public struct MacEncodingSummary: Sendable {
    /// The names the files were written under, in order.
    public var names: [String] = []
    /// Bytes of data forks written.
    public var dataForkBytes = 0
    /// Bytes of resource forks written (as `com.apple.ResourceFork`).
    public var resourceForkBytes = 0
    /// Disk's report: files, bytes, what the volume couldn't hold (`shortfalls`), timings.
    public var report = ExtractionReport<Never>()

    public init() {}
}

// MARK: - Decoded pieces

/// The decoded text formats' pieces: BytesAsync's buffer pool of ``pieceSize`` buffers, each handed to a writer as a
/// piece and given back when it's written, with the decoders' staging after them (one allocation). The planner waits
/// for a buffer when all are out, which bounds the memory a decode uses (8 MiB) whatever the input's size.
struct PiecePool: Sendable {
    static let pieceSize = 1 << 20
    let buffers: AsyncBufferPool

    /// `count` buffers, and `stagingByteCount` bytes after them for the decoders' staging.
    init(count: Int, stagingByteCount: Int) {
        buffers = AsyncBufferPool(count: count, stride: Self.pieceSize, extraByteCount: stagingByteCount)
    }

    /// The staging memory after the buffers: one decoder's at a time.
    var staging: UnsafeMutableRawBufferPointer {
        // Unsafe: the pool's extra bytes. Safe: no buffer index reaches them, and the pool's storage lives as long as
        // the pool, which the decoders' extraction outlives.
        unsafe buffers.extraBytes
    }

    /// A free buffer's index, waiting for one if all are being written.
    func acquire() async throws(MacEncodingError) -> Int {
        guard let index = await buffers.acquire() else { throw .cancelled }
        return index
    }

    func release(_ index: Int) {
        buffers.release(index)
    }

    /// Runs `body` with an empty output span over buffer `index`.
    func fill<R>(_ index: Int, _ body: (inout OutputRawSpan) throws(MacEncodingError) -> R) throws(MacEncodingError) -> R {
        // Unsafe: the buffer's bytes, to write. Safe: buffer `index` is the caller's alone (acquired, not yet handed to
        // a writer).
        try unsafe buffers.withOutputRawSpan(index, body)
    }
}

/// Where a file's data fork comes from: the mapping itself (MacBinary, AppleSingle), or a decoded piece (BinHex,
/// uuencode, Base64). Written plain, never compressed, so a piece is never retained.
struct MacContents: PieceSource {
    enum Contents: Sendable {
        /// A range of the mapped input.
        case mapped(Range<Int>)
        /// The first `count` bytes of a pool buffer.
        case piece(Int, count: Int)
        /// No bytes.
        case empty
    }

    let mapping: MappedFile
    /// The decoded formats' buffers (none for MacBinary and AppleSingle, written from the mapping).
    let pool: PiecePool?

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<Never>) {
        switch contents {
        case let .mapped(range):
            let mapping = mapping
            var position = range.lowerBound
            while position < range.upperBound {
                // To where the next stretch has to be asked for: whole, for most.
                let next = min(mapping.readAhead(at: position, within: range), range.upperBound)
                let start = position
                try await EntryError<Never>.fromDisk { () async throws(DiskError) in try await output.write(mapping.bytes.extracting(start..<next)) }
                position = next
            }
        case let .piece(index, count):
            let buffers = pool!.buffers
            try await EntryError<Never>.fromDisk { () async throws(DiskError) in try await output.write(buffers.bytes(index, count: count)) }
        case .empty:
            return
        }
    }

    func release(_ contents: Contents) {
        if case let .piece(index, _) = contents { pool?.release(index) }
    }

    func retain(_ contents: Contents) {
        // Only compressed large files' pieces are retained (bridged into the next piece's job): these are plain.
        preconditionFailure("a Mac-encoded file's piece retained: they're written plain")
    }

    func withPiece<R>(_ contents: Contents, _ body: (inout MutableRawSpan) throws(DiskError) -> R) throws(DiskError) -> R {
        guard case let .piece(index, count) = contents, let pool else { throw .invalidMetadata("a Mac-encoded file's contents that aren't a piece") }
        // Unsafe: the piece's bytes, to the writer. Safe: buffer `index` belongs to this job until its release, and
        // stays at this address (the pool's storage lives as long as the source).
        return try unsafe pool.buffers.withMutableBytes(index, count: count, body)
    }
}

// MARK: - Extracting

extension MacEncodedFile {
    /// The names the files are written under, with `options` (Archive Utility names a uuencoded input's one file after
    /// the input).
    func names(_ options: MacEncodingOptions) -> [String] {
        if options.archiveUtility, case .uuencode = layout, files.count == 1 {
            return [MacNames.fallback(archiveName: path.lastComponent?.string ?? "")]
        }
        return files.map(\.name)
    }

    /// Extracts every file into `destination` (a directory the caller opened: a staging directory an app publishes),
    /// with `options`' policies on a duplicate of its descriptor. What's extracted gets the destination's quarantine.
    ///
    /// Each file's data fork is the file; its resource fork the `com.apple.ResourceFork` attribute; its Finder info
    /// `com.apple.FinderInfo` (as Apple's tools mask it; none when it's all zeros); its creation and modification dates
    /// the file's. A BinHex file is written only once both its forks' CRCs match.
    ///
    /// - Throws: The format's errors for damage found while decoding (the file being written is removed);
    ///   ``MacEncodingError/disk(_:)`` for Disk's; ``MacEncodingError/cancelled``.
    @concurrent
    public func extract(into destination: Destination, options: MacEncodingOptions = .init()) async throws(MacEncodingError) -> MacEncodingSummary {
        let mapped = try mapped()
        var destinationOptions = DestinationOptions()
        destinationOptions.existingItems = options.existingItems
        destinationOptions.quarantine = destination.options.quarantine
        let target = try rethrowing(as: { MacEncodingError($0) }) { () throws(DiskError) in
            try destination.reopened(with: destinationOptions)
        }
        let names = names(options)
        // Decoding is one task ahead of the writers: a few buffers keep both busy. MacBinary and AppleSingle are written
        // from the mapping: no buffers.
        let pool: PiecePool? = switch layout {
        case .macBinary, .appleSingle: nil
        case .binHex: PiecePool(count: 8, stagingByteCount: BinHexStream.stagingByteCount)
        case .uuencode: PiecePool(count: 8, stagingByteCount: UUDecoder.stagingByteCount)
        }
        let source = MacContents(mapping: mapped, pool: pool)
        let progress = options.disk.progress
        // The headers' data fork sizes (saturating: they're the file's claims), a size not yet known counted as none.
        var known = ExpectedWork()
        for file in files {
            known.addEntry(fileBytes: UInt64(max(0, file.dataForkSize ?? 0)))
        }
        // uuencode's lines hold 45 bytes in 62 characters; Base64's 57 in 77: about 3 in 4 either way, until decoded.
        let estimate = if case .uuencode = layout { size / 4 * 3 } else { known.bytes }
        // Disk starts no more writers than the entries and the megabytes use (uuencode's estimated, its sizes unknown).
        var expected = known
        if case .uuencode = layout { expected.addEntry(fileBytes: UInt64(max(0, estimate))) }
        // At most 4 writers (a file's forks and pieces), then Disk's scheduling: no more than the work fills, and no
        // more file system lanes than writers.
        let settings = options.disk.scheduled(for: expected, maximumWriters: 4)
        progress?.setExpected(entries: known.entries, bytes: estimate)
        var summary = MacEncodingSummary()
        summary.names = names
        let report: ExtractionReport<Never>
        do throws(ExtractionError<MacEncodingError, Never>) {
            report = try await Extraction.run(into: target, source: source, settings: settings) {
                (planner: inout Planner<MacContents>) async throws(MacEncodingError) in
                try await self.plan(&planner, mapped: mapped, pool: pool, names: names, options: options, summary: &summary)
            }
        } catch {
            target.close()
            switch error {
            case let .disk(error): throw MacEncodingError(error)
            case let .plan(error): throw error
            case let .source(impossible): switch impossible {}
            }
        }
        // The extraction's own descriptor: its last use was Disk's last pass.
        target.close()
        progress?.setExpected(entries: files.count, bytes: summary.dataForkBytes)
        summary.report = report
        return summary
    }

    /// The plan: each file in order, its data fork queued (decoded pieces as they're made), its attributes added.
    private nonisolated(nonsending) func plan(
        _ planner: inout Planner<MacContents>, mapped: MappedFile, pool: PiecePool?, names: [String], options: MacEncodingOptions,
        summary: inout MacEncodingSummary
    ) async throws(MacEncodingError) {
        switch layout {
        case let .macBinary(header):
            let item = files[0]
            // Copied into Disk's plan whole, as every format's is: the same limit.
            guard header.resource.count <= options.maximumResourceForkSize else {
                throw .tooLarge("resource fork", limit: options.maximumResourceForkSize)
            }
            try await Self.planMapped(
                &planner, name: names[0], data: header.data, metadata: Self.metadata(item), attributes: Attributes(
                    finderInfo: item.finderInfo, resourceFork: header.resource.isEmpty ? nil : header.resource
                ), mapped: mapped, options: options
            )
            summary.dataForkBytes = header.data.count
            summary.resourceForkBytes = header.resource.count
        case let .appleSingle(header):
            let item = files[0]
            var attributes = Attributes(finderInfo: item.finderInfo, resourceFork: header.resource.flatMap { $0.isEmpty ? nil : $0 })
            if header.isDouble, header.version == 2 {
                // `copyfile`'s AppleDouble: extended attributes and an ACL after the Finder info, read by Disk's reader
                // (as NativeZip merges `._` entries).
                guard mapped.count <= options.maximumResourceForkSize + (1 << 20) else {
                    throw .tooLarge("AppleDouble file", limit: options.maximumResourceForkSize + (1 << 20))
                }
                if let double = AppleDouble(mapped.bytes, skippingQuarantine: true, keepsResourceFork: true) {
                    attributes = Attributes(blob: double.attributes.bytes, accessControlList: double.accessControlList)
                }
            }
            if let resource = attributes.resourceFork, resource.count > options.maximumResourceForkSize {
                throw .tooLarge("resource fork", limit: options.maximumResourceForkSize)
            }
            try await Self.planMapped(
                &planner, name: names[0], data: header.data ?? 0..<0, metadata: Self.metadata(item), attributes: attributes, mapped: mapped,
                options: options
            )
            summary.dataForkBytes = header.data?.count ?? 0
            summary.resourceForkBytes = header.resource?.count ?? 0
        case let .binHex(textStart, _):
            let pool = pool!
            // Unsafe: buffers over the mapping and the pool's staging, to the decoder. Safe: `mapped` and `pool` are
            // held for the whole extraction, and this decoder is the staging's only user.
            var decoder = try unsafe BinHexDecoder(text: mapped.buffer(textStart..<mapped.count), staging: pool.staging)
            decoder.readAhead(of: mapped, from: textStart)
            let resourceBytes = try await Self.planBinHex(
                &decoder, &planner, name: names[0], metadata: Self.metadata(files[0]), finderInfo: files[0].finderInfo,
                pool: pool, options: options
            )
            summary.dataForkBytes = decoder.header.dataLength
            summary.resourceForkBytes = resourceBytes
        case let .uuencode(sections):
            let pool = pool!
            for (index, section) in sections.enumerated() {
                try Self.checkCancellation()
                // Unsafe: buffers over the mapping and the pool's staging, to the decoder. Safe: `mapped` and `pool`
                // are held for the whole extraction, and one decoder at a time uses the staging (each ends with its
                // turn).
                var decoder = unsafe UUDecoder(input: mapped.buffer(0..<mapped.count), section: section, staging: pool.staging)
                decoder.readAhead(of: mapped)
                var metadata = EntryMetadata()
                if !options.archiveUtility { metadata.mode = section.mode & 0o777 }
                summary.dataForkBytes += try await Self.planStreamed(&decoder, &planner, name: names[index], metadata: metadata, pool: pool)
            }
        }
    }

    /// The file's mode (none: the default), times, nothing else.
    private static func metadata(_ item: MacEncodedItem) -> EntryMetadata {
        EntryMetadata(times: EntryTimes(modification: item.modificationDate, creation: item.creationDate))
    }

    /// The attributes a file gets: Finder info and a resource fork from the mapping, or (AppleDouble) Disk's blob.
    struct Attributes {
        var finderInfo: FinderInfo?
        var resourceFork: Range<Int>?
        var blob: [UInt8] = []
        var accessControlList: [UInt8] = []

        init(finderInfo: FinderInfo?, resourceFork: Range<Int>?) {
            self.finderInfo = finderInfo
            self.resourceFork = resourceFork
        }

        init(blob: [UInt8], accessControlList: [UInt8]) {
            self.blob = blob
            self.accessControlList = accessControlList
        }

        var isEmpty: Bool {
            (finderInfo?.isZero ?? true) && resourceFork == nil && blob.isEmpty && accessControlList.isEmpty
        }
    }

    /// A file whose data fork is a range of the mapping: one job, written from the mapping.
    private nonisolated(nonsending) static func planMapped(
        _ planner: inout Planner<MacContents>, name: String, data: Range<Int>, metadata: EntryMetadata, attributes: Attributes,
        mapped: MappedFile, options: MacEncodingOptions
    ) async throws(MacEncodingError) {
        let contents: MacContents.Contents = data.isEmpty ? .empty : .mapped(data)
        try await onDisk { () async throws(DiskError) in
            let token = try await planner.file(
                EntryPath(validating: name.utf8.span.bytes), size: data.count, contents: contents, metadata: metadata,
                attachments: !attributes.isEmpty
            )
            guard !attributes.isEmpty else { return }
            if !attributes.blob.isEmpty { try planner.addExtendedAttributes(attributes.blob.span.bytes, to: token) }
            if !attributes.accessControlList.isEmpty { try planner.addAccessControlList(attributes.accessControlList.span.bytes, to: token) }
            try addFinderInfo(attributes.finderInfo, to: token, &planner)
            if let range = attributes.resourceFork { try addResourceFork(mapped.bytes.extracting(range), to: token, &planner) }
        }
    }

    /// A BinHex file: the data fork decoded into pieces (one file job if it fits one), the last piece held until both
    /// forks' CRCs are checked, then the attributes.
    ///
    /// - Returns: The resource fork's size.
    private nonisolated(nonsending) static func planBinHex(
        _ decoder: inout BinHexDecoder, _ planner: inout Planner<MacContents>, name: String, metadata: EntryMetadata,
        finderInfo: FinderInfo?, pool: PiecePool, options: MacEncodingOptions
    ) async throws(MacEncodingError) -> Int {
        let size = decoder.header.dataLength
        guard decoder.header.resourceLength <= options.maximumResourceForkSize else {
            throw .tooLarge("resource fork", limit: options.maximumResourceForkSize)
        }
        let pieceSize = PiecePool.pieceSize
        var large: LargeFileToken?
        var offset = 0
        // The buffer being filled or held: given back if anything fails before it's queued.
        var held: Int?
        do throws(MacEncodingError) {
            while true {
                try checkCancellation()
                let index = try await pool.acquire()
                held = index
                let count = min(pieceSize, size - offset)
                let read = try pool.fill(index) { output throws(MacEncodingError) -> Int in
                    try decoder.readData(into: &output, count: count)
                }
                if offset + read == size { break }
                if large == nil {
                    large = try await onDisk { () async throws(DiskError) in
                        try await planner.beginLargeFile(
                            EntryPath(validating: name.utf8.span.bytes), size: size, metadata: metadata, storage: .plain, first: RawSpan(),
                            minimumPieceSize: 0, attachments: true
                        )
                    }
                }
                held = nil
                let file = large!
                try await onDisk { () async throws(DiskError) in
                    try await planner.piece(.piece(index, count: read), of: file, at: offset, count: read)
                }
                offset += read
            }
            // The last piece (or the whole file) is held: check both forks first.
            try decoder.finishData()
            let resourceFork = try decoder.readResourceFork(limit: options.maximumResourceForkSize)
            let index = held!
            let last = size - offset
            let contents: MacContents.Contents = last > 0 ? .piece(index, count: last) : .empty
            if last == 0 { pool.release(index) }
            held = nil
            try await onDisk { () async throws(DiskError) in
                let token: EntryToken
                if let file = large {
                    try await planner.piece(contents, of: file, at: offset, count: last)
                    token = file.entry
                } else {
                    token = try await planner.file(
                        EntryPath(validating: name.utf8.span.bytes), size: size, contents: contents, metadata: metadata, attachments: true
                    )
                }
                try addFinderInfo(finderInfo, to: token, &planner)
                if !resourceFork.isEmpty { try addResourceFork(resourceFork.span.bytes, to: token, &planner) }
            }
            return resourceFork.count
        } catch {
            if let held { pool.release(held) }
            throw error
        }
    }

    /// A uuencoded or Base64 file: decoded into pieces, each queued once the next is decoded (so the last is known),
    /// as one file job if it all fits one.
    ///
    /// - Returns: The bytes decoded.
    private nonisolated(nonsending) static func planStreamed(
        _ decoder: inout UUDecoder, _ planner: inout Planner<MacContents>, name: String, metadata: EntryMetadata, pool: PiecePool
    ) async throws(MacEncodingError) -> Int {
        var pending: (index: Int, count: Int)?
        var file: LargeFileToken?
        var offset = 0
        do throws(MacEncodingError) {
            while !decoder.finished {
                try checkCancellation()
                let index = try await pool.acquire()
                var count = 0
                do throws(MacEncodingError) {
                    count = try pool.fill(index) { output throws(MacEncodingError) -> Int in
                        // Lines up to the buffer's last 64 bytes: a line holds at most 63.
                        while output.freeCapacity >= 64 {
                            if try decoder.read(into: &output) == 0 { break }
                        }
                        return output.byteCount
                    }
                } catch {
                    pool.release(index)
                    throw error
                }
                guard count > 0 else {
                    pool.release(index)
                    break
                }
                if let previous = pending.take() {
                    if file == nil {
                        file = try await onDisk { () async throws(DiskError) in
                            try await planner.beginStreamedFile(EntryPath(validating: name.utf8.span.bytes), metadata: metadata)
                        }
                    }
                    let token = file!
                    try await onDisk { () async throws(DiskError) in
                        try await planner.piece(.piece(previous.index, count: previous.count), of: token, at: offset, count: previous.count)
                    }
                    offset += previous.count
                }
                pending = (index, count)
            }
            guard let last = pending.take() else {
                // Nothing decoded: an empty file.
                _ = try await onDisk { () async throws(DiskError) in
                    try await planner.file(EntryPath(validating: name.utf8.span.bytes), size: 0, contents: .empty, metadata: metadata)
                }
                return 0
            }
            try await onDisk { () async throws(DiskError) in
                if let file {
                    try await planner.piece(.piece(last.index, count: last.count), of: file, at: offset, count: last.count, isLast: true)
                } else {
                    _ = try await planner.file(
                        EntryPath(validating: name.utf8.span.bytes), size: last.count, contents: .piece(last.index, count: last.count),
                        metadata: metadata
                    )
                }
            }
            return offset + last.count
        } catch {
            if let pending { pool.release(pending.index) }
            throw error
        }
    }

    /// `com.apple.FinderInfo`, unless it's all zeros.
    private static func addFinderInfo(_ finderInfo: FinderInfo?, to token: EntryToken, _ planner: inout Planner<MacContents>) throws(DiskError) {
        guard let finderInfo, !finderInfo.isZero else { return }
        var blob = ExtendedAttributeBlob()
        blob.append(finderInfo)
        try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
    }

    /// `com.apple.ResourceFork`: the blob's entry header, then the fork itself (a blob may come in several calls), so
    /// a fork from the mapping is copied once, into the plan.
    private static func addResourceFork(_ fork: RawSpan, to token: EntryToken, _ planner: inout Planner<MacContents>) throws(DiskError) {
        let name = "com.apple.ResourceFork"
        var head: [UInt8] = []
        head.append(UInt32(4 + name.utf8.count + 1 + fork.byteCount), as: Byte4.self, .littleEndian)
        head.append(contentsOf: name.utf8)
        head.append(0)
        try planner.addExtendedAttributes(head.span.bytes, to: token)
        try planner.addExtendedAttributes(fork, to: token)
    }

    static func checkCancellation() throws(MacEncodingError) {
        if Task.isCancelled { throw .cancelled }
    }

    /// `body`'s Disk error as this module's.
    private nonisolated(nonsending) static func onDisk<R>(_ body: () async throws(DiskError) -> R) async throws(MacEncodingError) -> R {
        try await rethrowingAsync(as: { MacEncodingError($0) }, body)
    }

    // MARK: Verifying

    /// Decodes everything, writing nothing: BinHex's three CRCs, uuencode's and Base64's characters and end lines, every
    /// format's sizes against the file's.
    ///
    /// - Returns: The files checked and their data forks' bytes (uuencode's and Base64's known now): counts, not a copy
    ///   of ``files``.
    @concurrent
    public func verify() async throws(MacEncodingError) -> MacVerification {
        let mapped = try mapped()
        switch layout {
        case .macBinary, .appleSingle:
            // Every part was checked to lie within the file when it was opened; there's nothing else to check.
            return MacVerification(fileCount: files.count, dataForkBytes: files.reduce(0) { $0 + ($1.dataForkSize ?? 0) })
        case let .binHex(textStart, header):
            try Self.verifyBinHex(mapped, textStart: textStart)
            return MacVerification(fileCount: 1, dataForkBytes: header.dataLength)
        case let .uuencode(sections):
            var total = 0
            for section in sections {
                total += try Self.verifyStreamed(mapped, section: section)
            }
            return MacVerification(fileCount: sections.count, dataForkBytes: total)
        }
    }

    /// A BinHex file's forks decoded through `stagingByteCount` bytes of staging (at least 7): the tests' check that
    /// the decoder's answers don't depend on its staging's size.
    package static func decodeBinHex(_ encoded: [UInt8], stagingByteCount: Int) throws(MacEncodingError) -> DecodedForks {
        guard let start = BinHex.textStart(in: encoded.span.bytes) else { throw .notRecognized }
        // Unsafe: copies of the input and staging memory this call owns, freed at its end, after the decoder's.
        let input = UnsafeMutableRawBufferPointer.allocate(byteCount: encoded.count - start, alignment: 16)
        defer { unsafe input.deallocate() }
        encoded[start...].withUnsafeBytes { unsafe input.copyMemory(from: $0) }
        let staging = UnsafeMutableRawBufferPointer.allocate(byteCount: stagingByteCount, alignment: 16)
        defer { unsafe staging.deallocate() }
        var decoder = try unsafe BinHexDecoder(text: UnsafeRawBufferPointer(input), staging: staging)
        var forks = DecodedForks(data: [], resourceFork: [])
        var chunk = [UInt8](repeating: 0, count: 1000)
        while decoder.dataRemaining > 0 {
            var span = chunk.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            let read = try bytes.withOutputRawSpan { output throws(MacEncodingError) -> Int in
                try decoder.readData(into: &output, count: 1000)
            }
            forks.data += chunk[..<read]
        }
        try decoder.finishData()
        forks.resourceFork = try decoder.readResourceFork(limit: .max)
        return forks
    }

    /// A uuencoded or Base64 file's sections decoded through `stagingByteCount` bytes of staging (at least 128), as
    /// ``decodeBinHex(_:stagingByteCount:)`` decodes BinHex.
    package static func decodeStreamed(_ encoded: [UInt8], stagingByteCount: Int) throws(MacEncodingError) -> [[UInt8]] {
        // Unsafe: as in `decodeBinHex`.
        let input = UnsafeMutableRawBufferPointer.allocate(byteCount: encoded.count, alignment: 16)
        defer { unsafe input.deallocate() }
        encoded.withUnsafeBytes { unsafe input.copyMemory(from: $0) }
        let staging = UnsafeMutableRawBufferPointer.allocate(byteCount: stagingByteCount, alignment: 16)
        defer { unsafe staging.deallocate() }
        var files: [[UInt8]] = []
        var chunk = [UInt8](repeating: 0, count: 1000)
        for section in UUEncode.sections(in: encoded.span.bytes) {
            var decoder = unsafe UUDecoder(input: UnsafeRawBufferPointer(input), section: section, staging: staging)
            var data: [UInt8] = []
            while !decoder.finished {
                var span = chunk.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                let read = try bytes.withOutputRawSpan { output throws(MacEncodingError) -> Int in
                    try decoder.read(into: &output)
                }
                data += chunk[..<read]
            }
            files.append(data)
        }
        return files
    }

    /// The memory a verification decodes through, on the stack of a synchronous call (an async frame's would come from
    /// the task allocator, which mallocs past its first slab): staging, then scratch output.
    private typealias VerifyMemory = InlineArray<49152, UInt8>
    private static let verifyScratch = 16 << 10

    /// A BinHex file's forks decoded and dropped, each CRC checked.
    private static func verifyBinHex(_ mapped: MappedFile, textStart: Int) throws(MacEncodingError) {
        var memory = VerifyMemory(repeating: 0)
        var span = memory.mutableSpan
        try span.withUnsafeMutableBytes { buffer throws(MacEncodingError) in
            // Unsafe: buffers over the mapping and this frame's memory (staging first, then scratch), to the decoder
            // and the reads. Safe: `mapped` and `memory` outlive the decoder, which ends with this closure; the parts
            // don't overlap.
            let staging = unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[..<(buffer.count - verifyScratch)])
            var scratch = unsafe MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[(buffer.count - verifyScratch)...]))
            var decoder = try unsafe BinHexDecoder(text: mapped.buffer(textStart..<mapped.count), staging: staging)
            decoder.readAhead(of: mapped, from: textStart)
            while decoder.dataRemaining > 0 {
                try checkCancellation()
                _ = try scratch.withOutputRawSpan { output throws(MacEncodingError) -> Int in
                    try decoder.readData(into: &output, count: verifyScratch)
                }
            }
            try decoder.finishData()
            try decoder.checkResourceFork(through: &scratch)
        }
    }

    /// A uuencoded or Base64 file decoded and dropped.
    ///
    /// - Returns: The bytes decoded.
    private static func verifyStreamed(_ mapped: MappedFile, section: UUEncode.Section) throws(MacEncodingError) -> Int {
        var memory = VerifyMemory(repeating: 0)
        var span = memory.mutableSpan
        return try span.withUnsafeMutableBytes { buffer throws(MacEncodingError) -> Int in
            // Unsafe: as in `verifyBinHex`.
            let staging = unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[..<(buffer.count - verifyScratch)])
            var scratch = unsafe MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[(buffer.count - verifyScratch)...]))
            var decoder = unsafe UUDecoder(input: mapped.buffer(0..<mapped.count), section: section, staging: staging)
            decoder.readAhead(of: mapped)
            var total = 0
            while !decoder.finished {
                try checkCancellation()
                total += try scratch.withOutputRawSpan { output throws(MacEncodingError) -> Int in
                    try decoder.read(into: &output)
                }
            }
            return total
        }
    }
}
