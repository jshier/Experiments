import Bytes
import BytesAsync
import Disk

/// The file a split file's parts make (`film.mkv.001`, …), of a format nothing here reads: written as it is.
package struct SplitFile: Sendable {
    /// Its name: the parts' without their numbers.
    package let name: String
    package let parts: MappedParts

    /// Maps the parts.
    init(_ parts: SplitParts) throws(ArchiveError) {
        name = parts.wholePath.lastComponent?.string ?? "Joined"
        self.parts = try rethrowing(as: { ArchiveError(opening: parts.paths[0], $0) }) { () throws(DiskError) in try MappedParts(paths: parts.paths, access: .sequential) }
    }
}

/// A split file behind ``ArchiveReading``: one item, written from its parts' mappings. Nothing in it says what it should
/// be: no checksum, and only a gap in the parts' numbers shows one missing (``ArchiveSource`` looks for it).
struct SplitFileReading: ArchiveReading {
    let file: SplitFile

    var format: ArchiveFormat { .splitFile }
    var knownEntryCount: Int? { 1 }

    /// The mappings go with the last copy of the archive.
    func close() {}

    /// The bytes, a part's at a time in pieces of at most this.
    static let pieceSize = 8 << 20

    /// The parts' bytes, for Disk's one writer.
    private struct Contents: ContentSource {
        let parts: MappedParts

        func write(_: Void, to output: inout FileOutput) async throws(EntryError<Never>) {
            var position = 0
            while position < parts.count {
                let run = parts.run(at: position..<min(position + pieceSize, parts.count))
                do throws(DiskError) { try await output.write(run.bytes) } catch { throw .disk(error) }
                position += run.range.count
            }
        }

        func release(_: Void) {}
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var destinationOptions = DestinationOptions()
        destinationOptions.existingItems = options.existingItems
        destinationOptions.quarantine = destination.options.quarantine
        let target = try rethrowing(as: { ArchiveError.disk($0) }) { () throws(DiskError) in try destination.reopened(with: destinationOptions) }
        defer { target.close() }
        var expected = ExpectedWork()
        expected.addEntry(fileBytes: UInt64(file.parts.count))
        options.disk.progress?.addExpected(expected)
        let name = Array(file.name.utf8), size = file.parts.count
        let report: ExtractionReport<Never>
        do throws(ExtractionError<DiskError, Never>) {
            report = try await Extraction.run(
                into: target, source: Contents(parts: file.parts), settings: options.disk.scheduled(for: expected, maximumWriters: 1)
            ) { (planner: inout Planner<Contents>) async throws(DiskError) in
                let entry = try EntryPath(validating: name.span.bytes)
                _ = try await planner.file(entry, size: size, contents: ())
            }
        } catch {
            switch error {
            case let .disk(error), let .plan(error): throw .disk(error)
            case let .source(impossible): switch impossible {}
            }
        }
        let failures = report.failures.map { failure in
            switch failure.error {
            case let .disk(error): ArchiveFailure(path: failure.path, error: .disk(error))
            }
        }
        return ArchiveSummary(report: report, failures: failures)
    }

    /// Reads nothing: there's nothing to check it against.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] { [] }

    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog(reservingCapacity: 1)
        catalog.adopt(options)
        catalog.append(
            name: Array(file.name.utf8), kind: .file, size: file.parts.count, storedSize: file.parts.count, modificationTime: nil, mode: nil,
            linkTarget: [UInt8]?.none, isEncrypted: false, location: ArchiveItem.Location(primary: 0)
        )
        return catalog
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { $0 }) {
            locations, begin, piece, end throws(ArchiveError) in
            guard let location = locations.first else { return false }
            switch begin(location) {
            case .stop: return true
            case .skipEntry: return end(location, .skipped) == .stop
            case .continue: break
            }
            let range = (request.range ?? 0..<file.parts.count).clamped(to: 0..<file.parts.count)
            var position = range.lowerBound
            while position < range.upperBound {
                if Task.isCancelled { throw .cancelled }
                let run = file.parts.run(at: position..<min(position + (1 << 20), range.upperBound))
                switch piece(run.bytes) {
                case .stop: return true
                case .skipEntry: return end(location, .skipped) == .stop
                case .continue: break
                }
                position += run.range.count
            }
            return end(location, options.verifies ? .noChecksum : .disabled) == .stop
        }
    }
}
