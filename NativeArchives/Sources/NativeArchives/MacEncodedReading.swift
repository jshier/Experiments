import Disk
import NativeMacEncodings

/// The classic Mac encodings behind ``ArchiveReading``: NativeMacEncodings' file (MacBinary, BinHex, uuencode,
/// AppleSingle).
struct MacEncodedReading: ArchiveReading {
    let file: MacEncodedFile

    var format: ArchiveFormat { .macEncoded(file.format) }

    func close() {
        file.close()
    }

    /// Its report as the summary: the files' data forks as its bytes (resource forks are attributes).
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var macOptions = MacEncodingOptions()
        macOptions.disk = options.disk
        macOptions.existingItems = options.existingItems
        macOptions.archiveUtility = options.archiveUtility
        let result: MacEncodingSummary
        do throws(MacEncodingError) {
            result = try await file.extract(into: destination, options: macOptions)
        } catch {
            throw .macEncoding(error)
        }
        let failures = result.report.failures.map { failure in
            switch failure.error {
            case let .disk(error): ArchiveFailure(path: failure.path, error: .disk(error))
            }
        }
        var summary = ArchiveSummary(report: result.report, failures: failures)
        summary.entries = result.report.files
        summary.fileBytes = result.dataForkBytes
        return summary
    }

    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        for item in file.files {
            body(ArchiveEntry(
                path: item.name, kind: .file, size: item.dataForkSize ?? 0, linkTarget: nil, modificationTime: item.modificationDate
            ))
        }
    }

    /// The first failure is thrown.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(MacEncodingError) {
            _ = try await file.verify()
        } catch {
            throw .macEncoding(error)
        }
        return []
    }
}
