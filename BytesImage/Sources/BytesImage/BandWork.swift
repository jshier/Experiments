//
//  BandWork.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression
import Dispatch
import Synchronization

/// An image's bands: read, filtered, and compressed by several threads, each a band at a time, and given out in order.
///
/// A band is a chunk (`IDAT`) of the file, all but its place made by one thread: rows, the 32 KB before them filtered again for matches, the checksums. It's put into one of a few slots. Whoever has put
/// the next one there gives it out, and those after it that are ready; so nobody waits, but for a slot, if all are full because the next band isn't ready: that one is being made then, by a
/// thread that's running, so any number of threads will do, one included.
final class BandWork: @unchecked Sendable {
    // Unsafe (`@unchecked Sendable`): lanes are used by one thread each; slots by the one that has claimed the band, then by the one that gives out; which these are is decided under the lock.

    /// Bytes around a band's data: length and type of the chunk, zlib's header, and the two checksums; an empty block.
    static var frameByteCount: Int { 8 &+ 2 &+ 8 }

    /// What there is to do. Its addresses are valid until ``run(_:_:)`` returns.
    @safe struct Job: @unchecked Sendable {
        let source: UnsafeRawPointer
        let stride: Int
        let height: Int
        let reader: RowReader
        let colors: UnsafeMutableRawPointer?
        let compression: PNGEncoder.Compression
        /// Whether pixels are looked up in ``colors``: their rows aren't filtered.
        let isLookup: Bool
        /// Bytes of a filtered row, with its filter's.
        let step: Int
        let rowsPerBand: Int
        let bandCount: Int
        /// Rows before a band that its matches may reach.
        let historyRowCount: Int
        let signal: StopSignal?

        init(
            source: UnsafeRawPointer, stride: Int, height: Int, reader: RowReader, colors: UnsafeMutableRawPointer?, compression: PNGEncoder.Compression, isLookup: Bool,
            bandByteCount: Int, signal: StopSignal?
        ) {
            unsafe self.source = source
            self.stride = stride
            self.height = height
            self.reader = reader
            unsafe self.colors = colors
            self.compression = compression
            self.isLookup = isLookup
            self.signal = signal
            step = reader.byteCount &+ 1
            rowsPerBand = PNGEncoder.rowsPerBand(bandByteCount, step)
            bandCount = (height &- 1) / rowsPerBand &+ 1
            historyRowCount = if case .level = compression, bandCount > 1 { min(height, (32768 &+ step &- 1) / step) } else { 0 }
        }

        var mostRowCount: Int { min(height, rowsPerBand) }

        /// Where things are in a lane's storage: two lines and one for pixels before their bytes are moved, tables, and the filtered rows.
        var lineByteCount: Int { (max(reader.byteCount, reader.width &* reader.sourcePixelByteCount) &+ RowFilters.lead &+ RowReader.slack &+ 127) & ~63 }
        var tablesOffset: Int { 3 &* lineByteCount }
        var rowsOffset: Int { (tablesOffset &+ RunCoder.tableByteCount &+ 63) & ~63 }
        var laneByteCount: Int { rowsOffset &+ (historyRowCount &+ mostRowCount) &* step &+ 64 }
        var slotByteCount: Int {
            let count = mostRowCount &* step
            let most = if case .level = compression { DeflatePieceEncoder.maximumCompressedSize(forByteCount: count) } else {
                max(RunCoder.maximumByteCount(count), RunCoder.storedByteCount(count))
            }
            return (most &+ BandWork.frameByteCount &+ 127) & ~63
        }
    }

    private final class Lane {
        var storage: RawStorage?
        var deflate: DeflatePieceEncoder?
    }

    private struct Slot {
        /// The band that's ready in it, or -1.
        var band = -1
        var byteCount = 0
        var adler: UInt32 = 1
        /// The chunk's checksum so far: the last band's doesn't have the end of it yet.
        var checksum: UInt32 = 0
        var length = 0
    }

    private struct State: ~Copyable {
        var claimed = 0
        var given = 0
        var isGiving = false
        var waiting = 0
        var error: BytesError?
        var adler: UInt32 = 1
        var slots: [Slot]
    }

    private let lanes: [Lane]
    private let state: Mutex<State>
    private var slots: RawStorage?
    private let slotCount: Int
    /// Where threads wait for a slot, as many signals as ``State/waiting`` said.
    private let room = DispatchSemaphore(value: 0)
    /// For tests: runs the lanes, on threads that are sure to be there, instead of Dispatch, which may have none to spare.
    var runsLanes: ((_ count: Int, _ lane: @Sendable (Int) -> Void) -> Void)?

    init(lanes: Int) {
        self.lanes = (0..<lanes).map { _ in Lane() }
        slotCount = lanes == 1 ? 1 : lanes &+ max(2, lanes / 2)
        state = Mutex(State(slots: [Slot](repeating: Slot(), count: slotCount)))
    }

    func releaseMemory() {
        slots = nil
        for lane in lanes {
            lane.storage = nil
            lane.deflate = nil
        }
    }

    /// The closure that gets the chunks, for other threads: one calls it at a time, and sees what the last one did, as both have held the lock.
    private struct Consumer: @unchecked Sendable {
        let consume: (RawSpan) throws(BytesError) -> Void
    }

    /// Makes all bands, and gives each to `write`.
    @unsafe
    func run(_ job: Job, _ write: (RawSpan) throws(BytesError) -> Void) throws(BytesError) {
        // A chunk has at most 2^31 - 1 bytes.
        guard job.slotByteCount < 1 << 31 else { throw .limitExceeded }
        let (count, slotCount) = (min(lanes.count, job.bandCount), min(slotCount, job.bandCount))
        let slots = PNGDecoder.storage(&slots, slotCount &* job.slotByteCount)
        // For every lane, though some may come too late for a band: the next image of this size finds it all there.
        for lane in lanes.prefix(count) {
            _ = PNGDecoder.storage(&lane.storage, job.laneByteCount)
            if case let .level(level) = job.compression, lane.deflate == nil { lane.deflate = DeflatePieceEncoder(level: level) }
        }
        state.withLock { state in
            (state.claimed, state.given, state.isGiving, state.waiting, state.error, state.adler) = (0, 0, false, 0, nil, 1)
            for index in state.slots.indices { state.slots[index].band = -1 }
        }
        if count == 1 {
            work(lanes[0], job, slots, slotCount, write)
        } else {
            withoutActuallyEscaping(write) { write in
                let consumer = Consumer(consume: write)
                if let runsLanes {
                    runsLanes(count) { self.work(self.lanes[$0], job, slots, slotCount, consumer.consume) }
                } else {
                    DispatchQueue.concurrentPerform(iterations: count) { self.work(self.lanes[$0], job, slots, slotCount, consumer.consume) }
                }
            }
        }
        if let error = state.withLock({ $0.error }) { throw error }
    }

    private enum Claim { case band(Int), wait, done }

    private func work(_ lane: Lane, _ job: Job, _ slots: RawStorage, _ slotCount: Int, _ write: (RawSpan) throws(BytesError) -> Void) {
        while true {
            let claim = state.withLock { state -> Claim in
                guard state.error == nil, state.claimed < job.bandCount else { return .done }
                guard state.claimed < state.given &+ slotCount else {
                    state.waiting &+= 1
                    return .wait
                }
                state.claimed &+= 1
                return .band(state.claimed &- 1)
            }
            switch claim {
            case .done: return
            case .wait: room.wait()
            case let .band(band):
                let place = band % slotCount
                // Unsafe: an address in the storage. Safe: the slot is this thread's until the band is ready.
                let slot = unsafe slots.pointer(place &* job.slotByteCount)
                guard let made = unsafe make(band, lane, job, into: slot) else { return fail(.insufficientData) }
                let isGiving = state.withLock { state in
                    state.slots[place] = made
                    guard !state.isGiving, state.given == band, state.error == nil else { return false }
                    state.isGiving = true
                    return true
                }
                if isGiving { give(from: band, job, slots, slotCount, write) }
            }
        }
    }

    /// Gives out a band that's ready, and those after it, as long as they are.
    private func give(from first: Int, _ job: Job, _ slots: RawStorage, _ slotCount: Int, _ write: (RawSpan) throws(BytesError) -> Void) {
        var band = first
        while true {
            let place = band % slotCount
            let isLast = band == job.bandCount &- 1
            var (made, adler) = state.withLock { state in
                let made = state.slots[place]
                state.adler = band == 0 ? made.adler : Adler32.combine(state.adler, made.adler, secondLength: made.length)
                return (made, state.adler)
            }
            // Unsafe: addresses in the storage. Safe: the slot is this thread's until it's given, and has room for the checksums (`frameByteCount`).
            let slot = unsafe slots.pointer(place &* job.slotByteCount)
            if isLast {
                // The end of zlib's stream is the checksum of all bands: so the chunk gets longer, and its checksum with it.
                unsafe slot.storeBytes(of: adler.bigEndian, toByteOffset: made.byteCount, as: UInt32.self)
                let checksum = unsafe CRC32.checksum(RawSpan(_unsafeStart: slot + made.byteCount, byteCount: 4), continuing: made.checksum)
                made.byteCount &+= 4
                unsafe slot.storeBytes(of: checksum.bigEndian, toByteOffset: made.byteCount, as: UInt32.self)
                unsafe slot.storeBytes(of: UInt32(made.byteCount &- 8).bigEndian, as: UInt32.self)
                made.byteCount &+= 4
            }
            do throws(BytesError) {
                try write(unsafe RawSpan(_unsafeStart: slot, byteCount: made.byteCount))
            } catch {
                return fail(error)
            }
            let next = state.withLock { state -> (goesOn: Bool, wakes: Bool) in
                state.given &+= 1
                let wakes = state.waiting > 0
                if wakes { state.waiting &-= 1 }
                let goesOn = state.error == nil && state.slots[state.given % slotCount].band == state.given
                state.isGiving = goesOn
                return (goesOn, wakes)
            }
            if next.wakes { room.signal() }
            guard next.goesOn else { return }
            band &+= 1
        }
    }

    /// Has everybody stop, and wakes those that wait.
    private func fail(_ error: BytesError) {
        let waiting = state.withLock { state in
            if state.error == nil { state.error = error }
            defer { state.waiting = 0 }
            return state.waiting
        }
        for _ in 0..<waiting { room.signal() }
    }

    // MARK: A band

    /// Reads, filters, and compresses a band into a chunk.
    ///
    /// - Returns: `nil` if the signal said to stop.
    @unsafe
    private func make(_ band: Int, _ lane: Lane, _ job: Job, into slot: UnsafeMutableRawPointer) -> Slot? {
        // Unsafe throughout: addresses. Safe: the job's layout has room in the lane's storage for all that's written there, the caller's rows are there (`PNGEncoder` checked), and nobody else uses either.
        let storage = lane.storage!
        let firstRow = band &* job.rowsPerBand, endRow = min(job.height, firstRow &+ job.rowsPerBand)
        let start = max(0, firstRow &- job.historyRowCount)
        let rows = unsafe storage.pointer(job.rowsOffset), plain = unsafe storage.pointer(2 &* job.lineByteCount)
        var line = unsafe storage.pointer(0) + RowFilters.lead, above = unsafe line + job.lineByteCount
        let count = job.reader.byteCount
        // What's left of a line, and above the first row, is 0.
        unsafe (line - RowFilters.lead).initializeMemory(as: UInt8.self, repeating: 0, count: RowFilters.lead)
        unsafe (above - RowFilters.lead).initializeMemory(as: UInt8.self, repeating: 0, count: RowFilters.lead &+ (start == 0 ? count &+ RowReader.slack : 0))
        if start > 0 { unsafe job.reader.read(job.source + (start &- 1) &* job.stride, to: above, plain: plain, colors: job.colors) }
        var target = unsafe rows
        for row in start..<endRow {
            if (row &- start) & 15 == 0, let signal = job.signal, signal.isStopped { return nil }
            unsafe job.reader.read(job.source + row &* job.stride, to: line, plain: plain, colors: job.colors)
            let filter: RowFilters.Filter = if job.isLookup { .none } else if job.compression == .fastest { .paeth } else {
                unsafe RowFilters.best(line, above: above, count: count, pixelByteCount: job.reader.pixelByteCount)
            }
            unsafe target.storeBytes(of: filter.rawValue, as: UInt8.self)
            unsafe RowFilters.apply(filter, line, above: above, to: target + 1, count: count, pixelByteCount: job.reader.pixelByteCount)
            unsafe target += job.step
            unsafe swap(&line, &above)
        }

        if let signal = job.signal, signal.isStopped { return nil }

        let historyByteCount = (firstRow &- start) &* job.step, byteCount = (endRow &- firstRow) &* job.step
        let isLast = band == job.bandCount &- 1
        var made = Slot(band: band, byteCount: 8, length: byteCount)
        made.adler = unsafe Adler32.checksum(RawSpan(_unsafeStart: rows + historyByteCount, byteCount: byteCount))
        unsafe slot.storeBytes(of: UInt32(0x4944_4154).bigEndian, toByteOffset: 4, as: UInt32.self) // IDAT
        if band == 0 {
            // zlib's header: a window of 32 KB, and how hard it was tried.
            let effort = switch job.compression {
            case .fastest, .fast: 0
            case let .level(level): level < 2 ? 0 : level < 6 ? 1 : level == 6 ? 2 : 3
            }
            let header = 0x7800 | effort &<< 6
            unsafe slot.storeBytes(of: UInt16(header &+ 31 &- header % 31).bigEndian, toByteOffset: 8, as: UInt16.self)
            made.byteCount = 10
        }
        let data = unsafe slot + made.byteCount
        switch job.compression {
        case .fastest, .fast:
            made.byteCount &+= unsafe RunCoder.compress(
                rows, count: byteCount, distance: job.reader.pixelByteCount, isLast: isLast, storage: storage.pointer(job.tablesOffset), into: data
            )
        case .level:
            let room = unsafe UnsafeMutableRawBufferPointer(start: data, count: job.slotByteCount &- made.byteCount &- 8)
            var output = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
            // (There's room for the most it can be.)
            try! lane.deflate!.compress(unsafe RawSpan(_unsafeStart: rows, byteCount: historyByteCount &+ byteCount), from: historyByteCount, isLast: isLast, into: &output)
            made.byteCount &+= unsafe output.finalize(for: room)
        }
        made.checksum = unsafe CRC32.checksum(RawSpan(_unsafeStart: slot + 4, byteCount: made.byteCount &- 4))
        // (After the last band's data comes the checksum of all, which nobody knows yet: `give` adds it.)
        if !isLast {
            unsafe slot.storeBytes(of: UInt32(made.byteCount &- 8).bigEndian, as: UInt32.self)
            unsafe slot.storeBytes(of: made.checksum.bigEndian, toByteOffset: made.byteCount, as: UInt32.self)
            made.byteCount &+= 4
        }
        return made
    }
}
