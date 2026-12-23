import BytesCompression
import Disk
import NativeAEA
import NativeRar

/// The reader of a set of files (numbered parts, RAR's volumes) as ``Archive`` uses it: `base`'s, with what's wrong with the
/// set reported beside its entries, and errors naming the file they're about.
///
/// A set shows less than it should when a part is missing, cut short, or another's. ZIP and 7z say how long they are, so
/// theirs don't open; the others are read, and end as their formats end, or don't.
struct SetReading: ArchiveReading {
    let base: any ArchiveReading
    /// The numbered parts read as one file; `nil` for volumes the format found.
    let parts: SplitParts?
    /// What's wrong with the set.
    let setProblems: [ArchiveFailure]

    var format: ArchiveFormat { base.format }
    var knownEntryCount: Int? { base.knownEntryCount }
    /// The reader's own, with the part they come from.
    var problems: [ArchiveFailure] {
        let own = unexplained(base.problems)
        guard setProblems.isEmpty, let parts, let part = own.lazy.compactMap({ parts.explanation(of: $0.error) }).first else { return own + setProblems }
        return own + [ArchiveFailure(path: "", error: part)]
    }

    func close() {
        base.close()
    }

    /// `failures` without what the set's own problems say better: a RAR volume that lacks its end is one cut short, or not
    /// the last.
    private func unexplained(_ failures: [ArchiveFailure]) -> [ArchiveFailure] {
        guard !setProblems.isEmpty else { return failures }
        return failures.filter { if case .rar(.missingEndBlock) = $0.error { false } else { true } }
    }

    /// The first problem is thrown before anything's written, unless the options go on past failures, or leave the archive's
    /// problems to the caller and the files' checksums say whether each is whole (RAR's).
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        let leavesProblems = options.leavesProblems && format == .rar
        if options.disk.stopsOnFirstFailure, !leavesProblems, let problem = setProblems.first { throw problem.error }
        do throws(ArchiveError) {
            var summary = try await base.extract(into: destination, options: options)
            if !leavesProblems { summary.failures = unexplained(summary.failures) + setProblems }
            return summary
        } catch {
            throw named(error)
        }
    }

    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(ArchiveError) {
            var failures = try await unexplained(base.verify(options: options))
            // The part their damage comes from, after them.
            if setProblems.isEmpty, let parts, let part = failures.lazy.compactMap({ parts.explanation(of: $0.error) }).first {
                failures.append(ArchiveFailure(path: "", error: part))
            }
            return failures + setProblems
        } catch {
            throw named(error)
        }
    }

    /// A compressed file's one entry is known without reading it: read here, for what only that shows of a set.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        if format == .compressedFile, let failure = try await verify(options: ArchiveOptions()).first { throw failure.error }
        do throws(ArchiveError) { return try await base.catalog(options: options) } catch { throw named(error) }
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        do throws(ArchiveError) { return try await base.read(request, options: options, into: &sink) } catch { throw named(error) }
    }

    private func named(_ error: ArchiveError) -> ArchiveError {
        parts?.explanation(of: error) ?? error
    }
}

extension SplitParts {
    /// The part that `error`, met reading the file the parts make, comes from, when they show one: the one cut short, or the
    /// one missing after the last.
    func explanation(of error: ArchiveError) -> ArchiveError? {
        if error.isTruncation { return endedEarly }
        guard error.isFormatError else { return nil }
        // Damage of any kind follows a part cut short: everything after it has moved.
        if let shortPart { return .shortVolume(shortPart) }
        // The last as long as the others isn't a set's last, but by chance.
        return cutPart == nil ? endedEarly : nil
    }

    /// What's wrong when the parts end before what's in them does.
    var endedEarly: ArchiveError {
        cutPart.map { .shortVolume($0) } ?? .missingVolume(NumberedParts.path(after: self))
    }
}

extension Archive {
    /// What's wrong with the files the archive is read from that reading it doesn't show.
    ///
    /// - A format whose own sizes add up, or whose checksums match, is right about its parts, whatever their sizes; ZIP and
    ///   7z don't open otherwise, and a checked stream fails as it's read. For the rest, a part shorter than another before
    ///   the last is one cut short. (A tar without part of an entry can end well: at the zeros after a file's data.)
    /// - A RAR5 archive ends with a header that says so.
    static func setProblems(_ reader: Reader, parts: SplitParts?) -> [ArchiveFailure] {
        let problem: ArchiveError? = switch reader {
        case .zip, .sevenZip, .appleEncryptedArchive, .xip: nil
        case let .rar(rar):
            if parts == nil, rar.volumePaths.count == 1 {
                nil // One file: what it lacks is the reader's to say (``RarReading/problems``).
            } else if rar.isEndMissing {
                parts?.endedEarly ?? rar.volumePaths.last.map { .shortVolume($0) }
            } else if rar.damagedHeaderCount > 0, parts != nil || rar.volumePaths.count > 1 {
                parts?.shortVolume ?? .rar(.invalidHeader("header (its checksum doesn't match)"))
            } else {
                rar.isEndMarked ? nil : parts?.shortVolume
            }
        case let .stuffIt(archive, _):
            if let stated = archive.statedByteCount, let parts {
                parts.problem(statedSize: stated, size: archive.byteCount) { .stuffIt(.invalidHeader($0)) }
                    ?? (archive.damagedHeaderCount > 0 ? .stuffIt(.invalidHeader("header (its checksum doesn't match)")) : nil)
            } else {
                parts?.shortVolume
            }
        case let .stream(stream): stream.compression.map(\.isSelfChecking) ?? false ? nil : parts?.shortVolume
        case let .compressedFile(file): file.format.isSelfChecking ? nil : parts?.shortVolume
        // Its table of contents, at the start, says where its last member ends.
        case let .xar(xar): parts.flatMap { xar.end > $0.count ? $0.endedEarly : xar.end == $0.count ? nil : $0.shortVolume }
        case let .package(package, _): parts.flatMap { package.end > $0.count ? $0.endedEarly : package.end == $0.count ? nil : $0.shortVolume }
        case let .debian(package): package.compression.map(\.isSelfChecking) ?? false ? nil : parts?.shortVolume
        case let .lha(lha):
            // Its headers' chain ends at a byte that says so, the last one.
            if lha.damage != nil {
                nil
            } else if !lha.isEndMarked {
                parts?.endedEarly
            } else if let parts, lha.end + 1 != parts.count {
                parts.shortVolume ?? (lha.end < parts.count - (parts.sizes.last ?? 0) ? .lha(.invalidHeader("end (its volumes go on after it)")) : nil)
            } else {
                nil
            }
        case let .cabinet(cabinet):
            parts.flatMap { $0.problem(statedSize: cabinet.statedByteCount, size: cabinet.byteCount) { .cabinet(.invalidHeader($0)) } }
        // Nothing ends the stream: what's cut inside an attribute is the reader's to say.
        case let .tnef(archive): archive.damage == nil ? parts?.shortVolume : nil
        case .appleArchive, .splitFile, .macEncoded: parts?.shortVolume
        }
        return problem.map { [ArchiveFailure(path: "", error: $0)] } ?? []
    }

    /// When nothing in a set shows whether parts are missing after its last, or changed: what to say of it, and that it's
    /// so. `nil` where the format would show it.
    package var unshownEnd: String? {
        guard let last = volumePaths.last?.lastComponent?.string else { return nil }
        var unshown = "nothing in it shows whether volumes are missing after '\(last)'"
        if let parts, parts.paths.count > 1, parts.cutPart == nil { unshown += ", which is as long as the others, as a set's last seldom is" }
        switch reader {
        case .splitFile: return "a split file has no checksum: \(unshown), or any is damaged"
        case .appleArchive where parts != nil: return unshown
        case .tnef where parts != nil: return unshown
        case let .compressedFile(file) where parts != nil && file.format == .lzw: return unshown
        case let .stream(stream) where parts != nil && stream.kind == .ar: return unshown
        case let .rar(rar) where (parts != nil || rar.volumePaths.count > 1) && !rar.isEndMarked && !rar.isEndMissing: return unshown
        default: return nil
        }
    }
}

package extension Archive {
    /// Reads a set of a format whose header doesn't say how long it is (a tar, a package, a compressed file, an Apple Archive)
    /// to its end, making nothing; nothing for one that says so, or for one file.
    ///
    /// - Throws: What reading it throws: for a set that isn't whole, naming the volume.
    @concurrent
    func checkEnd() async throws(ArchiveError) {
        guard parts != nil, problems.isEmpty else { return }
        switch reader {
        case .stream, .compressedFile, .appleArchive, .debian: _ = try await reading.verify(options: ArchiveOptions())
        default: break
        }
    }
}

private extension SplitParts {
    var shortVolume: ArchiveError? { shortPart.map { .shortVolume($0) } }

    /// What's wrong with parts holding `size` bytes of an archive whose header states `statedSize`: `nil` when they're equal.
    /// (More than it states: another set's part among them, its first perhaps, or one too many.) `invalid` makes the format's
    /// error.
    func problem(statedSize: Int, size: Int, invalid: (String) -> ArchiveError) -> ArchiveError? {
        if statedSize == size { return nil }
        return statedSize > size ? endedEarly : shortVolume ?? invalid("size (\(statedSize) bytes, and its volumes have \(size))")
    }
}

private extension DecompressionFormat {
    /// Whether every stream of the format carries a checksum, or its sizes in a chain a missing piece breaks: what
    /// decoding it to its end proves.
    var isSelfChecking: Bool {
        switch self {
        case .brotli, .lzma, .lzw: false
        default: true
        }
    }
}
