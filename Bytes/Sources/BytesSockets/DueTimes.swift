/// Which descriptor is to be looked at when, the earliest first: a heap in which each has one entry at most, found by its number.
///
/// So there's never more than one for each that's watched, however often times change, and one that's watched no longer leaves nothing behind.
package struct DueTimes {
    private struct Entry {
        var time: UInt64, descriptor: Int32
    }

    /// Each entry's time is at most that of the two after it, at 2n + 1 and 2n + 2.
    private var entries: [Entry] = []
    /// Where each descriptor's is; -1 for none.
    private var places: [Int32] = []

    package init() {}

    package var count: Int { entries.count }
    /// The earliest time; `.max` for none.
    package var next: UInt64 { entries.first?.time ?? .max }

    /// Has a descriptor looked at at `time` at the latest: an earlier time that's there already stays.
    ///
    /// - Returns: Whether that's earlier than any was.
    package mutating func look(at time: UInt64, for descriptor: Int32) -> Bool {
        guard time != .max else { return false }
        let index = Int(descriptor), isFirst = time < next
        if index >= places.count { places.append(contentsOf: repeatElement(-1, count: max(index + 1 - places.count, places.count))) }
        let place = Int(places[index])
        if place < 0 {
            entries.append(Entry(time: time, descriptor: descriptor))
            rise(from: entries.count - 1)
        } else if time < entries[place].time {
            entries[place].time = time
            rise(from: place)
        }
        return isFirst
    }

    /// Forgets a descriptor's time, if it has one.
    package mutating func remove(_ descriptor: Int32) {
        guard Int(descriptor) < places.count, case let place = Int(places[Int(descriptor)]), place >= 0 else { return }
        remove(at: place)
    }

    /// Takes the earliest, if its time has come.
    package mutating func takeFirst(at time: UInt64) -> Int32? {
        guard let first = entries.first, first.time <= time else { return nil }
        remove(at: 0)
        return first.descriptor
    }

    private mutating func remove(at place: Int) {
        places[Int(entries[place].descriptor)] = -1
        let last = entries.removeLast()
        guard place < entries.count else { return }
        // The last one takes its place, and goes from there to where it belongs: one of the two does nothing.
        entries[place] = last
        sink(from: place)
        rise(from: Int(places[Int(last.descriptor)]))
    }

    /// Moves an entry forwards, before all that are later.
    private mutating func rise(from place: Int) {
        let entry = entries[place]
        var place = place
        while place > 0, case let parent = (place - 1) / 2, entries[parent].time > entry.time {
            put(entries[parent], at: place)
            place = parent
        }
        put(entry, at: place)
    }

    /// Moves an entry backwards, behind all that are earlier.
    private mutating func sink(from place: Int) {
        let entry = entries[place]
        var place = place
        while case var child = 2 * place + 1, child < entries.count {
            if child + 1 < entries.count, entries[child + 1].time < entries[child].time { child += 1 }
            guard entries[child].time < entry.time else { break }
            put(entries[child], at: place)
            place = child
        }
        put(entry, at: place)
    }

    private mutating func put(_ entry: Entry, at place: Int) {
        entries[place] = entry
        places[Int(entry.descriptor)] = Int32(truncatingIfNeeded: place)
    }
}
