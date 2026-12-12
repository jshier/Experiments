internal import BytesAsync
import Foundation
import System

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
    ///   - maxConcurrency: The most entries to decompress at once.
    ///   - password: The password, for encrypted entries.
    /// - Returns: The entries that failed and why (the errors of ``contents(of:using:password:_:)-77zt7``), in the
    ///   order given, each with the path it would be extracted to (`archive` is this archive's ``path``). Empty means
    ///   every entry is intact.
    /// - Throws: ``ZipError/cancelled`` if the task is cancelled before every entry was checked (entries already
    ///   being decompressed finish first); a cancellation that comes after the last check returns the result.
    @concurrent
    func verify(
        _ entries: [ZipEntry]? = nil,
        maxConcurrency: Int = ProcessInfo.processInfo.activeProcessorCount,
        password: String? = nil
    ) async throws(ZipError) -> [ZipExtractionFailure] {
        let selected = entries ?? self.entries
        // The entries to check (not directories), by their index in `selected`: one array, reserved, sorted in place.
        var order: [Int] = []
        order.reserveCapacity(selected.count)
        var withData = 0
        var bytes: UInt64 = 0
        for (index, entry) in selected.enumerated() where entry.kind != .directory {
            order.append(index)
            if entry.uncompressedSize > 0 { withData += 1 }
            // Saturated: a damaged or hostile directory claims sizes as large as it likes.
            let (sum, overflow) = bytes.addingReportingOverflow(entry.uncompressedSize)
            bytes = overflow ? .max : sum
        }
        // Workers by the work, as Disk sizes writers (`ExpectedWork`): no more than entries with data, and one more
        // per MiB decoded; a worker costs its task and decoder (`forEachClaimed` starts none past the items).
        let workers = min(max(maxConcurrency, 1), max(withData, 1), 1 + Int(clamping: bytes >> 20))
        // Several workers claim largest-first (longest-processing-time scheduling); one keeps the order given.
        if workers > 1 { order.sort { selected[$0].uncompressedSize > selected[$1].uncompressedSize } }
        let results = await forEachClaimed(order.count, workers: workers, state: { VerificationWorker() }) {
            [self, order] claim, worker in
            // Cancelled: the claims go on (`forEachClaimed`), but nothing more is checked; the throw below reports it.
            if Task.isCancelled { return }
            let index = order[claim]
            do throws(ZipError) {
                try contents(of: selected[index], using: &worker.decoder, password: password) { _ in }
            } catch {
                // A decoder stopped by the task's cancellation didn't check its entry (none throws `.cancelled` today;
                // one that did otherwise is the entry's failure).
                if error == .cancelled, Task.isCancelled { return }
                worker.failures.append((index, error))
            }
            worker.checked += 1
        } finish: { worker in
            (failures: worker.failures, checked: worker.checked)
        }
        var checked = 0
        var failures: [(index: Int, error: ZipError)] = []
        for result in results {
            checked += result.checked
            failures += result.failures
        }
        // Entries left unchecked must not read as intact.
        guard checked == order.count else { throw .cancelled }
        return failures.sorted { $0.index < $1.index }.map { failure in
            let entry = selected[failure.index]
            return ZipExtractionFailure(archive: path, entry: entry, path: ZipExtractor.cleaned(entry.path), error: failure.error)
        }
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
        guard let payload = try? Self.payload(of: entry, in: file.bytes) else { return false }
        let key = Array(password.utf8)
        switch encryption {
        case .traditional:
            guard payload.byteCount >= TraditionalCipher.headerSize else { return false }
            var cipher = TraditionalCipher(password: key.span.bytes)
            return cipher.checkByte(payload.extracting(0..<TraditionalCipher.headerSize)) == TraditionalCipher.checkByte(for: entry)
        case let .aes(bits, _):
            return WinZipAES.verify(payload, bits: bits, password: key.span.bytes)
        case .unsupported:
            return false
        }
    }
}

/// One verification worker's state: its decoder, kept across the entries it claims, and what it found (merged once
/// the workers are done: no lock per entry).
private struct VerificationWorker: ~Copyable {
    var decoder = ZipDecoder()
    /// Failures by their entry's index in the selection.
    var failures: [(index: Int, error: ZipError)] = []
    /// Entries checked, failed or intact.
    var checked = 0
}
