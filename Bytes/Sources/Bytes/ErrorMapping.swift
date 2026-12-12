// Typed errors from one layer reported as another's: a parser's `BytesError`s as a format's own error, a file
// system's `DiskError`s as an extraction's. A `do throws(E) { … } catch { throw map(error) }` around every call says
// the same thing each time; `rethrowing(as:_:)` says it once per call site.

/// Runs `body` and throws what it throws mapped through `transform`: a region of code whose errors are another layer's.
///
/// ```swift
/// let header = try rethrowing(as: RarError.header) { () throws(BytesError) in
///     try reader.read(Header.self)
/// }
/// try rethrowing(as: RarError.init) { () throws(DiskError) in
///     try planner.directory(path, metadata: metadata, tag: tag)
/// }
/// ```
///
/// Annotate the closure's error type, as in the examples: unannotated, a closure that throws is inferred to throw
/// `any Error`, and isn't inlined.
///
/// `transform` runs only on the error path, after `body` has returned, so it may read what `body` mutated, such as a
/// parser's position, without an exclusivity conflict. Write it as a closure for that (`as: { malformed($0) }`): a
/// struct's method named on its own (`as: malformed`) is bound to a copy of `self` made where it's written, before
/// `body` runs, and sees the state from before.
///
/// - Parameters:
///   - transform: Maps `body`'s error to the one thrown, such as an enum case or an initializer.
///   - body: The region whose errors are mapped.
/// - Returns: What `body` returns.
/// - Throws: `transform` of what `body` throws.
@export(implementation) @inline(__always)
public func rethrowing<R: ~Copyable, Failure: Error, Mapped: Error>(
    as transform: (Failure) -> Mapped, _ body: () throws(Failure) -> R
) throws(Mapped) -> R {
    do throws(Failure) {
        return try body()
    } catch {
        throw transform(error)
    }
}

/// Runs the asynchronous `body` and throws what it throws mapped through `transform`: ``rethrowing(as:_:)`` for a
/// region that suspends.
///
/// ```swift
/// let summary = try await rethrowingAsync(as: SevenZipError.init) { () throws(DiskError) in
///     try await Extraction.run(into: target, source: source, settings: settings, plan)
/// }
/// ```
///
/// A name of its own rather than an `async` overload: Swift 6.4 finds a call with a closure that names its error
/// type ambiguous between a synchronous function and an `async` one of the same name.
///
/// - Parameters:
///   - transform: Maps `body`'s error to the one thrown.
///   - body: The region whose errors are mapped, on the caller's executor.
/// - Returns: What `body` returns.
/// - Throws: `transform` of what `body` throws.
@export(implementation) @inline(__always)
public nonisolated(nonsending) func rethrowingAsync<R: ~Copyable, Failure: Error, Mapped: Error>(
    as transform: (Failure) -> Mapped, _ body: nonisolated(nonsending) () async throws(Failure) -> R
) async throws(Mapped) -> R {
    do throws(Failure) {
        return try await body()
    } catch {
        throw transform(error)
    }
}
