// What every archive format's extraction driver repeated around `Extraction.run`: a value per writer
// (`WriterLocal`), the totals given to the progress before anything is written (`ExpectedWork`), and the run's tail:
// the target closed on every path, Disk's errors and the format's composed into the format's own.

import Bytes

// MARK: - Per-writer values

/// One value per extraction writer, made on its first use and touched only by that writer: a decoder and its buffer,
/// for a ``ContentSource`` that decodes in ``ContentSource/write(_:to:)``.
///
/// Disk runs a writer's jobs one at a time, and ``FileOutput/writerIndex`` names the writer, so a writer's slot is
/// never used by two jobs at once: that guarantee is written down here, once, instead of in each source.
///
/// ```swift
/// struct DecodingSource: ContentSource {
///     let decoders: WriterLocal<Decoder>
///     init(writers: Int) { decoders = WriterLocal(writers: writers) { Decoder() } }
///     func write(_ contents: Entry, to output: inout FileOutput) async throws(EntryError<DecodingError>) {
///         let slot = decoders.slot(for: output)
///         try slot.value.decode(contents) …   // the writer's own decoder, made on its first file
///     }
/// }
/// ```
///
/// `Value` may be noncopyable: ``Slot/value`` is read and modified in place.
@safe
public final class WriterLocal<Value: ~Copyable>: @unchecked Sendable {
    // Unchecked: slot `index` is made and read only by writer `index` (Disk's guarantee: one job at a time per
    // writer index), so no two tasks touch one slot; the table itself never changes after `init`.

    /// A writer's box: its `value` is the writer's alone.
    public final class Slot: @unchecked Sendable {
        // Unchecked: reached only through ``WriterLocal/slot(for:)``, by the one writer it belongs to.

        /// The writer's value, made when the slot was.
        public var value: Value

        @export(implementation)
        init(_ value: consuming Value) {
            self.value = value
        }
    }

    /// One slot per writer, `nil` until its writer's first use.
    @export(implementation) let slots: UnsafeMutablePointer<Slot?>
    /// How many slots: the extraction's writers.
    public let writers: Int
    /// Makes a writer's value on its first use.
    @export(implementation) let make: @Sendable () -> Value

    /// A value for each of `writers` writers (``ExtractionSettings/writers``; at least 1), each made by `make` on that
    /// writer's first use.
    @export(implementation)
    public init(writers: Int, _ make: @escaping @Sendable () -> Value) {
        self.writers = max(1, writers)
        self.make = make
        // Unsafe: a raw allocation of the slots. Safe: owned by `self`, initialized here, freed in `deinit`.
        unsafe slots = .allocate(capacity: self.writers)
        // Unsafe: initializes them. Safe: all `writers` slots just allocated, to `nil`.
        unsafe slots.initialize(repeating: nil, count: self.writers)
    }

    deinit {
        // Unsafe: deinitializes and frees the slots. Safe: the `writers` slots `init` allocated and initialized (each
        // `nil` or a slot made since), once.
        unsafe slots.deinitialize(count: writers)
        unsafe slots.deallocate()
    }

    /// The slot of the writer writing `output` (``FileOutput/writerIndex``), its value made on the writer's first use.
    ///
    /// - Precondition: `output` belongs to an extraction with at most ``writers`` writers.
    @export(implementation) @inline(__always)
    public func slot(for output: borrowing FileOutput) -> Slot {
        slot(writer: output.writerIndex)
    }

    /// Writer `index`'s slot, its value made on first use. Only writer `index` may call this (a writer's own index:
    /// ``FileOutput/writerIndex``).
    ///
    /// - Precondition: `index` is in `0..<writers`.
    @export(implementation)
    public func slot(writer index: Int) -> Slot {
        precondition(index >= 0 && index < writers, "a writer index beyond the writers WriterLocal was made for")
        // Unsafe: reads slot `index` without a lock. Safe: within the slots (checked above); only writer `index`
        // reads or writes it, one job at a time (the type's contract).
        if let slot = unsafe slots[index] { return slot }
        let slot = Slot(make())
        // Unsafe: writes slot `index`. Safe: as above.
        unsafe slots[index] = slot
        return slot
    }
}

// MARK: - Expected work

/// The totals an extraction expects (``ExtractionProgress/addExpected(_:)``), counted from an archive's headers
/// before anything is written: entries, and file bytes summed with saturation (a damaged or hostile archive claims
/// sizes as large as it likes).
///
/// A file's bytes are its data and the resource fork its source writes (``FileOutput/writeResourceFork(_:)``): the
/// progress counts both, so a client adds the fork's size to the file's (`addEntry(fileBytes: data + fork)`). Forks given
/// as extended attributes aren't counted.
public struct ExpectedWork: Sendable, Hashable {
    /// Entries counted.
    public private(set) var entries = 0
    /// Their files' bytes, at most `Int.max`.
    public private(set) var bytes = 0

    // Out of line: once per entry of a header walk, before anything is extracted (and the setters are private).

    /// Nothing yet.
    public init() {}

    /// Counts an entry: a file with its size, or anything else with `nil` (directories and links count as entries,
    /// with no bytes). A file with a resource fork its source writes counts the fork in its size.
    public mutating func addEntry(fileBytes: UInt64?) {
        entries &+= 1
        guard let fileBytes else { return }
        bytes = bytes.addingSaturating(Int(clamping: fileBytes))
    }
}

public extension ExtractionProgress {
    /// Adds `work` to the totals (``addExpected(entries:bytes:)``).
    func addExpected(_ work: ExpectedWork) {
        addExpected(entries: work.entries, bytes: work.bytes)
    }
}

// MARK: - The run's tail

public extension EntryError {
    /// The failure as its format reports it: the source's own, or Disk's made one of the format's by `disk` (its
    /// `.disk(DiskError)` case).
    @export(implementation)
    func flattened(_ disk: (DiskError) -> SourceFailure) -> SourceFailure {
        switch self {
        case let .disk(error): disk(error)
        case let .source(error): error
        }
    }
}

public extension ExtractionReport where SourceFailure: DiskFailing {
    /// The format's failures from ``failures``: each one tagged with an index in `0..<count` (others are skipped),
    /// flattened to the format's error, made by `body`, which may skip one by returning `nil`.
    ///
    /// - Parameters:
    ///   - count: The archive's entry count: tags outside `0..<count` aren't entries.
    ///   - body: The format's failure for an entry's index, its path in the destination, and the error.
    /// - Returns: The failures in the order they failed.
    @export(implementation)
    func entryFailures<Failure>(
        count: Int, _ body: (_ index: Int, _ path: FilePath, _ error: SourceFailure) -> Failure?
    ) -> [Failure] {
        var mapped: [Failure] = []
        mapped.reserveCapacity(failures.count)
        for failure in failures where failure.tag >= 0 && failure.tag < count {
            if let made = body(failure.tag, FilePath(failure.path), failure.error.flattened(SourceFailure.init)) {
                mapped.append(made)
            }
        }
        return mapped
    }
}

public extension Extraction {
    /// ``run(into:source:settings:_:)`` for a format whose plan and source fail with one error type, the format's own:
    /// Disk's errors are made the format's by `disk`, and `target` is closed on every path (the run is the end of its
    /// use).
    ///
    /// ```swift
    /// let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: RarError.init) {
    ///     (planner: inout Planner<RarContentSource>) async throws(RarError) in …
    /// }
    /// ```
    ///
    /// - Returns: Counts and timings; failures (with ``ExtractionSettings/stopsOnFirstFailure`` off) are Disk's
    ///   ``EntryFailure``s, each made the format's with ``EntryError/flattened(_:)``.
    /// - Throws: `plan`'s error or the source's as thrown; Disk's (``DiskError/cancelled`` on cancellation) through
    ///   `disk`.
    @export(implementation) @concurrent @discardableResult
    static func run<Source: ContentSource>(
        into target: Destination, source: Source, settings: ExtractionSettings = .init(), mappingDisk disk: (DiskError) -> Source.Failure,
        _ plan: (inout Planner<Source>) async throws(Source.Failure) -> Void
    ) async throws(Source.Failure) -> ExtractionReport<Source.Failure> {
        defer { target.close() }
        do throws(ExtractionError<Source.Failure, Source.Failure>) {
            return try await run(into: target, source: source, settings: settings, plan)
        } catch {
            switch error {
            case let .plan(error), let .source(error): throw error
            case let .disk(error): throw disk(error)
            }
        }
    }
}
