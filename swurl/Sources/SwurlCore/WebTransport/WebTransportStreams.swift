internal import HTTP3
internal import WebTransport

/// A session's streams, each at a place that's its own until it's over.
struct WebTransportStreams: ~Copyable {
    struct Entry {
        var stream: WebTransportStream
        /// All that comes has come, read or not.
        var isFinished: Bool
        /// This end wants no more of it, but how much the server had sent isn't known yet.
        var isStopped = false
        /// Whether there may be more to read.
        var isReading: Bool { stream.isReceiving && !isStopped }
        /// The session's limit for data was in the way of a write.
        fileprivate(set) var awaitsData = false
    }

    private var entries: [Entry] = []
    private var free: [Int32] = []
    private var places: [UInt64: Int32] = [:]
    /// Whether some stream may wait for the session's limit.
    private var isDataAwaited = false

    func place(of id: HTTP3StreamID) -> Int? { places[id.rawValue].map(Int.init) }

    subscript(place: Int) -> Entry {
        @inline(__always) get { entries[place] }
        @inline(__always) _modify { yield &entries[place] }
    }

    mutating func insert(_ stream: WebTransportStream, isFinished: Bool = false) {
        let entry = Entry(stream: stream, isFinished: isFinished)
        if let place = free.popLast() {
            entries[Int(place)] = entry
            places[stream.id.rawValue] = place
        } else {
            places[stream.id.rawValue] = Int32(entries.count)
            entries.append(entry)
        }
    }

    /// Forgets a stream that's over both ways.
    mutating func removeIfOver(at place: Int) {
        let stream = entries[place].stream
        guard !stream.isSending, !stream.isReceiving else { return }
        places[stream.id.rawValue] = nil
        free.append(Int32(place))
    }

    /// The session's limit for data is in the way of a stream.
    mutating func awaitData(at place: Int) {
        entries[place].awaitsData = true
        isDataAwaited = true
    }

    /// Tells of the streams that waited for the session's limit, which don't any more.
    mutating func forEachAwaitingData(_ body: (HTTP3StreamID) -> Void) {
        guard isDataAwaited else { return }
        isDataAwaited = false
        for place in places.values.map(Int.init) where entries[place].awaitsData {
            entries[place].awaitsData = false
            body(entries[place].stream.id)
        }
    }
}
