public import Darwin

/// A thread of its own for work that blocks, joined at its end.
///
/// ```swift
/// guard let worker = JoinableThread({ copy(from: socket) }) else { … }
/// …
/// worker.join()
/// ```
@safe
public struct JoinableThread: ~Copyable {
    private let thread: pthread_t

    /// Starts a thread that runs `body`.
    ///
    /// - Parameters:
    ///   - quality: What the scheduler makes of it: the cores it's put on, and how soon.
    ///   - stackByteCount: The stack's size, a multiple of the page size; `nil` for the system's 512 KB.
    /// - Returns: `nil` when the process can't have another thread.
    public init?(quality: qos_class_t = QOS_CLASS_UNSPECIFIED, stackByteCount: Int? = nil, _ body: sending @escaping () -> Void) {
        guard let thread = unsafe start(quality, stackByteCount, isDetached: false, body) else { return nil }
        unsafe self.thread = thread
    }

    /// Waits for its end.
    public consuming func join() {
        // Unsafe: C's reference to the thread. Safe: it's joinable, and this value, used up here, is the only one that has it.
        _ = unsafe pthread_join(thread, nil)
    }
}

/// Starts a thread nobody waits for.
///
/// - Returns: Whether there is one; without, `body` was let go unrun.
@discardableResult
public func startDetachedThread(quality: qos_class_t = QOS_CLASS_UNSPECIFIED, stackByteCount: Int? = nil, _ body: sending @escaping () -> Void) -> Bool {
    unsafe start(quality, stackByteCount, isDetached: true, body) != nil
}

/// A closure on its way to a thread.
private final class Body {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

private func start(_ quality: qos_class_t, _ stackByteCount: Int?, isDetached: Bool, _ body: @escaping () -> Void) -> pthread_t? {
    // Unsafe: C's attributes. Safe: they're made, used, and ended here.
    var attributes = pthread_attr_t()
    unsafe pthread_attr_init(&attributes)
    defer { unsafe pthread_attr_destroy(&attributes) }
    if isDetached { unsafe pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED) }
    if quality != QOS_CLASS_UNSPECIFIED { unsafe pthread_attr_set_qos_class_np(&attributes, quality, 0) }
    if let stackByteCount { unsafe pthread_attr_setstacksize(&attributes, stackByteCount) }
    var thread: pthread_t?
    // Unsafe: hands the thread a retained reference. Safe: it takes the reference back exactly once, or this does when there's no thread.
    let context = unsafe Unmanaged.passRetained(Body(body))
    let failed = unsafe pthread_create(&thread, &attributes, { context in
        unsafe Unmanaged<Body>.fromOpaque(context).takeRetainedValue().run()
        return nil
    }, context.toOpaque())
    guard failed == 0 else {
        unsafe context.release()
        return nil
    }
    return unsafe thread
}
