public import BytesAsync

// Workers started as their work arrives. A producer that doesn't know how many jobs it has (a `.zst` or `.lz4` file it
// reads rather than maps, a `.bz2` file's blocks found by scanning, a `pbz` stream in AEA segments) starts a worker per
// job it queues, up to a limit, rather than the limit up front: workers are sized by the work. Each worker started
// without a job to take was ~6 mallocs and 8–10 µs of CPU, ~30 of them on a two-unit stream with 32 cores asked for
// (Writeups/R3-Second-Pass-Plan-2026-12-21.md). `ParallelStreamSource` and `ParallelBlockDecoder`'s framed streams use
// it; the block decoder's code is inlinable, hence the attributes.

/// Jobs whose workers start as the jobs are queued: one per job, up to ``workerLimit``. It has no push of its own: jobs
/// go in through ``WorkerStarts/push(_:to:_:)``, which starts the worker the job needs once it's queued, so no job
/// stays queued without a worker to take it. A value: the queue is the shared part (as a class it was a malloc a stream).
@usableFromInline
package struct StartedJobs<Job: Sendable>: Sendable {
    /// The most workers started.
    @usableFromInline package let workerLimit: Int
    /// Internal rather than private: the inlinable members read it. Only ``WorkerStarts/push(_:to:_:)`` pushes.
    @usableFromInline let queue: AsyncQueue<Job>

    /// - Parameters:
    ///   - capacity: Jobs queued at most (a push waits for room): at least `workerLimit`, so a push made while fewer
    ///     workers run than the limit never waits (see ``WorkerStarts/push(_:to:_:)``).
    ///   - workerLimit: The most workers started, each waiting in ``pop()`` at most once at a time.
    @inlinable
    package init(capacity: Int, workerLimit: Int) {
        precondition(capacity >= workerLimit, "StartedJobs: room for a job per worker")
        self.workerLimit = workerLimit
        queue = AsyncQueue(capacity: capacity, waiters: workerLimit)
    }

    /// The next job in the order queued, or `nil` once the queue is closed and empty (a closed queue still hands out
    /// what it holds). Always inlined, as `close()` and the push: no generic layer of their own between the caller and
    /// the queue (out of line they were calls of their own into the queue's unspecialized code, passing metadata).
    @inlinable @inline(__always)
    package nonisolated(nonsending) func pop() async -> Job? {
        await queue.pop()
    }

    /// Ends the queue: a push returns `false`, a pop `nil` once the queue is empty.
    @inlinable @inline(__always)
    package func close() {
        queue.close()
    }

    /// Takes every job still queued, in order, without waiting (jobs that hold resources give them back).
    @inlinable
    package func drain(_ body: (Job) -> Void) {
        queue.drain(body)
    }
}

/// A producer's count of the workers it started: a local of the task that runs the producer, read once the workers'
/// group has ended (no other task sees it).
@usableFromInline
package struct WorkerStarts: ~Copyable {
    /// Workers started so far (only ``push(_:to:_:)`` counts them: settable in the package because inlinable code can't
    /// use a narrower setter).
    @usableFromInline package var started = 0
    /// Every worker's work, one closure (`ChildTaskBody`).
    @usableFromInline let worker: ChildTaskBody

    @inlinable
    package init(_ worker: @escaping ChildTaskBody) {
        self.worker = worker
    }

    /// Queues `job`, then starts a worker in `group`: one per job queued, up to the queue's `workerLimit`
    /// (counting workers started, not running: none is replaced, since workers end only when the stream does). Returns `false` when the queue is closed: the job isn't queued and no worker starts (none starts
    /// after the queue closed).
    ///
    /// Pushing first doesn't wait for a worker that isn't there yet: while fewer than the limit run, every job pushed
    /// started one, so the queue holds fewer jobs than the limit, which its capacity is at least.
    @inlinable @inline(__always)
    package nonisolated(nonsending) mutating func push<Job: Sendable>(
        _ job: Job, to jobs: StartedJobs<Job>, _ group: inout ThrowingDiscardingTaskGroup<any Error>
    ) async -> Bool {
        guard await jobs.queue.push(job) else { return false }
        if started < jobs.workerLimit {
            group.addTask(operation: worker)
            started += 1
        }
        return true
    }
}
