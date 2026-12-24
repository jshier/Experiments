import SwurlCore
import Testing

struct EventQueueTests {
    /// A connection can be made before the client first waits: the wake that says so must not be lost.
    @Test func aWakeBeforeTheFirstWait() {
        guard var queue = EventQueue() else {
            Issue.record("no descriptor left")
            return
        }
        queue.waker.wake()
        #expect(queue.wait(until: Deadline(time: 0)) == 1)
        guard case .woken = queue.event(at: 0) else {
            Issue.record("not woken")
            return
        }
        // Once each.
        #expect(queue.wait(until: Deadline(time: 0)) == 0)
    }
}
