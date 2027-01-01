import Bytes
import BytesTestSupport
import Comparing
import CReferences
import Foundation
import HTTP2
import HTTP3
import HTTPBytes
import RustReferences

// HPACK and QPACK on field sets of real messages: one coder for each corpus, as a connection has it.

typealias Field = (name: [UInt8], value: [UInt8])

/// Field sets, as every encoder takes them.
final class FieldSets: @unchecked Sendable {
    let sets: [[Field]]
    let stores: [HTTPFieldStore]
    /// Every field's name then value, one after another; per field its offset, name length, and value length; where each set's fields end.
    let text: Fixed<UInt8>, offsets: Fixed<UInt32>, setEnds: Fixed<Int>
    let nghttp2Fields: UnsafeMutableRawPointer, nghttp3Fields: UnsafeMutableRawPointer

    init(_ sets: [[Field]]) {
        self.sets = sets
        stores = sets.map { set in
            var store = HTTPFieldStore()
            for (name, value) in set {
                // As a decoder stores them: unchecked.
                try! store.append(HTTPFieldView(name: name.span.bytes, value: value.span.bytes, knownName: HTTPFieldName(lowercase: name.span.bytes)))
            }
            return store
        }
        var text: [UInt8] = [], offsets: [UInt32] = [], setEnds: [Int] = []
        for set in sets {
            for (name, value) in set {
                offsets += [UInt32(text.count), UInt32(name.count), UInt32(value.count)]
                text += name + value
            }
            setEnds.append(offsets.count / 3)
        }
        (self.text, self.offsets, self.setEnds) = (Fixed(text, padding: 64), Fixed(offsets), Fixed(setEnds))
        // They keep pointers into the text, which is never freed.
        unsafe nghttp2Fields = nghttp2_fields(self.text.characters, self.offsets.start, offsets.count / 3)
        unsafe nghttp3Fields = nghttp3_fields(self.text.characters, self.offsets.start, offsets.count / 3)
    }

    /// `name TAB value` lines, a blank line between sets, `#` comments.
    convenience init(qif url: URL) {
        var sets: [[Field]] = [], current: [Field] = []
        for line in try! [UInt8](Data(contentsOf: url)).split(separator: 0x0A, omittingEmptySubsequences: false) {
            if line.first == 0x23 { continue }
            if line.isEmpty {
                if !current.isEmpty { sets.append(current) }
                current = []
                continue
            }
            let parts = line.split(separator: 0x09, maxSplits: 1, omittingEmptySubsequences: false)
            current.append((Array(parts[0]), parts.count > 1 ? Array(parts[1]) : []))
        }
        if !current.isEmpty { sets.append(current) }
        self.init(sets)
    }

    /// Whether `decoded` is these sets.
    func matches(_ decoded: [[Field]]) -> Bool {
        decoded.count == sets.count && zip(decoded, sets).allSatisfy { got, set in
            got.count == set.count && zip(got, set).allSatisfy { $0.name == $1.name && $0.value == $1.value }
        }
    }
}

/// hpack-test-case's story 30, raw or as an encoder wrote it.
private func story(_ directory: String) -> [[String: Any]] {
    let url = try! TestData.file(set: "hpack-test-case", name: "\(directory)/story_30.json")
    return try! (JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["cases"] as! [[String: Any]]
}

private let requestSets = Lazy { try! FieldSets(qif: TestData.file(set: "http-corpus", name: "requests.qif")) }
private let responseSets = Lazy { try! FieldSets(qif: TestData.file(set: "http-corpus", name: "responses.qif")) }
private let storySets = Lazy {
    FieldSets(story("raw-data").map { item in
        (item["headers"] as! [[String: String]]).map { (Array($0.keys.first!.utf8), Array($0.values.first!.utf8)) }
    })
}

private let output = Fixed<UInt8>(repeating: 0, count: 2 << 20)
private let blockEnds = Fixed<Int>(repeating: 0, count: 4_096), instructionEnds = Fixed<Int>(repeating: 0, count: 4_096)

// MARK: - HPACK

private let hpackDecoder = Box(HTTP2.HPACKDecoder())
private let hpackEncoder: Box<HTTP2.HPACKEncoder> = {
    // Every field, as the others take them (the corpora have `connection` fields).
    var encoder = HTTP2.HPACKEncoder()
    encoder.removesConnectionSpecificFields = false
    return Box(encoder)
}()

/// A coder kept, and reset for each run.
final class Box<Value: ~Copyable>: @unchecked Sendable {
    var value: Value

    init(_ value: consuming Value) { self.value = value }
}

@inline(never)
private func hpackDecode(_ blocks: Fixed<UInt8>, _ ends: Fixed<Int>, _ decoder: inout HTTP2.HPACKDecoder) -> UInt64 {
    decoder.reset()
    let all = blocks.bytes
    var start = 0, hash: UInt64 = 0
    do throws(HPACKError) {
        for index in 0..<ends.count {
            let end = unsafe ends.memory[index] // below `count`
            let block = all.extracting(start..<end)
            while let field = try decoder.next(in: block) { hash = foldDecoded(hash, field.name, field.value) }
            start = end
        }
    } catch { return 0 }
    return hash
}

/// A field of a set's text, its names looked up as it's handed over: what the other encoders are given.
private extension FieldSets {
    @inline(__always)
    func withField<R>(_ field: Int, _ body: (RawSpan, RawSpan) -> R) -> R {
        let text = text.bytes
        // Unsafe: three numbers a field, of fewer than there are.
        let start = unsafe Int(offsets.memory[3 * field]), middle = unsafe start + Int(offsets.memory[3 * field + 1])
        let end = unsafe middle + Int(offsets.memory[3 * field + 2])
        return body(text.extracting(start..<middle), text.extracting(middle..<end))
    }
}

/// Each set's fields' numbers.
@inline(__always)
private func eachSet(_ sets: FieldSets, _ body: (Int, Range<Int>) -> Bool) -> Bool {
    var start = 0
    for index in 0..<sets.setEnds.count {
        let end = unsafe sets.setEnds.memory[index] // below `count`
        guard body(index, start..<end) else { return false }
        start = end
    }
    return true
}

/// The same, each set made a store (checked, and kept) first: what a client that builds its fields pays.
private let textStore = Box(HTTPFieldStore())

@inline(__always)
private func eachStore(_ sets: FieldSets, _ body: (Int, borrowing HTTPFieldStore) -> Bool) -> Bool {
    let text = sets.text.bytes
    var field = 0
    for index in 0..<sets.setEnds.count {
        textStore.value.removeAll()
        while unsafe field < sets.setEnds.memory[index] {
            // Three numbers a field.
            let start = unsafe Int(sets.offsets.memory[3 * field]), middle = unsafe start + Int(sets.offsets.memory[3 * field + 1])
            let end = unsafe middle + Int(sets.offsets.memory[3 * field + 2]), name = text.extracting(start..<middle)
            let view = HTTPFieldView(name: name, value: text.extracting(middle..<end), knownName: HTTPFieldName(lowercase: name))
            guard (try? textStore.value.append(view)) != nil else { return false }
            field += 1
        }
        guard body(index, textStore.value) else { return false }
    }
    return true
}

@inline(never)
private func hpackEncodeStored(_ sets: FieldSets, _ encoder: inout HTTP2.HPACKEncoder) -> UInt64 {
    encoder.reset()
    var span = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(output.memory), initializedCount: 0) // written from its start, and never freed
    let isGood = eachStore(sets) { index, store in
        guard (try? encoder.encode(store, into: &span)) != nil else { return false }
        unsafe blockEnds.memory[index] = span.byteCount // fewer than 4,096 sets
        return true
    }
    return isGood ? UInt64(span.byteCount) : 0
}

@inline(never)
private func hpackEncodeText(_ sets: FieldSets, _ encoder: inout HTTP2.HPACKEncoder) -> UInt64 {
    encoder.reset()
    var span = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(output.memory), initializedCount: 0) // written from its start, and never freed
    let isGood = eachSet(sets) { index, fields in
        for field in fields {
            guard sets.withField(field, { name, value in (try? encoder.encode(name: name, value: value, into: &span)) != nil }) else { return false }
        }
        unsafe blockEnds.memory[index] = span.byteCount // fewer than 4,096 sets
        return true
    }
    return isGood ? UInt64(span.byteCount) : 0
}

@inline(never)
private func hpackEncode(_ stores: [HTTPFieldStore], _ encoder: inout HTTP2.HPACKEncoder) -> UInt64 {
    encoder.reset()
    do throws(HPACKError) {
        var span = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(output.memory), initializedCount: 0) // written from its start, and never freed
        for index in stores.indices {
            try encoder.encode(stores[index], into: &span)
            unsafe blockEnds.memory[index] = span.byteCount // fewer than 4,096 sets
        }
        return UInt64(span.byteCount)
    } catch { return 0 }
}

/// 1 if what an encoder wrote decodes to `sets`.
private func hpackReads(_ written: UInt64, as sets: FieldSets) -> UInt64 {
    guard written > 0 else { return 0 }
    var decoder = HTTP2.HPACKDecoder(), start = 0, decoded: [[Field]] = []
    for end in blockEnds.elements.prefix(sets.sets.count) {
        let block = Array(output.elements[start..<end])
        var fields: [Field] = []
        do throws(HPACKError) {
            while let field = try decoder.next(in: block.span.bytes) { fields.append((Array(copying: field.name), Array(copying: field.value))) }
        } catch { return 0 }
        decoded.append(fields)
        start = end
    }
    return sets.matches(decoded) ? 1 : 0
}

/// The encoders' row from stores made beforehand, whose names are already identified: no work that the others are spared, so it isn't ranked.
private let namesKnown = "HTTPBytes, names identified before (not ranked)"

private func hpackRow(_ name: String, _ sets: Lazy<FieldSets>, count: Int, encoded: (() -> [[UInt8]])? = nil) -> [Row] {
    func text(_ sets: FieldSets) -> (blocks: Fixed<UInt8>, ends: Fixed<Int>) {
        if let blocks = encoded?() {
            var end = 0
            return (Fixed(blocks.flatMap(\.self), padding: 64), Fixed(blocks.map { end += $0.count; return end }))
        }
        let written = Int(hpackEncode(sets.stores, &hpackEncoder.value))
        precondition(hpackReads(UInt64(written), as: sets) == 1)
        return (Fixed(Array(output.elements[..<written]), padding: 64), Fixed(Array(blockEnds.elements.prefix(count))))
    }
    return [
        Row("HPACK decoded", name, per: "section", units: count) {
            let sets = sets.value, (blocks, ends) = text(sets)
            precondition(sets.sets.count == count && ends.count == count)
            // What the fields themselves give: so the first contestant is checked too.
            var expected: UInt64 = 0
            for (name, value) in sets.sets.joined() { expected = foldDecoded(expected, name.span.bytes, value.span.bytes) }
            precondition(hpackDecode(blocks, ends, &hpackDecoder.value) == expected)
            let rivals: [(String, (UnsafePointer<UInt8>?, UnsafePointer<Int>?, Int) -> UInt64)] = [
                ("cursed-http", cursed_decode), ("ls-hpack", lshpack_decode), ("nghttp2", nghttp2_decode), ("loona-hpack", loona_decode), ("httlib-hpack", httlib_decode),
            ]
            return [Contestant("HTTPBytes") { hpackDecode(blocks, ends, &hpackDecoder.value) }] + rivals.map { name, decode in
                Contestant(name) { unsafe decode(blocks.start, ends.start, ends.count) }
            }
        },
        Row("HPACK encoded", name, per: "section", units: count) {
            let sets = sets.value
            typealias Encode = (UnsafePointer<CChar>?, UnsafePointer<UInt32>?, UnsafePointer<Int>?, Int, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?) -> UInt64
            let rivals: [(String, Encode)] = [("cursed-http", cursed_encode), ("ls-hpack", lshpack_encode), ("loona-hpack", { text, offsets, ends, count, out, capacity, blockEnds in
                unsafe loona_encode(text, offsets, ends, count, out, capacity, blockEnds)
            }), ("httlib-hpack", httlib_encode)]
            // From the same text as the others first: what counts. (The rivals that take fields of their own, nghttp2, get them made beforehand, pointing into that text.)
            var runs: [(String, () -> UInt64)] = [("HTTPBytes from text", { hpackEncodeText(sets, &hpackEncoder.value) }),
                                                  ("HTTPBytes, store made too", { hpackEncodeStored(sets, &hpackEncoder.value) }), (namesKnown, { hpackEncode(sets.stores, &hpackEncoder.value) })]
            runs.append(("nghttp2", { unsafe nghttp2_encode(sets.nghttp2Fields, sets.setEnds.start, count, output.start, output.count, blockEnds.start) }))
            for (name, encode) in rivals {
                runs.append((name, {
                    unsafe encode(sets.text.characters, sets.offsets.start, sets.setEnds.start, count, output.start, output.count, blockEnds.start)
                }))
            }
            return runs.map { name, run in Contestant(name, isRanked: name != namesKnown, run: run, answer: { hpackReads(run(), as: sets) }, remark: { "writes \(run()) bytes" }) }
        },
    ]
}

private var hpackPairs: [[Row]] { [
    hpackRow("401 requests", requestSets, count: 401), hpackRow("383 responses", responseSets, count: 383),
    hpackRow("story 30, 646 responses", storySets, count: 646) {
        story("nghttp2").map { item in
            let digits = Array((item["wire"] as! String).utf8)
            return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)! }
        }
    },
] }
var hpackRows: [Row] { hpackPairs.map { $0[0] } + hpackPairs.map { $0[1] } }

// MARK: - QPACK

/// A connection's bytes: section i's instructions end at `instructionEnds[i]`, and its section, which follows them, at `sectionEnds[i]`.
private struct QPACKText {
    let bytes: Fixed<UInt8>, instructionEnds: Fixed<Int>, sectionEnds: Fixed<Int>
}

private let qpackDecoder = Box(QPACKDecoder(maximumTableCapacity: 4_096))
private let qpackStaticEncoder = Box(QPACKEncoder(maximumTableCapacity: 0))
private let qpackTableEncoder: Box<QPACKEncoder> = {
    var encoder = QPACKEncoder(maximumTableCapacity: 4_096)
    encoder.setPeerSettings(maximumTableCapacity: 4_096, blockedStreams: 100)
    return Box(encoder)
}()

private nonisolated(unsafe) var feedback = [UInt8](repeating: 0, count: 4_096)
private let instructionOutput = Fixed<UInt8>(repeating: 0, count: 1 << 20)

/// Each stream's Section Acknowledgment (stream 4i), one after another, and where each ends.
private let acknowledgments: (bytes: Fixed<UInt8>, ends: Fixed<Int>) = {
    var bytes: [UInt8] = [], ends: [Int] = []
    for index in 0..<1_000 {
        var one = [UInt8](repeating: 0, count: 16)
        let count = one.withOutputRawSpan { span -> Int in
            try! HPACKPrefixInteger.write(index * 4, prefixBits: 7, flags: 0x80, into: &span)
            return span.byteCount
        }
        bytes += one[..<count]
        ends.append(bytes.count)
    }
    return (Fixed(bytes), Fixed(ends))
}()

@inline(never)
private func qpackDecode(_ text: QPACKText, _ decoder: inout QPACKDecoder, _ feedback: inout [UInt8]) -> UInt64 {
    decoder.reset()
    let all = text.bytes.bytes
    var start = 0, hash: UInt64 = 0
    do throws(QPACKError) {
        for index in 0..<text.sectionEnds.count {
            let instructionEnd = unsafe text.instructionEnds.memory[index], end = unsafe text.sectionEnds.memory[index] // below both counts
            if instructionEnd > start {
                guard try decoder.processEncoderStream(all.extracting(start..<instructionEnd)) == instructionEnd &- start else { return 0 }
            }
            let section = all.extracting(instructionEnd..<end)
            guard try decoder.begin(section, stream: UInt64(index &* 4)) else { return 0 }
            while let field = try decoder.next(in: section) { hash = foldDecoded(hash, field.name, field.value) }
            if decoder.hasDecoderInstructions { feedback.withOutputRawSpan { span in decoder.writeDecoderInstructions(into: &span) } }
            start = end
        }
    } catch { return 0 }
    return hash
}

@inline(never)
private func qpackEncode(_ stores: [HTTPFieldStore], _ encoder: inout QPACKEncoder) -> UInt64 {
    encoder.reset()
    let acknowledged = acknowledgments.bytes.bytes, ends = acknowledgments.ends
    do throws(QPACKError) {
        // Both are written from their start, and never freed.
        var sections = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(output.memory), initializedCount: 0)
        var instructions = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(instructionOutput.memory), initializedCount: 0)
        var start = 0
        for index in stores.indices {
            try encoder.encode(stores[index], stream: UInt64(index &* 4), into: &sections, instructions: &instructions)
            let end = unsafe ends.memory[index] // fewer than 1,000 sets
            if encoder.unacknowledgedSectionCount > 0 { _ = try encoder.processDecoderStream(acknowledged.extracting(start..<end)) }
            start = end
            unsafe instructionEnds.memory[index] = instructions.byteCount
            unsafe blockEnds.memory[index] = sections.byteCount
        }
        return UInt64(sections.byteCount &+ instructions.byteCount)
    } catch { return 0 }
}

@inline(never)
private func qpackEncodeText(_ sets: FieldSets, _ encoder: inout QPACKEncoder) -> UInt64 {
    encoder.reset()
    let acknowledged = acknowledgments.bytes.bytes, ends = acknowledgments.ends
    // Both are written from their start, and never freed.
    var sections = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(output.memory), initializedCount: 0)
    var instructions = unsafe OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(instructionOutput.memory), initializedCount: 0)
    var start = 0
    let isGood = eachSet(sets) { index, fields in
        guard (try? encoder.encode(stream: UInt64(index &* 4), into: &sections, instructions: &instructions, fields: { append in
            for field in fields { sets.withField(field) { name, value in append(HTTPFieldName(lowercase: name), name, value, .automatic) } }
        })) != nil else { return false }
        let end = unsafe ends.memory[index] // fewer than 1,000 sets
        if encoder.unacknowledgedSectionCount > 0, (try? encoder.processDecoderStream(acknowledged.extracting(start..<end))) == nil { return false }
        start = end
        unsafe instructionEnds.memory[index] = instructions.byteCount
        unsafe blockEnds.memory[index] = sections.byteCount
        return true
    }
    return isGood ? UInt64(sections.byteCount &+ instructions.byteCount) : 0
}

/// HTTPBytes' two outputs as a connection carries them.
private func qpackJoined(count: Int) -> [UInt8] {
    let sections = output.elements, instructions = instructionOutput.elements
    var bytes: [UInt8] = [], sectionStart = 0, instructionStart = 0
    for index in 0..<count {
        let instructionEnd = instructionEnds.elements[index], sectionEnd = blockEnds.elements[index]
        bytes += instructions[instructionStart..<instructionEnd]
        unsafe instructionEnds.memory[index] = bytes.count
        bytes += sections[sectionStart..<sectionEnd]
        unsafe blockEnds.memory[index] = bytes.count
        (instructionStart, sectionStart) = (instructionEnd, sectionEnd)
    }
    return bytes
}

/// 1 if a connection's bytes, by `instructionEnds` and `blockEnds`, decode to `sets`.
private func qpackReads(_ bytes: [UInt8], as sets: FieldSets) -> UInt64 {
    var decoder = QPACKDecoder(maximumTableCapacity: 4_096), start = 0, decoded: [[Field]] = []
    let instructionEnds = instructionEnds.elements, ends = blockEnds.elements
    for index in sets.sets.indices {
        let instructions = Array(bytes[start..<instructionEnds[index]]), section = Array(bytes[instructionEnds[index]..<ends[index]])
        var fields: [Field] = []
        do throws(QPACKError) {
            guard try decoder.processEncoderStream(instructions.span.bytes) == instructions.count,
                  try decoder.begin(section.span.bytes, stream: UInt64(index * 4)) else { return 0 }
            while let field = try decoder.next(in: section.span.bytes) { fields.append((Array(copying: field.name), Array(copying: field.value))) }
        } catch { return 0 }
        feedback.withOutputRawSpan { span in decoder.writeDecoderInstructions(into: &span) }
        decoded.append(fields)
        start = ends[index]
    }
    return sets.matches(decoded) ? 1 : 0
}

private func encoder(_ capacity: Int) -> Box<QPACKEncoder> { capacity == 0 ? qpackStaticEncoder : qpackTableEncoder }

/// HTTPBytes' encoder's connection for `sets`.
private func qpackText(_ sets: FieldSets, capacity: Int) -> QPACKText {
    precondition(qpackEncode(sets.stores, &encoder(capacity).value) > 0)
    let bytes = qpackJoined(count: sets.sets.count)
    return QPACKText(
        bytes: Fixed(bytes, padding: 64),
        instructionEnds: Fixed(Array(instructionEnds.elements.prefix(sets.sets.count))),
        sectionEnds: Fixed(Array(blockEnds.elements.prefix(sets.sets.count)))
    )
}

/// qifs' fb-resp-hq as nghttp3 encoded it, never blocking.
private let interoperation = Lazy { () -> (FieldSets, QPACKText) in
    let all = try! FieldSets(qif: TestData.file(set: "qifs", name: "qifs/fb-resp-hq.qif")).sets
    let data = try! [UInt8](Data(contentsOf: TestData.file(set: "qifs", name: "encoded/qpack-05/nghttp3/fb-resp-hq.out.4096.0.1")))
    // (Written for a draft in which the table began at its largest: Set Dynamic Table Capacity 4,096 comes first.)
    var bytes: [UInt8] = [0x3F, 0xE1, 0x1F], instructionEnds: [Int] = [], sectionEnds: [Int] = [], sets: [[Field]] = [], offset = 0
    while offset + 12 <= data.count {
        let stream = data[offset..<offset + 8].reduce(0) { $0 << 8 | Int($1) }, length = data[offset + 8..<offset + 12].reduce(0) { $0 << 8 | Int($1) }
        if stream != 0 { instructionEnds.append(bytes.count) }
        bytes += data[offset + 12..<offset + 12 + length]
        if stream != 0 {
            sectionEnds.append(bytes.count)
            sets.append(all[stream - 1])
        }
        offset += 12 + length
    }
    return (FieldSets(sets), QPACKText(bytes: Fixed(bytes, padding: 64), instructionEnds: Fixed(instructionEnds), sectionEnds: Fixed(sectionEnds)))
}

private func qpackDecodeRow(_ name: String, count: Int, capacity: Int, _ make: @escaping () -> (FieldSets, QPACKText)) -> Row {
    Row("QPACK decoded", name, per: "section", units: count) {
        let (sets, text) = make()
        precondition(sets.sets.count == count)
        var expected: UInt64 = 0
        for (name, value) in sets.sets.joined() { expected = foldDecoded(expected, name.span.bytes, value.span.bytes) }
        precondition(qpackDecode(text, &qpackDecoder.value, &feedback) == expected)
        let rivals = [("cursed-http", cursed_qpack_decode), ("ls-qpack", lsqpack_decode), ("nghttp3", nghttp3_decode)]
        return [Contestant("HTTPBytes") { qpackDecode(text, &qpackDecoder.value, &feedback) }] + rivals.map { name, decode in
            Contestant(name) { unsafe decode(text.bytes.start, text.instructionEnds.start, text.sectionEnds.start, count, UInt32(capacity)) }
        } + (capacity > 0 ? [] : [Contestant("quiche") { unsafe quiche_decode(text.bytes.start, text.sectionEnds.start, count) }])
    }
}

private func qpackEncodeRow(_ name: String, _ sets: Lazy<FieldSets>, count: Int, capacity: Int) -> Row {
    Row("QPACK encoded", name, per: "section", units: count) {
        let sets = sets.value, encoder = encoder(capacity)
        let own = { qpackEncode(sets.stores, &encoder.value) }
        var rivals: [(String, () -> UInt64)] = [
            ("cursed-http", {
                unsafe cursed_qpack_encode(sets.text.characters, sets.offsets.start, sets.setEnds.start, count, UInt32(capacity), output.start, output.count,
                                           instructionEnds.start, blockEnds.start)
            }),
            ("ls-qpack", {
                unsafe lsqpack_encode(sets.text.characters, sets.offsets.start, sets.setEnds.start, count, UInt32(capacity), output.start, output.count,
                                      instructionEnds.start, blockEnds.start)
            }),
            ("nghttp3", {
                unsafe nghttp3_encode(sets.nghttp3Fields, sets.setEnds.start, count, UInt32(capacity), output.start, output.count, instructionEnds.start,
                                      blockEnds.start)
            }),
        ]
        if capacity == 0 {
            // (No instructions.)
            unsafe instructionEnds.memory.update(repeating: 0)
            rivals.append(("quiche", {
                let written = unsafe quiche_encode(sets.text.characters, sets.offsets.start, sets.setEnds.start, count, output.start, output.count, blockEnds.start)
                // A section's instructions end where the section before it does.
                for index in 1..<count { unsafe instructionEnds.memory[index] = blockEnds.memory[index - 1] }
                return written
            }))
        }
        let owns = [("HTTPBytes from text", { qpackEncodeText(sets, &encoder.value) }), (namesKnown, own)].map { name, run in
            Contestant(name, isRanked: name != namesKnown, run: run, answer: { run() > 0 ? qpackReads(qpackJoined(count: count), as: sets) : 0 }, remark: { "writes \(run()) bytes" })
        }
        return owns + rivals.map { name, run in
            Contestant(name, run: run, answer: {
                let written = Int(run())
                return written > 0 ? qpackReads(Array(output.elements[..<written]), as: sets) : 0
            }, remark: { "writes \(run()) bytes" })
        }
    }
}

var qpackRows: [Row] { [
    qpackDecodeRow("401 requests, static", count: 401, capacity: 0) { (requestSets.value, qpackText(requestSets.value, capacity: 0)) },
    qpackDecodeRow("383 responses, static", count: 383, capacity: 0) { (responseSets.value, qpackText(responseSets.value, capacity: 0)) },
    qpackDecodeRow("401 requests, 4 KB table", count: 401, capacity: 4_096) { (requestSets.value, qpackText(requestSets.value, capacity: 4_096)) },
    qpackDecodeRow("383 responses, 4 KB table", count: 383, capacity: 4_096) { (responseSets.value, qpackText(responseSets.value, capacity: 4_096)) },
    qpackDecodeRow("fb-resp-hq by nghttp3, 4 KB table", count: 383, capacity: 4_096) { interoperation.value },
    qpackEncodeRow("401 requests, static", requestSets, count: 401, capacity: 0),
    qpackEncodeRow("383 responses, static", responseSets, count: 383, capacity: 0),
    qpackEncodeRow("401 requests, 4 KB table", requestSets, count: 401, capacity: 4_096),
    qpackEncodeRow("383 responses, 4 KB table", responseSets, count: 383, capacity: 4_096),
] }
