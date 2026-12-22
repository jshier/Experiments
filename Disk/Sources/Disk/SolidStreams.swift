public import BytesAsync

public extension FileOutput {
    /// Writes a file of a solid stream from its table's chunks as they're decoded, each given back once it's written.
    ///
    /// The source calls ``BytesAsync/SolidStreamTable/releaseAll(_:)`` in its ``ContentSource/release(_:)``, whatever happens here.
    ///
    /// - Parameters:
    ///   - file: The file's place in the table.
    ///   - table: Its stream's.
    ///   - check: Called with each piece just before it's written (a checksum's updates).
    /// - Throws: ``EntryError/source(_:)`` where the stream broke before the file's end; ``EntryError/disk(_:)`` from writing.
    mutating func write<Failure: Error>(
        _ file: Int, of table: SolidStreamTable<Failure>, checking check: (RawSpan) -> Void = { _ in }
    ) async throws(EntryError<Failure>) {
        let range = table.files[file]
        guard !range.isEmpty else { return }
        for chunk in table.chunk(containing: range.lowerBound)...table.chunk(containing: range.upperBound - 1) {
            switch await table.wait(for: chunk, file: file) {
            case let .failed(error):
                throw .source(error)
            case let .buffer(buffer):
                let bytes = table.bytes(of: file, in: chunk, buffer)
                check(bytes)
                do throws(DiskError) {
                    try await write(bytes)
                } catch {
                    throw .disk(error)
                }
                table.release(file, through: chunk)
            }
        }
    }
}
