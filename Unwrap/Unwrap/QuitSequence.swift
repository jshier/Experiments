import ComposableArchitecture
import Observation

/// Quitting: every expansion is stopped, what they staged is removed, and only then does AppKit hear that the app may go.
///
/// An archive opened meanwhile (AppKit still delivers them) isn't lost: it's expanded, and quitting waits for it. But one that
/// can't even start, its server not answering, is given up after ``patience``: the app can always quit.
@MainActor
public final class QuitSequence {
    /// How long an archive opened while quitting may go unanswered, once nothing is expanding.
    public static let patience: Duration = .seconds(5)

    /// Set from the first ask to the end of the process.
    public private(set) var isUnderWay = false
    private let store: StoreOf<Archiver>
    private let clock: any Clock<Duration>
    /// Waits for removals and prunes the journal, off the main actor.
    private let cleanUp: @MainActor () async -> Void

    public init(store: StoreOf<Archiver>, clock: any Clock<Duration> = ContinuousClock(), cleanUp: @escaping @MainActor () async -> Void) {
        self.store = store
        self.clock = clock
        self.cleanUp = cleanUp
    }

    /// Calls `terminate`, unless quitting is under way: AppKit takes a second `terminate` while it waits for the first's
    /// reply as leave to quit at once, without asking (a quit Apple event waits its turn; both measured 2026-12-22, macOS
    /// 27.3).
    public func request(_ terminate: () -> Void) {
        guard !isUnderWay else { return }
        terminate()
    }

    /// Stops what's running, and calls `reply` when nothing is left to wait for.
    public func begin(reply: @escaping @MainActor () -> Void) {
        isUnderWay = true
        if !isDone || !store.inspectors.isEmpty || !store.drags.isEmpty { store.send(.quitRequested) }
        Task {
            repeat {
                await settle()
                await cleanUp()
                // Something was opened during that.
            } while !isDone
            reply()
        }
    }

    /// Waits until nothing is waiting or expanding.
    private func settle() async {
        let givingUp = Task {
            while !Task.isCancelled {
                for await isOnlyAsking in Observations({ [self] in isOnlyAsking }) where isOnlyAsking { break }
                let first = store.openRequests.first?.id
                guard await (try? clock.sleep(for: Self.patience)) != nil else { return }
                // Drops the requests, and stops nothing else: nothing is expanding.
                if isOnlyAsking, store.openRequests.first?.id == first { store.send(.quitRequested) }
            }
        }
        for await isDone in Observations({ [self] in isDone }) where isDone { break }
        givingUp.cancel()
    }

    /// A promise being kept counts: the Finder hears how it ended before the app goes.
    private var isDone: Bool { store.openRequests.isEmpty && store.expansions.isEmpty && store.drags.allSatisfy(\.waiting.isEmpty) }
    private var isOnlyAsking: Bool { !store.openRequests.isEmpty && store.expansions.isEmpty }
}
