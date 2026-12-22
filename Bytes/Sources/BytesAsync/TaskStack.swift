// A task's async frames come from its own stack allocator (the runtime's StackAllocator.h): a first slab of a few
// hundred bytes inside the task, then slabs of 1 KiB, each a malloc, or of the frame's size where that's more. A task a
// few calls deep in functions with large frames takes five to ten of them. The allocator keeps a slab that empties and
// takes the next frames from it while they fit, so one large slab, taken before the first deep call, is the only one.
// The runtime's own `swift_task_alloc` can't be called by name (the compiler reserves it), so an async function with a
// large frame takes the slab.

/// Reserves 8 KiB for the frames of the async functions the current task calls after this, in one malloc rather than
/// one for every KiB or large frame as the calls first deepen. Call it once, first thing in a child task that goes
/// several calls deep. Frames past the reservation take slabs of their own, as without it.
@inline(never)
public nonisolated(nonsending) func reserveTaskStack() async {
    // In the frame because it's read after the wait. (Zeroed: about 100 ns.)
    let frame = InlineArray<1024, UInt64>(repeating: 0)
    // A wait that's over before it starts, and calls nothing async: a callee's frame wouldn't fit after this one, and
    // would take a slab of its own.
    // Unsafe: an unchecked continuation. Safe: resumed exactly once, here.
    await unsafe withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in unsafe continuation.resume() }
    keep(frame)
}

/// A use of `frame` the optimizer can't see through.
@inline(never) @_optimize(none)
private func keep(_ frame: borrowing InlineArray<1024, UInt64>) {}
