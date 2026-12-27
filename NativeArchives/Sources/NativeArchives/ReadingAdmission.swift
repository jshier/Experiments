import Bytes
import BytesAsync
package import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How many archives are read at once when nothing is written (`unwrap test A B C…`): small ones side by side, one that fills the
/// machine by itself. ``ExpansionAdmission``'s counterpart, whose limits are the volume's; here they are:
/// - **Cores**: the machine's (or `--decoders`), in shares. An archive takes them before it's opened, by its size on disk: one, and
///   another for every ``bytesPerShare``; a large one, or a set of volumes (whose files are all open at once), takes them all.
///   Granted in the order asked for, so a large archive isn't passed by the small ones after it, and no more archives are
///   open than there are shares.
/// - **Memory**: once it's open and its format known, what its decoding may take, within half of the machine's
///   (``ExpansionAdmission``'s rule, one at least). A small archive can ask for a large window.
///
/// An archive's own limits (its decoders, window, and dictionary) stay what they are when it's read alone: one that passes
/// alone passes in company.
package final class ReadingAdmission: Sendable {
    /// The bytes on disk that count as work for one more core. Cabinets, tarballs, and the like of a few MB are one core's work, or
    /// a few milliseconds of every core's.
    package static let bytesPerShare = 16 << 20

    /// How many shares there are.
    package let shares: Int
    private let options: ArchiveOptions
    private let cores: AsyncByteBudget
    private let memory: ExpansionAdmission

    /// For archives read with `options`.
    package init(options: ArchiveOptions) {
        self.options = options
        shares = max(1, min(options.resources.cores, options.verificationWorkers))
        cores = AsyncByteBudget(capacity: shares)
        var configuration = ExpansionAdmission.Configuration()
        configuration.memory = options.resources.memory / 2
        // Only memory is asked for: what it frees is the only news.
        configuration.ticks = false
        memory = ExpansionAdmission(configuration: configuration)
    }

    /// Waits until the archive at `path` may be opened, behind those asked about before it. Not cancellable: those end when
    /// they're cancelled.
    ///
    /// - Returns: The shares it holds, for ``release(_:)`` once it's closed.
    package func admit(_ path: FilePath) async -> Int {
        let taken = share(of: path)
        _ = await cores.acquire(bytes: taken) // (Never closed.)
        return taken
    }

    package func release(_ shares: Int) {
        cores.release(shares)
    }

    /// The shares the archive at `path` takes.
    package func share(of path: FilePath) -> Int {
        if ArchiveVolumeSet.isVolume(path) { return shares }
        var info = stat()
        // Unsafe: the path's C string, to `stat` with the local it fills. Safe: valid for the call. (One that isn't there is
        // reported when it's opened.)
        guard unsafe path.withPlatformString({ unsafe stat($0, &info) }) == 0 else { return 1 }
        return min(shares, 1 + Int(info.st_size) / Self.bytesPerShare)
    }

    /// Runs `body`, which reads `archive`, once there's memory for it.
    ///
    /// - Throws: ``ArchiveError/cancelled`` when cancelled while waiting, or `body`'s.
    package func withMemory<R>(for archive: Archive, _ body: () async throws(ArchiveError) -> R) async throws(ArchiveError) -> R {
        let ticket: ExpansionAdmission.Ticket
        do throws(CancellationError) {
            ticket = try await memory.admit(container: nil, estimate: Self.estimate(for: archive, options: options))
        } catch {
            throw .cancelled
        }
        defer { memory.release(ticket) }
        return try await body()
    }

    /// What reading `archive` may take, roughly: its format's decoding memory, and for formats with windows as large as
    /// their streams ask for, the dictionaries' budget at least.
    static func estimate(for archive: Archive, options: ArchiveOptions) -> Int {
        let decoding = ExpansionAdmission.decodingEstimate(for: archive, options: options)
        return switch archive.format {
        case .lha, .tnef, .cabinet, .stuffIt, .macEncoded, .splitFile: decoding
        default: max(decoding, options.resources.dictionaryMemory)
        }
    }
}
