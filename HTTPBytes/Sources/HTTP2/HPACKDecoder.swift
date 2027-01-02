public import Bytes
public import HTTPBytes

extension DecodedField {
    @inlinable @inline(__always)
    init(error: HPACKError) { self.init(status: error.code) }
}

extension HPACKError {
    /// A code for the decoder's step result: 16 and up.
    @inlinable
    var code: UInt8 {
        switch self {
        case .truncated: 16
        case .invalidIndex: 17
        case .integerOverflow: 18
        case .invalidHuffmanCode: 19
        case .tableSizeUpdateTooLarge: 20
        case .misplacedTableSizeUpdate: 21
        case .missingTableSizeUpdate: 22
        case .headerListTooLarge: 23
        case .outputTooSmall: 24
        case .malformedField: 25
        case .unfinishedBlock: 26
        }
    }

    @inlinable
    init(code: UInt8) {
        switch code {
        case 16: self = .truncated
        case 17: self = .invalidIndex
        case 18: self = .integerOverflow
        case 19: self = .invalidHuffmanCode
        case 20: self = .tableSizeUpdateTooLarge
        case 21: self = .misplacedTableSizeUpdate
        case 22: self = .missingTableSizeUpdate
        case 23: self = .headerListTooLarge
        case 25: self = .malformedField
        case 26: self = .unfinishedBlock
        default: self = .outputTooSmall
        }
    }
}

/// An HPACK decoder (RFC 7541): one per HTTP/2 connection, decoding the peer's field blocks in the order they arrive.
///
/// ```swift
/// var decoder = HPACKDecoder(maximumTableSize: 4_096, maximumHeaderListSize: 16_384)
/// var validator = HTTP2FieldValidator(.request)
/// var malformed: HTTP2FieldError?
/// while let field = try decoder.next(in: block) {
///     // After a malformed field the block is still decoded to its end: the table must stay in step with the peer's.
///     if malformed != nil { continue }
///     do throws(HTTP2FieldError) { try validator.check(field) } catch { malformed = error; continue }
///     if field.knownName == .pseudoPath { … }
/// }
/// if let malformed { … }        // RST_STREAM (`malformed.http2Error(stream:)`); the decoder is ready for the next block
///
/// try decoder.decode(block, into: &fields)   // or a whole block into a store, its fields' characters checked
/// ```
///
/// **Blocks.** `next(in:)` takes a complete field block: a HEADERS or PUSH_PROMISE fragment with END_HEADERS, or the
/// fragments of one joined in an ``HTTP2FieldBlockBuffer`` (CONTINUATION frames carry the rest of a block, and a
/// string can straddle two of them: joining them is one copy, which only blocks over a frame pay). Call it until it
/// returns `nil`, the block's end; the decoder then expects the next block. Fields are views that borrow the block and
/// the decoder until the next call. The decoder keeps its place in the block between calls, so every call until the end
/// takes the same block: leaving the loop early (an error of the caller's own, a field it rejects) leaves the block
/// unfinished, and the next call with another block throws ``HPACKError/unfinishedBlock`` rather than decode it from the
/// wrong place. Finish the block (``skipRest(of:)`` keeps the table in step), or ``resetBlock()`` before the connection
/// ends.
///
/// **Memory.** The dynamic table (twice SETTINGS_HEADER_TABLE_SIZE of bytes, entries contiguous) is allocated at the first
/// insertion, a scratch buffer for Huffman-decoded strings (the header list limit, or the table size if larger) when the
/// decoder is made, and both again only if the table setting grows: nothing per block.
///
/// **Names.** Names from the static table, or a dynamic entry, arrive with their ``HTTPFieldName`` (no hashing); literal
/// names are looked up exactly once, when decoded (``HTTPFieldName/init(lowercase:)``), and dynamic entries keep the
/// result.
///
/// **Errors** are ``HPACKError``s: COMPRESSION_ERROR for the connection, except ``HPACKError/headerListTooLarge``
/// (see ``skipRest(of:)``), ``HPACKError/malformedField`` (``decode(_:into:)``), and ``HPACKError/unfinishedBlock``.
/// After an error, `next(in:)` throws ``HPACKError/unfinishedBlock`` until the block is finished or reset: a field that
/// crossed the header list limit isn't silently skipped. `next(in:)` checks no field-section rules (RFC 9113
/// §8.2–8.3: ``HTTP2FieldValidator``'s, a separate step); ``decode(_:into:)`` checks characters and connection-specific
/// fields before storing.
@safe
public struct HPACKDecoder: ~Copyable {
    @usableFromInline var table: DynamicFieldTable
    /// The static table, by address.
    @usableFromInline let statics: StaticFieldEntries
    /// Huffman-decoded strings of the current field (name, then value).
    @usableFromInline var scratch: UnsafeMutableRawPointer
    /// Whether it's there: always, but for what `releaseScratch()` and `makeScratch()` say.
    @usableFromInline var hasScratch = true
    /// The strings' limit in the scratch buffer (16 bytes past it are room for the Huffman decoder's wide stores).
    @usableFromInline var scratchLimit: Int
    /// The next representation's offset in the block; 0 between blocks.
    @usableFromInline var offset = 0
    /// The block's header list size so far (RFC 7541 §4.1).
    @usableFromInline var listSize = 0
    /// Whether the block has had a field (so a size update is misplaced).
    @usableFromInline var sawField = false
    /// Whether the block passed the header list limit (reported once).
    @usableFromInline var exceededLimit = false
    /// The block in progress (from its first call until it ends): its address and length, to catch calls given another.
    /// After ``HPACKError/headerListTooLarge``, the length's complement, so that `next(in:)` throws until
    /// `skipRest(of:)` restores it; after an error that lost the compression state, `offset` is -1 (and calls throw until
    /// a reset). One comparison of each per call, made anyway.
    @usableFromInline var blockBase: UnsafePointer<UInt8>?
    @usableFromInline var blockCount = 0
    /// The largest first size update the next block must start with (after a lowered setting), or -1.
    @usableFromInline var requiredUpdate = -1
    @usableFromInline var _maximumTableSizeSetting: Int
    /// The SETTINGS_HEADER_TABLE_SIZE this endpoint advertised and the peer acknowledged.
    @inlinable public var maximumTableSizeSetting: Int { _maximumTableSizeSetting }
    /// The largest header list accepted (RFC 7541 §4.1's size), usually the SETTINGS_MAX_HEADER_LIST_SIZE advertised.
    public let maximumHeaderListSize: Int

    /// A decoder whose peer may use a dynamic table of up to `maximumTableSize` bytes (SETTINGS_HEADER_TABLE_SIZE, 4,096
    /// unless this endpoint advertises otherwise), accepting header lists up to `maximumHeaderListSize`.
    @inlinable
    public init(maximumTableSize: Int = 4_096, maximumHeaderListSize: Int = 65_536) {
        precondition(maximumHeaderListSize >= 0 && maximumHeaderListSize <= 1 << 30, "a header list limit is 0 through 2³⁰")
        table = DynamicFieldTable(capacity: maximumTableSize)
        statics = StaticFieldEntries.hpack
        _maximumTableSizeSetting = maximumTableSize
        self.maximumHeaderListSize = maximumHeaderListSize
        scratchLimit = Swift.max(maximumHeaderListSize, maximumTableSize)
        // Unsafe: an allocation owned by this decoder and freed in `deinit`.
        unsafe scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchLimit &+ 16, alignment: 16)
    }

    deinit {
        // Unsafe: frees this decoder's own allocation, which nothing else holds (the decoder is noncopyable).
        if hasScratch { unsafe scratch.deallocate() }
    }

    /// Frees the scratch buffer, between blocks: nothing in it outlives one. Its owner calls ``makeScratch()`` before the next.
    mutating func releaseScratch() {
        guard hasScratch else { return }
        // Unsafe: frees this decoder's own allocation. Safe: `hasScratch` says that it's gone, and nothing is decoded until it's made again. (If something were, the
        // address, which is nobody's, would stop it.)
        unsafe scratch.deallocate()
        unsafe scratch = UnsafeMutableRawPointer(bitPattern: 16).unsafelyUnwrapped
        hasScratch = false
    }

    /// Makes the scratch buffer again.
    @inline(never)
    mutating func makeScratch() {
        guard !hasScratch else { return }
        // Unsafe: as in `init`.
        unsafe scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchLimit &+ 16, alignment: 16)
        hasScratch = true
    }

    /// Changes the table size setting, once the peer has acknowledged the SETTINGS frame carrying it (RFC 7541 §4.2):
    /// a lower one requires the peer's next block to start with a size update at or below it; a higher one is allowed
    /// from now on (and makes new memory, the entries moved over, if it's above what the decoder has).
    public mutating func setMaximumTableSize(_ newValue: Int) {
        precondition(newValue >= 0 && newValue <= 1 << 30, "a table size is 0 through 2³⁰")
        if newValue < table.maximumSize {
            requiredUpdate = requiredUpdate < 0 ? newValue : Swift.min(requiredUpdate, newValue)
        }
        _maximumTableSizeSetting = newValue
        if newValue > table.capacity {
            table = Self.moved(table, capacity: newValue)
            if newValue > scratchLimit {
                releaseScratch()
                scratchLimit = newValue
                makeScratch()
            }
        }
    }

    /// A table with more memory holding `table`'s entries.
    static func moved(_ table: borrowing DynamicFieldTable, capacity: Int) -> DynamicFieldTable {
        var larger = DynamicFieldTable(capacity: capacity)
        larger.maximumSize = table.maximumSize
        for number in table.oldest..<table.inserted {
            let entry = table.entry(number: number)
            // Unsafe: addresses of the old table's entries, read while it lives (copied into the new one).
            _ = unsafe larger.insert(
                name: table.address(Int(entry.offset)), nameCount: Int(entry.nameCount), knownName: entry.knownName,
                value: table.address(entry.valueOffset), valueCount: Int(entry.valueCount), flags: entry.flags
            )
        }
        return larger
    }

    /// The dynamic table's size (RFC 7541 §4.1).
    @inlinable public var tableSize: Int { table.size }
    /// The dynamic table's current maximum size (from the peer's size updates).
    @inlinable public var tableMaximumSize: Int { table.maximumSize }
    /// The number of dynamic table entries.
    @inlinable public var tableCount: Int { table.count }

    /// The dynamic table's entry at `index` (1 is the newest; up to ``tableCount``).
    @inlinable
    @_lifetime(borrow self)
    public func tableEntry(at index: Int) -> HTTPFieldView {
        precondition(index >= 1 && index <= table.count, "a dynamic table index is 1 through the entry count")
        let entry = table.entry(at: index)
        let known = entry.knownName == 0xFF ? nil : HTTPFieldName(tableIndex: entry.knownName)
        // Unsafe: spans over the entry's bytes in the table. Safe: they depend on the decoder (borrowed), which can't
        // change the table while they live.
        let value = unsafe _overrideLifetime(
            RawSpan(_unsafeStart: table.address(entry.valueOffset), byteCount: Int(entry.valueCount)), borrowing: self
        )
        // Unsafe and safe as for the value.
        let name = unsafe _overrideLifetime(
            RawSpan(_unsafeStart: table.address(Int(entry.offset)), byteCount: Int(entry.nameCount)), borrowing: self
        )
        return HTTPFieldView(name: name, value: value, knownName: known)
    }

    /// The block's next field, or `nil` at its end (after which the decoder expects a new block).
    ///
    /// Pass the same block (its bytes at the same address) to every call until it returns `nil`: the decoder keeps its
    /// place in the block between calls, and throws ``HPACKError/unfinishedBlock`` if it's given another one in the
    /// middle (the table would miss the rest of the first).
    ///
    /// - Throws: ``HPACKError``. After ``HPACKError/headerListTooLarge`` the block must be finished with
    ///   ``skipRest(of:)`` (the field that crossed the limit isn't returned, and calling `next(in:)` again throws
    ///   ``HPACKError/unfinishedBlock``); after any other error, the connection's compression state is lost, and calls
    ///   throw ``HPACKError/unfinishedBlock`` until ``resetBlock()`` or ``reset()``.
    @inlinable
    @_lifetime(copy block, &self)
    public mutating func next(in block: RawSpan) throws(HPACKError) -> HTTPDecodedField? {
        let raw = step(in: block)
        if raw.status >= DecodedField.end {
            if raw.status == DecodedField.end { return nil }
            throw HPACKError(code: raw.status)
        }
        return HTTPDecodedField(raw, block: block, decoder: &self)
    }

    /// ``next(in:)``'s step, before it's a field, the end, or an error.
    @inlinable @inline(__always)
    mutating func step(in block: RawSpan) -> DecodedField {
        block.withUnsafeBytes { buffer in
            // Unsafe: the block's own bytes, read within its count.
            unsafe decodeNext(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), buffer.count)
        }
    }

    /// Decodes the rest of the block, discarding its fields but applying their changes to the table: after
    /// ``HPACKError/headerListTooLarge``, to keep the table in step with the peer's (RFC 9113 §10.5.1). The decoder then
    /// expects a new block.
    ///
    /// - Throws: ``HPACKError/unfinishedBlock`` for another block than the one in progress, or after an error that lost
    ///   the compression state; any error decoding the rest.
    public mutating func skipRest(of block: RawSpan) throws(HPACKError) {
        // Checked before anything changes: another block mid-block leaves the one in progress as it was.
        guard offset >= 0 else { throw .unfinishedBlock }
        if offset > 0 {
            let length = blockCount < 0 ? ~blockCount : blockCount
            let sameBlock = block.withUnsafeBytes { buffer in
                // Unsafe: the block's address, compared, not read.
                unsafe buffer.baseAddress == UnsafeRawPointer(blockBase) && buffer.count == length
            }
            guard sameBlock else { throw .unfinishedBlock }
            blockCount = length
        }
        exceededLimit = true
        while true {
            let raw = block.withUnsafeBytes { buffer in
                // Unsafe: as in `next(in:)`.
                unsafe decodeNext(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), buffer.count)
            }
            if raw.status == DecodedField.end { return }
            if raw.status > DecodedField.end { throw HPACKError(code: raw.status) }
        }
    }

    /// Decodes a whole block into `fields` (appended; never-indexed fields flagged), checking each field as HTTP/2
    /// requires before it's stored: its characters (RFC 9113 §8.2.1: what ``HTTPDecodedField/hasValidCharacters`` says, so an
    /// unknown pseudo-header field, an uppercase name, or a value with CR or LF isn't stored), and that it isn't
    /// connection-specific (§8.2.2). Pseudo-header fields' order and set are ``HTTP2FieldValidator``'s.
    ///
    /// The block is always decoded to its end, so the table stays in step with the peer's and the decoder is ready for
    /// the next block, whichever error is thrown (except those that lose the compression state).
    ///
    /// - Throws: ``HPACKError/malformedField`` (a stream's PROTOCOL_ERROR: `fields` has the fields before the first
    ///   malformed one), ``HPACKError/headerListTooLarge`` (the block passed the decoder's limit, or `fields` couldn't
    ///   take a field), or a connection error.
    @inlinable
    public mutating func decode(_ block: RawSpan, into fields: inout HTTPFieldStore) throws(HPACKError) {
        // The fields stored until the first problem; then the rest decoded only for the table. The step's results are
        // read directly (no throw per field, and none to catch for the list limit).
        var failure: UInt8 = 0
        while true {
            let raw = block.withUnsafeBytes { buffer in
                // Unsafe: the block's own bytes, read within its count.
                unsafe decodeNext(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), buffer.count)
            }
            if raw.status >= DecodedField.end {
                if raw.status == DecodedField.end { break }
                let error = HPACKError(code: raw.status)
                guard error == .headerListTooLarge else { throw error }
                try skipRest(of: block)
                throw .headerListTooLarge
            }
            guard failure == 0 else { continue }
            let field = HTTPDecodedField(raw, block: block, decoder: &self)
            guard Self.isWellFormed(field) else {
                failure = HPACKError.malformedField.code
                continue
            }
            do throws(HTTPFieldError) {
                try fields.append(field.view, flags: field.flags)
            } catch {
                failure = HPACKError.headerListTooLarge.code
            }
        }
        if failure != 0 { throw HPACKError(code: failure) }
    }

    /// Whether a decoded field may be stored as an HTTP/2 field: valid characters (a name that isn't a known one, which
    /// includes every defined pseudo-header field, must be a valid regular name), and not connection-specific.
    @inlinable @inline(__always)
    static func isWellFormed(_ field: borrowing HTTPDecodedField) -> Bool {
        guard field.hasValidCharacters else { return false }
        guard let index = field.knownName?.index else { return true }
        // By index: `HTTPFieldName`'s derived `==`, from another module, can be a call per comparison.
        switch index {
        case HTTPFieldName.connection.index, HTTPFieldName.keepAlive.index, HTTPFieldName.proxyConnection.index,
             HTTPFieldName.transferEncoding.index, HTTPFieldName.upgrade.index: return false
        case HTTPFieldName.te.index: return field.value.equalsIgnoringASCIICase("trailers")
        default: return true
        }
    }

    /// Returns to a new connection's state, keeping the memory: an empty table at the setting's size, no block begun.
    @inlinable
    public mutating func reset() {
        table.removeAll()
        table.maximumSize = _maximumTableSizeSetting
        requiredUpdate = -1
        resetBlock()
    }

    /// Forgets a block left unfinished (after an error, or a block abandoned on purpose), so the next call starts a new
    /// one. After an error that lost the compression state, the table can't be trusted: the connection should end.
    @inlinable
    public mutating func resetBlock() {
        offset = 0
        listSize = 0
        sawField = false
        exceededLimit = false
    }

    // MARK: - The step

    /// After ``HPACKError/headerListTooLarge``: `next(in:)` throws until `skipRest(of:)` (or `resetBlock()`).
    @inline(__always)
    mutating func stallForSkip() {
        blockCount = ~blockCount
    }

    /// After an error that lost the compression state: every call throws until `resetBlock()` or `reset()`. A count no
    /// block has, so `decodeNext` never reads at the offset -1.
    @inline(__always)
    mutating func loseState() {
        offset = -1
        blockCount = -1
    }

    /// Ends the block: checks a required size update came, and resets for the next.
    @inline(__always)
    mutating func endBlock() -> DecodedField {
        resetBlock()
        if requiredUpdate >= 0 {
            loseState()
            return DecodedField(error: .missingTableSizeUpdate)
        }
        return DecodedField(status: DecodedField.end)
    }

    /// Fails: the connection's compression state is lost; calls throw until the block or decoder is reset.
    @inline(__always)
    mutating func fail(_ error: HPACKError) -> DecodedField {
        resetBlock()
        loseState()
        return DecodedField(error: error)
    }

    /// Decodes representations from `offset` until one yields a field, or the block ends.
    @usableFromInline
    mutating func decodeNext(_ base: UnsafePointer<UInt8>?, _ count: Int) -> DecodedField {
        var position = offset
        // The same block until it ends: the place kept is in it. (Its address and length: a block refilled in place isn't
        // caught.) Nothing after an error but what the error allows (`blockCount`, `offset`).
        if position != 0 {
            guard unsafe base == blockBase, count == blockCount else {
                return DecodedField(error: .unfinishedBlock)
            }
        } else {
            unsafe blockBase = base
            blockCount = count
        }
        guard position < count, let base = unsafe base else {
            return position == count || count == 0 ? endBlock() : fail(.truncated)
        }
        while true {
            // Unsafe: an unchecked read. Safe: position < count (checked on entry and before each loop).
            let first = Int(unsafe base[position])
            if first >= 0x80 {
                // Indexed field (RFC 7541 §6.1).
                let index = unsafe readPrefixInteger(base, count, &position, first, mask: 0x7F, isWide: false)
                if index < 0 { return fail(index == prefixIntegerTruncated ? .truncated : .integerOverflow) }
                if requiredUpdate >= 0 { return fail(.missingTableSizeUpdate) }
                sawField = true
                var field: DecodedField
                if index <= 61 {
                    guard index > 0 else { return fail(.invalidIndex) }
                    // (Unsafe: an unchecked read. Safe: 1 to 61.)
                    let entry = unsafe statics[index]
                    field = unsafe DecodedField(
                        name: entry.name, nameCount: Int(entry.nameCount), value: entry.value, valueCount: Int(entry.valueCount),
                        knownName: entry.knownName, characters: 3, status: DecodedField.field
                    )
                } else {
                    let dynamic = index &- 61
                    guard dynamic <= table.count else { return fail(.invalidIndex) }
                    let entry = table.entry(at: dynamic)
                    field = unsafe DecodedField(
                        name: table.address(Int(entry.offset)), nameCount: Int(entry.nameCount),
                        value: table.address(entry.valueOffset), valueCount: Int(entry.valueCount),
                        knownName: entry.knownName, characters: entry.flags, status: DecodedField.field
                    )
                }
                offset = position
                return account(field)
            }
            if first & 0xE0 == 0x20 {
                // Dynamic table size update (RFC 7541 §6.3).
                guard !sawField else { return fail(.misplacedTableSizeUpdate) }
                let size = unsafe readPrefixInteger(base, count, &position, first, mask: 0x1F, isWide: false)
                if size < 0 { return fail(size == prefixIntegerTruncated ? .truncated : .integerOverflow) }
                guard size <= maximumTableSizeSetting else { return fail(.tableSizeUpdateTooLarge) }
                if requiredUpdate >= 0 {
                    guard size <= requiredUpdate else { return fail(.missingTableSizeUpdate) }
                    requiredUpdate = -1
                }
                table.setMaximumSize(size)
                offset = position
                guard position < count else { return endBlock() }
                continue
            }
            // Literal (RFC 7541 §6.2): with incremental indexing (01), without indexing (0000), never indexed (0001).
            let field = unsafe literal(base, count, position, first)
            guard field.status == DecodedField.skipped else { return field }
            // Skipped past the limit: on to the next representation in this loop. (It recursed once per skipped
            // literal: with both limits 0, a 1 MiB block of them could overflow a task's stack.)
            position = offset
            guard position < count else { return endBlock() }
        }
    }

    /// A literal field representation at `position`, whose first byte is `first`.
    @inline(__always)
    mutating func literal(_ base: UnsafePointer<UInt8>, _ count: Int, _ start: Int, _ first: Int) -> DecodedField {
        var position = start
        let indexing = first & 0x40 != 0
        let mask = indexing ? 0x3F : 0x0F
        let nameIndex = unsafe readPrefixInteger(base, count, &position, first, mask: mask, isWide: false)
        if nameIndex < 0 { return fail(nameIndex == prefixIntegerTruncated ? .truncated : .integerOverflow) }
        if requiredUpdate >= 0 { return fail(.missingTableSizeUpdate) }
        sawField = true
        var name: UnsafeRawPointer?
        var nameCount: Int
        var known: UInt8
        var characters: UInt8
        var used = 0
        var tooLarge = false
        if nameIndex == 0 {
            let string = unsafe strings.literal(base, count, &position, mask: 0x7F, isWide: false, at: 0)
            if string.status != FieldStringStatus.ok {
                if string.status != FieldStringStatus.tooLarge { return fail(Self.error(string.status)) }
                tooLarge = true
            }
            unsafe name = string.address
            nameCount = string.count
            // Only a Huffman-decoded name is in the scratch buffer (at most its limit: longer is too large), so the
            // value's room there, `scratchLimit + 16 - used`, is at least 16 bytes. A raw name stays in the block and
            // takes none, however long.
            used = string.coding == FieldStringCoding.raw ? 0 : string.count
            if !tooLarge, let address = unsafe name {
                (known, characters) = unsafe lookUpLiteralName(address, nameCount)
            } else {
                (known, characters) = (0xFF, 0)
            }
        } else if nameIndex <= 61 {
            // (Unsafe: an unchecked read. Safe: 1 to 61; 0 has a name of its own.)
            let entry = unsafe statics[nameIndex]
            known = entry.knownName
            unsafe name = entry.name
            nameCount = Int(entry.nameCount)
            characters = DynamicFieldTableEntry.nameIsValid
        } else {
            let dynamic = nameIndex &- 61
            guard dynamic <= table.count else { return fail(.invalidIndex) }
            let entry = table.entry(at: dynamic)
            known = entry.knownName
            unsafe name = table.address(Int(entry.offset))
            nameCount = Int(entry.nameCount)
            characters = entry.flags & DynamicFieldTableEntry.nameIsValid
        }
        let valueString = unsafe strings.literal(base, count, &position, mask: 0x7F, isWide: false, at: used, skips: tooLarge)
        if valueString.status != FieldStringStatus.ok {
            if valueString.status != FieldStringStatus.tooLarge { return fail(Self.error(valueString.status)) }
            tooLarge = true
        }
        var value = unsafe valueString.address
        let valueCount = valueString.count
        offset = position
        if tooLarge {
            // Larger than the scratch, which is at least the table's setting: an entry would empty the table.
            if indexing { table.removeAll() }
            listSize = Int.max / 2
            if exceededLimit { return DecodedField(status: DecodedField.skipped) }
            exceededLimit = true
            stallForSkip()
            return DecodedField(error: .headerListTooLarge)
        }
        if valueString.isValidValue { characters |= DynamicFieldTableEntry.valueIsValid }
        if indexing {
            let number = unsafe table.insert(name: name, nameCount: nameCount, knownName: known, value: value, valueCount: valueCount,
                                             flags: characters)
            if number >= 0 {
                // The entry's own bytes: the name it was given may have been an evicted entry's, now overwritten.
                let entry = table.entry(number: number)
                unsafe name = table.address(Int(entry.offset))
                unsafe value = table.address(entry.valueOffset)
            }
        }
        let status = first & 0xF0 == 0x10 ? DecodedField.neverIndexedField : DecodedField.field
        // Unsafe: unchecked unwraps. Safe: past the too-large case, both strings have addresses (decoded or in the block).
        return account(unsafe DecodedField(
            name: name.unsafelyUnwrapped, nameCount: nameCount, value: value.unsafelyUnwrapped, valueCount: valueCount,
            knownName: known, characters: characters, status: status
        ))
    }

    /// Adds a field to the block's header list size, failing (once per block) past the limit.
    @inline(__always)
    mutating func account(_ field: DecodedField) -> DecodedField {
        listSize &+= field.nameCount &+ field.valueCount &+ 32
        if listSize > maximumHeaderListSize, !exceededLimit {
            exceededLimit = true
            stallForSkip()
            return DecodedField(error: .headerListTooLarge)
        }
        return field
    }

    /// Where strings are decoded.
    @inline(__always) var strings: FieldStringScratch { unsafe FieldStringScratch(scratch, limit: scratchLimit) }

    /// The error of a string that couldn't be read, but for `tooLarge`, which the block goes on after.
    static func error(_ status: UInt8) -> HPACKError {
        switch status {
        case FieldStringStatus.truncated: .truncated
        case FieldStringStatus.integerOverflow: .integerOverflow
        case FieldStringStatus.invalidHuffmanCode: .invalidHuffmanCode
        default: .headerListTooLarge
        }
    }
}

// A decoder owns its memory alone (it's noncopyable), so moving it to another task is safe.
extension HPACKDecoder: @unchecked Sendable {}
