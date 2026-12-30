import ComposableArchitecture
import Disk
import Foundation
import NativeArchives

/// One archive being expanded: a row in the progress window.
///
/// Mounting starts the expansion; it ends with ``Action/expansionFinished(_:)``, which the parent (``Archiver``) acts on
/// and removes the row. Cancelling (the row's button, the prompt's, or the parent invoking ``State/cancel`` when the
/// app quits) cancels the expansion's task; the expander then removes what it staged and reports
/// ``ExpansionOutcome/cancelled``, so the row stays until nothing is left on disk.
///
/// An archive that needs a password or key reports ``ExpansionOutcome/needsCredential(_:)`` instead of expanding: the
/// row becomes a prompt (``State/credentialRequest``), and submitting starts the expansion again with what was entered.
/// A wrong one comes back as another request, marked as a retry. Cancelling the prompt ends the expansion as cancelled.
@Feature public struct Expansion {
    public struct State: Identifiable {
        public let id: UUID
        public let archive: URL
        /// The polled byte counter at the last ticks of the poll timer (see ``Throughput``).
        public var byteSamples: [Int] = []
        /// What the archive needs before it can be expanded: the row shows a field for it.
        public var credentialRequest: CredentialRequest?
        /// The prompt's field.
        public var credentialText = ""
        /// What's been entered so far, given to every attempt.
        public var credentials = ArchiveCredentials()
        /// Beside the archive, or staged for a preview or a drag.
        public var destination = ExpansionDestination.besideArchive
        public var isCancelling = false
        public var progress = ExpansionProgress()
        /// Only part of the archive, chosen in the inspector; `nil` expands all of it.
        public var selection: ExpansionSelection?
        /// Cancels the expansion, as the cancel button does: for the parent, when the app quits.
        @Trigger public var cancel
        @StoreTaskID public var expansion

        public var name: String { archive.lastPathComponent }

        /// For a Quick Look panel, not to keep.
        public var isPreview: Bool {
            if case .preview = destination { true } else { false }
        }

        /// Whether it's a file for the Quick Look panel of `inspector`.
        func isPreview(of inspector: UUID) -> Bool {
            if case .preview(_, inspector) = destination { true } else { false }
        }

        /// Bytes written to disk per second over the last ticks, once two readings exist.
        public var bytesPerSecond: Double? {
            ExtractionProgress.Rate.bytesPerSecond(samples: byteSamples, interval: Archiver.pollInterval)
        }
    }

    public enum Action {
        /// The row's cancel button, or the prompt's.
        case cancelButtonTapped
        case credentialRequested(CredentialRequest)
        case credentialSubmitButtonTapped
        case expansionFinished(ExpansionOutcome)
    }

    @FeatureEnvironment(\.archiveExpander) var archiveExpander

    public init() {}

    public var body: some Feature {
        Update { state, action in
            switch action {
            case .cancelButtonTapped:
                cancel(&state)

            case let .credentialRequested(request):
                state.byteSamples = []
                state.credentialRequest = request
                state.credentialText = ""
                state.progress = ExpansionProgress()

            case .credentialSubmitButtonTapped:
                guard let request = state.credentialRequest, !state.credentialText.isEmpty else { return }
                state.credentials[request.kind] = state.credentialText
                state.credentialRequest = nil
                state.credentialText = ""
                expand(state)

            case .expansionFinished:
                // Handled by the parent, which removes this row.
                break
            }
        }
        .onMount { state in
            expand(state)
        }
        .onTrigger(store.cancel) { state in
            cancel(&state)
        }
    }

    // MARK: Helpers

    /// Stops the expansion, once. A running one is cancelled through its task, and ends when the expander has cleaned
    /// up; behind a prompt nothing is running, so the prompt goes and the expansion ends as cancelled here.
    private func cancel(_ state: inout State) {
        guard !state.isCancelling else { return }
        state.isCancelling = true
        if state.credentialRequest != nil {
            state.credentialRequest = nil
            state.credentialText = ""
            store.addTask {
                try store.send(.expansionFinished(.cancelled))
            }
        } else {
            store.addTask {
                store.expansion.cancel()
            }
        }
    }

    /// Starts the expansion with what's been entered so far.
    private func expand(_ state: State) {
        let archive = state.archive
        let credentials = state.credentials
        let destination = state.destination
        let id = state.id
        let selection = state.selection
        // Explicitly user-initiated: the user opened it and is waiting. Inherited priority isn't enough (the live
        // expander also raises its own work and holds an activity against App Nap).
        store.addTask(id: state.expansion, priority: .userInitiated) {
            let outcome = await archiveExpander.expand(archive, id: id, credentials: credentials, selection: selection, to: destination)
            let action: Action = switch outcome {
            // (Cancelled as it asked: nobody wants the prompt.)
            case let .needsCredential(request): Task.isCancelled ? .expansionFinished(.cancelled) : .credentialRequested(request)
            case let outcome: .expansionFinished(outcome)
            }
            // A cancelled expansion reports its end too, which removes the row: without the shield, `send` throws from a
            // cancelled task.
            _ = try withTaskCancellationShield { try store.send(action) }
        }
    }
}

public extension Expansion.State {
    /// A row for `archive` (or `selection` of it), before anything has happened. (In an extension, so the memberwise
    /// initializer stays.)
    init(id: UUID, archive: URL, selection: ExpansionSelection? = nil, destination: ExpansionDestination = .besideArchive) {
        self.init(id: id, archive: archive, byteSamples: [], destination: destination, selection: selection)
    }
}

public extension Expansion.State.DebugSnapshot {
    /// A new row's snapshot, for tests' expectations. (The snapshot macro gives the struct only its memberwise
    /// initializer, which is internal.)
    init(id: UUID, archive: URL, selection: ExpansionSelection? = nil, destination: ExpansionDestination = .besideArchive) {
        self.init(id: id, archive: archive, byteSamples: [], destination: destination, selection: selection)
    }
}

// MARK: What the row shows

public extension Expansion.State {
    /// What's happening to the archive.
    var title: LocalizedStringResource {
        if isCancelling {
            .rowStopping(archive: name)
        } else if progress.isWaiting {
            .rowWaiting(archive: name)
        } else if progress.isFinishing {
            .rowFinishing(archive: name)
        } else if let selection, selection.itemCount == 1 {
            .rowExpandingItem(archive: name)
        } else if let selection {
            .rowExpandingItems(count: selection.itemCount, archive: name)
        } else {
            .rowExpanding(archive: name)
        }
    }

    /// Items written; how fast, bytes written to disk per second (see ``Throughput``), left out while nothing is being
    /// written; and the space APFS compression has saved so far (see ``SpaceSaving``), when it has. `nil` until anything
    /// is counted. Before the first entry is finished (an archive of one large file finishes none until its end), the
    /// rate alone.
    var caption: LocalizedStringResource? {
        let rate = progress.showsRate && !isCancelling ? bytesPerSecond.flatMap { Throughput.label(bytesPerSecond: $0) } : nil
        guard progress.entries > 0 else { return progress.bytes > 0 ? rate : nil }
        // The count stays a number in each pattern (a plural variation), not a string made here: it's formatted when
        // the caption is, in the caption's locale. The rate and the saving are already formatted for theirs.
        let items = progress.entries
        return switch (rate, progress.saving) {
        case let (rate?, saving?): .rowItemsRateSaving(items: items, rate: String(localized: rate), saving: String(localized: saving))
        case let (rate?, nil): .rowItemsRate(items: items, rate: String(localized: rate))
        case let (nil, saving?): .rowItemsSaving(items: items, saving: String(localized: saving))
        case (nil, nil): .rowItems(count: items)
        }
    }
}
