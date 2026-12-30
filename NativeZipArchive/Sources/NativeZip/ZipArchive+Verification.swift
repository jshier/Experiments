internal import Bytes
public import BytesAsync
internal import BytesCrypto
import Disk

public extension ZipArchive {
    /// Decompresses every non-directory entry (in parallel) and checks its size and CRC-32 without writing
    /// anything.
    ///
    /// A failing entry doesn't stop the others: failures are collected and returned. Entries are checked largest
    /// first on several workers (so one big entry doesn't start last), or in the order given on one.
    ///
    /// `@concurrent`: the decompression runs off the caller's actor, in child tasks of the call.
    ///
    /// - Parameters:
    ///   - entries: The entries to check; all of the archive's by default.
    ///   - maxConcurrency: The most entries to decompress at once: every core by default.
    ///   - password: The password, for encrypted entries.
    ///   - resources: The machine that a large entry's decoders are chosen for: one that's most of what's left is decoded by several tasks.
    /// - Returns: The entries that failed and why (the errors of ``contents(of:using:password:_:)-77zt7``), in the
    ///   order given, each with the path it would be extracted to (`archive` is this archive's ``path``). Empty means
    ///   every entry is intact.
    /// - Throws: ``ZipError/cancelled`` if the task is cancelled before every entry was checked (entries already
    ///   being decompressed finish first); a cancellation that comes after the last check returns the result.
    @concurrent
    func verify(
        _ entries: [ZipEntry]? = nil,
        maxConcurrency: Int = SystemResources.current.cores,
        password: String? = nil,
        resources: SystemResources = .current
    ) async throws(ZipError) -> [ZipExtractionFailure] {
        try await verify(entries, maxConcurrency: maxConcurrency, password: password, resources: resources, onSplit: nil)
    }

    /// The same, calling `onSplit` when several tasks begin to decode an entry, with its size, and with a budget for PPMd models in place of `resources`' (for tests: nothing else shows them).
    @concurrent
    package func verify(
        _ entries: [ZipEntry]? = nil, maxConcurrency: Int, password: String? = nil, resources: SystemResources, modelBudget: AsyncByteBudget? = nil,
        onSplit: (@Sendable (_ size: UInt64) -> Void)?
    ) async throws(ZipError) -> [ZipExtractionFailure] {
        // Directories have nothing to check. (`checkEach` sizes the workers and orders the entries by their sizes.)
        let selected = entries ?? self.entries
        var hasModels = false
        let work = selected.reduce(UInt64(0)) { work, entry in
            if entry.method == Method.ppmd { hasModels = true }
            return work &+ entry.decodingWork
        }
        let checks = EntryChecks(
            archive: self, entries: selected, password: password.map(SecretBytes.init(utf8Of:)), readsWhole: selected.count >= self.entries.count,
            resources: resources, decoders: maxConcurrency, modelBudget: hasModels ? modelBudget ?? AsyncByteBudget(capacity: resources.dictionaryMemory) : nil, onSplit: onSplit
        )
        checks.shares.add(work)
        guard let failures = await checkEach(checks, workers: maxConcurrency) else {
            throw .cancelled
        }
        return failures.map { failure in
            let entry = selected[failure.item]
            return ZipExtractionFailure(archive: path, entry: entry, path: ZipExtractor.cleaned(entry.path), error: failure.error)
        }
    }

    /// Decodes an entry and checks it. The array and an index, out of line: the entry is then borrowed where it is, where a
    /// copy for it retains the mapping, a count that every worker writes (2,000 small files on every core: +17% CPU time).
    @inline(never)
    fileprivate func check(_ entries: [ZipEntry], at index: Int, with decoder: inout ZipDecoder) throws(ZipError) {
        try contents(of: entries[index], using: &decoder) { _ in }
    }

    /// The same of a large one, whose bytes are taken off what's left as they come.
    @inline(never)
    fileprivate func check(_ entries: [ZipEntry], at index: Int, with decoder: inout ZipDecoder, _ part: inout DecodingShares.Part) throws(ZipError) {
        try contents(of: entries[index], using: &decoder) { part.add($0.byteCount) }
    }

    /// Decodes an entry compressed with PPMd and checks it, its model's memory taken from `budget` while it does.
    fileprivate nonisolated(nonsending) func check(
        _ entry: ZipEntry, with decoder: inout ZipDecoder, within budget: AsyncByteBudget, _ part: inout DecodingShares.Part?
    ) async throws(ZipError) {
        let place = try locatePayload(of: entry)
        if place.isCut {
            try decoder.beginEntry(CutPayload(volumes!.parts, place.range), entry: entry, password: nil)
        } else {
            try decoder.beginEntry(of: place.file, place.range, entry: entry, password: nil)
        }
        defer { decoder.endEntry() }
        // (Its model is made, but the system gives it memory only as it's used.)
        let modelMemory = decoder.modelMemory
        if modelMemory > 0, await !budget.acquire(bytes: modelMemory) { throw .cancelled }
        defer {
            if modelMemory > 0 {
                decoder.releaseModel()
                budget.release(modelMemory)
            }
        }
        var crc: UInt = 0
        var written: UInt64 = 0
        while true {
            // (Waiting for memory doesn't end when the task is cancelled; and others may wait for this entry's.)
            if Task.isCancelled { throw .cancelled }
            // Unsafe: a chunk is a pointer into the decoder's buffer. Safe: read before the next call.
            let (chunk, finished) = try unsafe decoder.nextChunk(into: 0)
            let bytes = unsafe RawSpan(_unsafeBytes: chunk.bytes)
            written += UInt64(bytes.byteCount)
            part?.add(bytes.byteCount)
            guard written <= entry.uncompressedSize else { throw .sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written) }
            crc = ZipDecoder.crc32(crc, bytes)
            if finished { break }
        }
        try Self.check(entry, written: written, crc: crc)
    }

    /// Decodes an entry with several tasks and checks it.
    ///
    /// - Returns: `false` if it can't be split: nothing was read.
    fileprivate nonisolated(nonsending) func checkInLanes(
        _ entry: ZipEntry, _ part: inout DecodingShares.Part, on system: SystemResources, readsWhole: Bool, onSplit: (@Sendable (UInt64) -> Void)?
    ) async throws(ZipError) -> Bool {
        let file: MappedFile, payload: Range<Int>
        if volumes != nil {
            let place = try locatePayload(of: entry)
            guard !place.isCut else { return false }
            (file, payload) = (place.file, place.range)
        } else {
            (file, payload) = try (self.file, payloadRange(of: entry))
        }
        guard let source = Self.laneSource(for: entry, payload, in: file, lanes: part.lanes, on: system, into: .memory, readsWhole: readsWhole) else { return false }
        onSplit?(entry.uncompressedSize)
        try await Self.read(entry, from: source, &part, failure: { $0 }) { _ throws(ZipError) in }
        return true
    }

    /// Whether `password` passes `entry`'s password check: the traditional cipher's check byte, or AES's
    /// verifier. A wrong password passes the traditional check about once in 256 tries (decryption then
    /// fails its CRC-32); AES's, once in 65,536 (then its authentication code).
    ///
    /// - Parameters:
    ///   - password: The password to try.
    ///   - entry: An encrypted entry.
    /// - Returns: `false` if the check fails or the entry's header can't be read; `true` for an entry that
    ///   isn't encrypted.
    func passwordMatches(_ password: String, for entry: ZipEntry) -> Bool {
        guard let encryption = entry.encryption else { return true }
        if let volumes {
            // The payload's first bytes, which hold what's checked: together, wherever parts cut them.
            guard let place = try? locatePayload(of: entry) else { return false }
            var scratch: RawStorage?
            let head = place.range.lowerBound..<(place.range.lowerBound + min(place.range.count, 32))
            guard place.isCut else { return Self.passwordMatches(password, for: entry, encryption, payload: place.file.bytes.extracting(head)) }
            return volumes.parts.withBytes(head, scratch: &scratch) { Self.passwordMatches(password, for: entry, encryption, payload: $0) }
        }
        guard let payload = try? Self.payload(of: entry, in: file.bytes) else { return false }
        return Self.passwordMatches(password, for: entry, encryption, payload: payload)
    }

    /// Whether `password` passes the check in `payload`'s first bytes.
    private static func passwordMatches(_ password: String, for entry: ZipEntry, _ encryption: ZipEncryption, payload: RawSpan) -> Bool {
        var key = Array(password.utf8)
        defer { secureZero(&key) }
        switch encryption {
        case .traditional:
            guard payload.byteCount >= TraditionalCipher.headerSize else { return false }
            var cipher = TraditionalCipher(password: key.span.bytes)
            defer { secureZero(&cipher) }
            return cipher.checkByte(payload.extracting(0..<TraditionalCipher.headerSize)) == TraditionalCipher.checkByte(for: entry)
        case let .aes(bits, _):
            return WinZipAES.verify(payload, bits: bits, password: key.span.bytes)
        case .unsupported:
            return false
        }
    }
}

/// The entries as `checkEach` checks them: each decompressed into a worker's decoder, its size and CRC-32 checked.
private struct EntryChecks: ItemChecker {
    let archive: ZipArchive
    let entries: [ZipEntry]
    /// The password's UTF-8, which every worker's decoder shares.
    let password: SecretBytes?
    let readsWhole: Bool
    let resources: SystemResources
    let decoders: Int
    /// What the models of the PPMd entries checked at once may take; `nil` without such entries.
    let modelBudget: AsyncByteBudget?
    let onSplit: (@Sendable (UInt64) -> Void)?
    let shares = DecodingShares()

    var itemCount: Int { entries.count }

    func size(of item: Int) -> UInt64? { entries[item].kind == .directory ? nil : entries[item].uncompressedSize }

    func makeState() -> ZipDecoder {
        var decoder = ZipDecoder()
        decoder.readsWhole = readsWhole
        decoder.keptPassword = password
        return decoder
    }

    nonisolated(nonsending) func check(_ item: Int, with decoder: inout ZipDecoder) async -> ItemCheck<ZipError> {
        do throws(ZipError) {
            let work = entries[item].decodingWork
            if entries[item].method == ZipArchive.Method.ppmd, let modelBudget {
                // (Nothing to split.)
                var part: DecodingShares.Part?
                if work >= DecodingShares.leastByteCount {
                    part = shares.begin(work, on: resources, atMost: 1)
                } else {
                    shares.begin(work, batched: &decoder.begunWork)
                }
                try await archive.check(entries[item], with: &decoder, within: modelBudget, &part)
                return .intact
            }
            if work >= DecodingShares.leastByteCount {
                var part = shares.begin(work, on: resources, atMost: decoders)
                if part.lanes > 1, try await archive.checkInLanes(entries[item], &part, on: resources, readsWhole: readsWhole, onSplit: onSplit) { return .intact }
                try archive.check(entries, at: item, with: &decoder, &part)
            } else {
                shares.begin(work, batched: &decoder.begunWork)
                try archive.check(entries, at: item, with: &decoder)
            }
            return .intact
        } catch {
            // A decoder stopped by the task's cancellation didn't check its entry (none throws `.cancelled` today; one that
            // did otherwise is the entry's failure).
            return error == .cancelled && Task.isCancelled ? .stopped : .failed(error)
        }
    }
}
