package import Disk

/// One format's extraction, listing, and verification behind ``Archive``: each format's adapter (`ZipReading`,
/// `RarReading`, …) holds its reader and maps its options, results, and errors to the archive layer's. ``Archive``'s
/// ``Archive/reading`` is the one switch over its ``Archive/Reader``; opening stays a switch on ``ArchiveFormat``
/// (``Archive/open(_:credentials:)``), since it takes credentials and makes the reader.
///
/// A new format adds its ``Archive/Reader`` case, its arm in ``Archive/reading``, an adapter, its arm in
/// ``Archive/open(_:credentials:)``, its ``ArchiveFormat``, and its ``ArchiveError`` case.
package protocol ArchiveReading: Sendable {
    /// The format, as detected (a tar or cpio inside a compressed file is that archive).
    var format: ArchiveFormat { get }

    /// Closes what the reader keeps open (the Apple formats' descriptor). Safe to call more than once.
    func close()

    /// Extracts everything into `destination`, with ``ArchiveOptions/disk`` as the format's Disk settings.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary

    /// Calls `body` with each entry, in archive order.
    @concurrent func list(options: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError)

    /// Reads everything and checks it, writing nothing: see ``Archive/verify(options:)``.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure]
}
