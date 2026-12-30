import Foundation
import Synchronization

// Items dragged from an inspector's outline to the Finder: what it's promised, and what the app keeps of a drag
// (``Archiver/State/drags``) until every promise has its item or an error.

/// The Finder asks for one item of a drag: a file or folder to be put at ``destination``.
public struct ItemPromise: Equatable, Sendable {
    /// The drag it belongs to, which is its extraction's id too.
    public let drag: UUID
    /// The inspector it was dragged from.
    public let inspector: UUID
    /// Everything dragged, whatever has been asked for so far: one extraction makes it all.
    public let nodes: [Int32]
    /// The one asked for.
    public let node: Int32
    /// Where it goes, name included.
    public let destination: URL
    /// Tells the Finder how it ended.
    public let reply: PromiseReply

    public init(drag: UUID, inspector: UUID, nodes: [Int32], node: Int32, destination: URL, reply: PromiseReply) {
        self.drag = drag
        self.inspector = inspector
        self.nodes = nodes
        self.node = node
        self.destination = destination
        self.reply = reply
    }
}

/// Why a promised item didn't come.
public enum PromiseFailure: Error, Equatable, Sendable {
    /// Stopped by the person, or the window or the app went.
    case cancelled
    case failed(String)

    /// The error as the Finder is given it.
    public var cocoaError: NSError {
        switch self {
        case .cancelled: CocoaError(.userCancelled) as NSError
        case let .failed(message): NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}

/// A promise's answer, given once: whoever answers first wins, and one that's dropped unanswered is answered as
/// cancelled, so the Finder never waits for something nobody works on.
public final class PromiseReply: Sendable, Equatable {
    private let answer: Mutex<(@Sendable (PromiseFailure?) -> Void)?>

    /// - Parameter answer: Called once, on any thread; `nil` when the item is there.
    public init(_ answer: @escaping @Sendable (PromiseFailure?) -> Void) {
        self.answer = Mutex(answer)
    }

    deinit {
        callAsFunction(.cancelled)
    }

    public func callAsFunction(_ failure: PromiseFailure?) {
        let answer = answer.withLock { answer in
            defer { answer = nil }
            return answer
        }
        answer?(failure)
    }

    public static func ==(a: PromiseReply, b: PromiseReply) -> Bool { a === b }
}

/// A drag the Finder has asked something of.
public struct ItemDrag: Equatable, Identifiable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// The items' extraction is being prepared or runs (``Archiver/State/expansions``, by this id).
        case extracting
        /// Extracted, in a hidden folder where they go: each moves out as it's asked for.
        case staged
        /// The extraction failed or was cancelled: whatever else is asked for gets this.
        case ended(PromiseFailure)
    }

    public let id: UUID
    public let archive: URL
    /// Where each item is in the staging folder.
    public var paths: [Int32: String] = [:]
    public var phase = Phase.extracting
    /// Items the Finder hasn't been given (or refused) yet, asked for or not.
    public var unanswered: Set<Int32>
    /// Promises being worked on.
    public var waiting: [ItemPromise] = []
    /// An alert has said that an item couldn't be moved: one is enough for a drag (a full or ejected volume fails them all).
    public var hasReportedFailure = false

    public init(
        id: UUID, archive: URL, unanswered: Set<Int32>, paths: [Int32: String] = [:], phase: Phase = .extracting, waiting: [ItemPromise] = [],
        hasReportedFailure: Bool = false
    ) {
        self.id = id
        self.archive = archive
        self.paths = paths
        self.phase = phase
        self.unanswered = unanswered
        self.waiting = waiting
        self.hasReportedFailure = hasReportedFailure
    }
}
