import Bytes
import Disk
import NativeZip

/// ZIP behind ``ArchiveReading``: NativeZip's archive, with the password it was opened with.
struct ZipReading: ArchiveReading {
    let zip: ZipArchive
    let password: String?

    var format: ArchiveFormat { .zip }
    var knownEntryCount: Int? { zip.entries.count }

    /// A mapping, released with the last copy of the reader: nothing to close.
    func close() {}

    /// Opens `path`: a password is needed if any entry is encrypted, checked against the first encrypted file (its
    /// check bytes, or AES's verification value).
    ///
    /// - Parameter volumes: The numbered set `path` is one of, if it's been found.
    static func open(_ path: FilePath, volumes: SplitParts? = nil, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let zip: ZipArchive
        do throws(ZipError) {
            if let volumes {
                zip = try ZipArchive(path: path, volumes: volumes)
            } else {
                zip = try ZipArchive(path: path)
            }
        } catch {
            throw .zip(error)
        }
        let password = credentials[.password]
        // A file's: a directory flagged encrypted has no encryption header to check against.
        guard let encrypted = zip.entries.first(where: { $0.isEncrypted && $0.kind != .directory }) else {
            return .zip(zip, password: password)
        }
        guard let password else { throw .credential(CredentialRequest(kind: .password)) }
        // As nunzip checks before it extracts. Entries may use different passwords: one that fails later asks again
        // (`extract`).
        guard zip.passwordMatches(password, for: encrypted) else { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        return .zip(zip, password: password)
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var zipOptions = options.zip
        zipOptions.password = password
        // The archive layer's Disk settings win over ZIP's own: its writers (NativeZip uses no more than the archive
        // has files), file system width, and `stopsOnFirstFailure` (on by default: the first failure is thrown).
        zipOptions.disk = options.disk
        zipOptions.resources = options.resources
        zipOptions.decoders = options.decoders
        zipOptions.restoresOwnership = options.restoresOwnership
        zipOptions.keepsSpecialBits = options.keepsSpecialBits
        if options.archiveUtility {
            zipOptions.restoresLinkTimestamps = true
            zipOptions.decomposesNames = true
        }
        zipOptions.overwrite = switch options.existingItems {
        case .replace: .always
        case .skip, .fail: .never
        }
        // ZIP has no failing policy: under `.fail`, a kept item is the entry's failure.
        var kept: [String] = []
        let observer = ZipExtractionObserver(onEvent: { event in
            if case let .skipped(_, path) = event { kept.append(path.string) }
        })
        // A selection: only its entries (ZIP links nothing by path, so there are no sources).
        let chosen = try await chosenEntries(options)
        let entries = chosen.map { chosen in chosen.selected.map { zip.entries[$0] } }
        let result: ZipExtractionSummary
        do throws(ZipError) {
            result = try await zip.extract(entries, into: destination, options: zipOptions, observer: observer)
        } catch {
            if password != nil, case .incorrectPassword = error { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            if let password, zip.mayBeWrongPassword(error, password: password) { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .zip(error)
        }
        var failures = result.failures.map { ArchiveFailure(path: $0.path.string, error: .zip($0.error)) }
        if options.existingItems == .fail, let first = kept.first {
            // Everything else is extracted first, as Disk's `.fail` does; then the first is thrown, or with
            // `stopsOnFirstFailure` off each is a failure.
            guard !options.disk.stopsOnFirstFailure else { throw .disk(.exists(first)) }
            failures += kept.map { ArchiveFailure(path: $0, error: .disk(.exists($0))) }
        }
        var summary = ArchiveSummary(report: result.report, failures: failures)
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every entry checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(ZipError) {
            let failures = try await zip.verify(maxConcurrency: options.verificationWorkers, password: password, resources: options.resources)
            return failures.map { ArchiveFailure(path: $0.entry.path, error: .zip($0.error)) }
        } catch {
            throw .zip(error)
        }
    }
}

extension ZipReading {
    /// The central directory, as items: each entry's index its location, a symbolic link's target read from its data
    /// (a few bytes, decoded once here).
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = zip.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        var decoder = ZipDecoder()
        for (index, entry) in entries.enumerated() {
            if index & 0xFFF == 0, Task.isCancelled { throw .cancelled }
            var target: [UInt8]?
            if entry.kind == .symlink, entry.uncompressedSize <= 4096, !entry.isEncrypted || password != nil {
                var bytes: [UInt8] = []
                do throws(ZipError) {
                    try zip.contents(of: entry, using: &decoder, password: password) { (chunk: RawSpan) throws(ZipError) in
                        bytes.append(copying: chunk)
                    }
                    target = bytes
                } catch {
                    // Listed without a target, whatever came before the failure (a wrong CRC is found after the last
                    // byte): the link leads nowhere, and reading it reports what's wrong.
                }
            }
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symlink: .symbolicLink
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: Int(clamping: entry.uncompressedSize),
                storedSize: Int(clamping: entry.compressedSize), modificationTime: entry.modificationTime,
                mode: entry.posixPermissions.map { UInt16(truncatingIfNeeded: $0) }, linkTarget: target,
                isEncrypted: entry.isEncrypted, location: ArchiveItem.Location(primary: index)
            )
        }
        options.progress?.setExpected(entries: entries.count, bytes: 0)
        return catalog
    }

    /// Whether an entry's data is decoded for a read: a file's, and that of a link listed without a target, which gives its error.
    private static func isDecoded(_ kind: ArchiveItem.Kind, hasTarget: @autoclosure () -> Bool) -> Bool {
        kind == .file || kind == .symbolicLink && !hasTarget()
    }

    /// Each selected entry decoded alone (the central directory says where each is), into one reused decoder.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let catalog: ArchiveCatalog
        var result = ContentReadResult()
        if case let .items(_, of) = request.entries {
            catalog = of
        } else {
            catalog = try await self.catalog(options: options)
            result.catalog = catalog
        }
        let selected = ContentSelection.indices(for: request, in: catalog)
        result.unmatched = selected.unmatched.map { UnmatchedSelector(selector: $0) }
        let entries = zip.entries
        let progress = options.progress?.slot(0)
        options.progress?.setExpected(
            entries: selected.indices.count,
            bytes: selected.indices.reduce(0) { sum, index in
                guard Self.isDecoded(catalog.kinds[index], hasTarget: catalog[index].linkTarget != nil) else { return sum }
                return sum.addingSaturating(Int(clamping: entries[catalog.locations[index].primary].uncompressedSize))
            }
        )
        var decoder = ZipDecoder()
        for index in selected.indices {
            guard !Task.isCancelled else { throw .cancelled }
            let item = catalog[index]
            let position = item.location.primary
            guard entries.indices.contains(position) else { throw .invalidRequest("an item this archive doesn’t have") }
            switch sink.begin(item) {
            case .continue: break
            case .skipEntry:
                if sink.end(item, verification: .unchecked(.skipped)) == .stop { result.stoppedEarly = true
                    return result
                }
                continue
            case .stop:
                result.stoppedEarly = true
                return result
            }
            var verification = Verification.unchecked(.noContents)
            if Self.isDecoded(item.kind, hasTarget: item.linkTarget != nil) {
                let entry = entries[position]
                var window = ContentWindow(range: request.range, size: Int(clamping: entry.uncompressedSize))
                do throws(ZipContentsError<ContentRangeStop>) {
                    try zip.contents(of: entry, using: &decoder, password: password) { (chunk: RawSpan) throws(ContentRangeStop) in
                        progress?.add(entries: 0, bytes: chunk.byteCount)
                        switch window.give(chunk, to: { sink.piece($0) }) {
                        case .continue: break
                        case .rangeEnd: throw .rangeEnd
                        case .skipEntry: throw .skipped
                        case .stop: throw .stopped
                        }
                    }
                    verification = options.verifies ? .checked : .unchecked(.disabled)
                } catch {
                    switch error {
                    case .body(.rangeEnd): verification = .unchecked(.partialRange)
                    case .body(.skipped): verification = .unchecked(.skipped)
                    case .body(.stopped):
                        result.stoppedEarly = true
                        return result
                    case let .zip(error):
                        switch error {
                        case .crcMismatch, .sizeMismatch: verification = .failed(.zip(error))
                        case .incorrectPassword where window.given == 0:
                            throw .credential(CredentialRequest(kind: .password, isRetry: password != nil))
                        case .passwordRequired where window.given == 0: throw .credential(CredentialRequest(kind: .password))
                        case .cancelled: throw .cancelled
                        default: throw .zip(error)
                        }
                    }
                }
            }
            progress?.add(entries: 1, bytes: 0)
            if sink.end(item, verification: verification) == .stop {
                result.stoppedEarly = true
                return result
            }
        }
        return result
    }
}

package extension ZipArchive {
    /// Whether `error` may be a wrong password rather than damage: traditional encryption checks a password against one
    /// byte, so 1 wrong password in 256 passes and decrypts garbage, which then fails its decoding, its size (garbage
    /// deflate can end at once: "expected 2400 bytes, got 1", seen in the app's tests), or its CRC ("may instead be
    /// incorrect password", as Info-ZIP says). Only when the failing entry is traditionally encrypted and at
    /// most one file's check byte vouches for `password`: two or more passing (1 in 65,536 for a wrong one) make it
    /// damage, reported as such. (AES's verification value and MAC tell a wrong password apart themselves.)
    ///
    /// A decoder's memory limit (`limitExceeded`: a window or dictionary larger than allowed) is never a wrong
    /// password: the data may be valid, and it's said as itself ("needs more memory to decompress than allowed"), not
    /// asked about again with the right password.
    func mayBeWrongPassword(_ error: ZipError, password: String) -> Bool {
        let name: String
        switch error {
        case .decoding(.limitExceeded, _): return false
        case let .crcMismatch(entry, _, _), let .sizeMismatch(entry, _, _), let .decoding(_, entry): name = entry
        default: return false
        }
        guard entries.contains(where: { $0.encryption == .traditional && $0.path == name }) else { return false }
        var vouching = 0
        for entry in entries where entry.encryption == .traditional && entry.kind == .file {
            if passwordMatches(password, for: entry) { vouching += 1 }
            if vouching > 1 { return false }
        }
        return true
    }
}
