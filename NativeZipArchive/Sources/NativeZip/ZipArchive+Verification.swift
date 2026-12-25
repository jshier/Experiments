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
    /// - Returns: The entries that failed and why (the errors of ``contents(of:using:password:_:)-77zt7``), in the
    ///   order given, each with the path it would be extracted to (`archive` is this archive's ``path``). Empty means
    ///   every entry is intact.
    /// - Throws: ``ZipError/cancelled`` if the task is cancelled before every entry was checked (entries already
    ///   being decompressed finish first); a cancellation that comes after the last check returns the result.
    @concurrent
    func verify(
        _ entries: [ZipEntry]? = nil,
        maxConcurrency: Int = SystemResources.current.cores,
        password: String? = nil
    ) async throws(ZipError) -> [ZipExtractionFailure] {
        // Directories have nothing to check. (`checkEach` sizes the workers and orders the entries by their sizes.)
        let selected = entries ?? self.entries
        let checks = EntryChecks(archive: self, entries: selected, password: password.map(SecretBytes.init(utf8Of:)), readsWhole: selected.count >= self.entries.count)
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
            try archive.check(entries, at: item, with: &decoder)
            return .intact
        } catch {
            // A decoder stopped by the task's cancellation didn't check its entry (none throws `.cancelled` today; one that
            // did otherwise is the entry's failure).
            return error == .cancelled && Task.isCancelled ? .stopped : .failed(error)
        }
    }
}
