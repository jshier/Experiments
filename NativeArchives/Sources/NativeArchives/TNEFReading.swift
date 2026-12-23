import Disk
import NativeTNEF

/// TNEF (`winmail.dat`) behind ``ArchiveReading``: NativeTNEF's archive.
struct TNEFReading: ArchiveReading {
    let archive: TNEFArchive

    var format: ArchiveFormat { .tnef }
    var knownEntryCount: Int? { archive.entries.count }
    /// The stream's damage, and each attachment that lost its data: what `list` says of it.
    var problems: [ArchiveFailure] {
        var problems = archive.damage.map { [ArchiveFailure(path: "", error: .tnef($0))] } ?? []
        problems += archive.pathsWithoutData.map { ArchiveFailure(path: $0, error: .tnef(.noData($0))) }
        return problems
    }

    func close() {
        archive.close()
    }

    /// Opens the file at `path`, or the one the caller mapped (a split one's parts, joined), named `path`.
    static func open(_ path: FilePath, file: MappedFile? = nil) throws(ArchiveError) -> Archive.Reader {
        do throws(TNEFError) {
            if let file { return try .tnef(TNEFArchive(file: file, path: path)) }
            return try .tnef(TNEFArchive(path: path))
        } catch {
            if case let .unsupportedVersion(version) = error { throw .unsupported("TNEF version \(String(version, radix: 16))") }
            throw .tnef(error)
        }
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var tnefOptions = TNEFExtractionOptions()
        tnefOptions.disk = options.disk
        tnefOptions.existingItems = options.existingItems
        tnefOptions.leavesProblems = options.leavesProblems
        let chosen = try await chosenEntries(options)
        tnefOptions.subset = chosen?.subset
        let result: TNEFSummary
        do throws(TNEFError) {
            result = try await archive.extract(into: destination, options: tnefOptions)
        } catch {
            throw .tnef(error)
        }
        var failures = result.failures
        // Already among the problems the caller says.
        if options.leavesProblems {
            failures.removeAll { if case .noData = $0.error { true } else { false } }
        }
        var summary = ArchiveSummary(report: result.report, failures: failures.map { ArchiveFailure(path: $0.path.string, error: .tnef($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every attachment checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(TNEFError) {
            return try await archive.verify(workers: options.verificationWorkers).map { ArchiveFailure(path: $0.path, error: .tnef($0.error)) }
        } catch {
            throw .tnef(error)
        }
    }
}

extension TNEFReading {
    /// Each entry as an item, its index its location.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        for entry in entries {
            let isFile = entry.kind == .file
            catalog.append(
                name: entry.path.utf8, kind: isFile ? .file : .directory, size: isFile ? entry.size : nil,
                storedSize: isFile ? entry.size : nil, modificationTime: entry.modificationTime, mode: nil, linkTarget: nil as [UInt8]?,
                isEncrypted: false, location: ArchiveItem.Location(primary: entry.index)
            )
        }
        return catalog
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            if case .cancelled = error { .cancelled } else { .tnef(error) }
        }) { locations, begin, piece, end throws(TNEFError) in
            try archive.readContents(
                of: locations.map(\.primary), range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0), $1) }
            )
        }
    }
}
