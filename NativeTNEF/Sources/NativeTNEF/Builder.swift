import Bytes
import Disk

/// What's gathered of one attachment as its attributes go by.
private struct Draft {
    var title = StoredName()
    var long = StoredName()
    var short = StoredName()
    var display = StoredName()
    var modified: Timestamp?
    var created: Timestamp?
    /// MAPI's times are UTC; the attributes' are local.
    var propertyModified: Timestamp?
    var propertyCreated: Timestamp?
    var method: UInt32 = 0
    /// `attAttachRendData` says an OLE object (AttachTypeOle): its data is a property's, and `attAttachData` a picture of it.
    var isOLE = false
    /// `attAttachData`, and the attachment's properties: either may hold the data, and the one that does is summed with it.
    var dataAttribute: Attribute?
    var properties: Attribute?
    /// The data a property holds, and whether it's an embedded message (its stream, after the identifier).
    var object: Range<Int>?
    var isMessage = false
    var isTruncated = false
    var exists = false
}

/// Reads a stream and the messages inside it into records; run once to count, once to fill.
struct Builder {
    let isCounting: Bool
    var count = 0
    /// The numbered names' stems, made at the first collision.
    private var families: NameTable?
    /// An upper bound on the names' bytes.
    var nameBound = 0
    var records: [Record] = []
    var names: [UInt8] = []
    var table = NameTable(count: 0)
    var damage: TNEFError?
    private var dosTimes = DOSTimeConverter()

    init(isCounting: Bool) {
        self.isCounting = isCounting
    }

    private mutating func report(_ error: TNEFError) {
        if damage == nil { damage = error }
    }

    /// Sums an attribute that isn't an entry's data, and reports it if it's wrong.
    private mutating func check(_ attribute: Attribute, in bytes: RawSpan) {
        guard !isCounting, !attribute.isTruncated else { return }
        // Legacy writers got the message class's wrong (MS-OXTNEF 2.3.3.4).
        guard attribute.id != AttributeID.messageClass, attribute.id != AttributeID.originalMessageClass else { return }
        let actual = AttributeSum.checksum(bytes.extracting(attribute.data))
        if actual != attribute.checksum {
            report(.checksumMismatch("attribute \(String(attribute.id, radix: 16)) at offset \(attribute.data.lowerBound)", expected: attribute.checksum, actual: actual))
        }
    }

    /// Reads the attributes in `range`: a message, its attachments appended under the path `parent`.
    mutating func message(_ range: Range<Int>, in bytes: RawSpan, parent: Range<Int>, parentBound: Int, depth: Int, codePage: UInt32) {
        var walker = AttributeWalker(position: range.lowerBound, end: range.upperBound)
        var codePage = codePage
        var statedCodePage = false
        var draft = Draft()
        while true {
            let attribute: Attribute
            do throws(TNEFError) {
                guard let next = try walker.next(in: bytes) else { break }
                attribute = next
            } catch {
                report(error)
                break
            }
            if attribute.isTruncated { report(.truncated("the attribute at offset \(attribute.data.lowerBound)")) }
            if attribute.level == 1 {
                check(attribute, in: bytes)
                switch attribute.id {
                case AttributeID.oemCodepage where attribute.data.count >= 4:
                    let stated = bytes.le32(at: attribute.data.lowerBound)
                    if stated != 0 {
                        codePage = stated
                        statedCodePage = true
                    }
                case AttributeID.messageProperties:
                    // The fallback where there's no OEM code page. Read either way: what's wrong with the list is the same.
                    if let stated = codePageProperty(attribute, in: bytes), !statedCodePage { codePage = stated }
                default: break
                }
                continue
            }
            if attribute.id == AttributeID.attachRenderData {
                finish(&draft, in: bytes, parent: parent, parentBound: parentBound, depth: depth, codePage: codePage)
                draft = Draft()
                draft.exists = true
                draft.isOLE = attribute.data.count >= 2 && bytes.le16(at: attribute.data.lowerBound) == 2
                check(attribute, in: bytes)
                continue
            }
            draft.exists = true
            if attribute.isTruncated { draft.isTruncated = true }
            switch attribute.id {
            case AttributeID.attachData:
                if let previous = draft.dataAttribute { check(previous, in: bytes) }
                draft.dataAttribute = attribute
                continue
            case AttributeID.attachment:
                if let previous = draft.properties { check(previous, in: bytes) }
                draft.properties = attribute
                // An object the replaced list held is outside this one.
                draft.object = nil
                draft.isMessage = false
                read(attribute, into: &draft, in: bytes)
                continue
            case AttributeID.attachTitle:
                draft.title = StoredName(range: attribute.data)
            case AttributeID.attachTransportFilename where draft.title.isEmpty:
                draft.title = StoredName(range: attribute.data)
            case AttributeID.attachModifyDate:
                draft.modified = date(attribute.data, in: bytes)
            case AttributeID.attachCreateDate:
                draft.created = date(attribute.data, in: bytes)
            default: break
            }
            check(attribute, in: bytes)
        }
        finish(&draft, in: bytes, parent: parent, parentBound: parentBound, depth: depth, codePage: codePage)
    }

    private mutating func codePageProperty(_ attribute: Attribute, in bytes: RawSpan) -> UInt32? {
        var internet: UInt32?, message: UInt32?
        do throws(TNEFError) {
            var walker = try PropertyWalker(attribute.data, in: bytes)
            while let property = try walker.next(in: bytes) {
                guard property.type == PropertyType.int32, property.value.count == 4 else { continue }
                if property.id == PropertyID.internetCodepage { internet = bytes.le32(at: property.value.lowerBound) }
                if property.id == PropertyID.messageCodepage { message = bytes.le32(at: property.value.lowerBound) }
            }
        } catch {
            report(error)
        }
        // MS-OXTNEF 2.3.3.2 names the Internet's; the message's is what's left.
        return internet ?? message
    }

    private mutating func read(_ attribute: Attribute, into draft: inout Draft, in bytes: RawSpan) {
        do throws(TNEFError) {
            var walker = try PropertyWalker(attribute.data, in: bytes)
            while let property = try walker.next(in: bytes) {
                let isString = property.type == PropertyType.string8 || property.type == PropertyType.unicode
                let name = StoredName(range: property.value, isUnicode: property.type == PropertyType.unicode)
                switch property.id {
                // A UTF-16 value is never replaced by an 8-bit one.
                case PropertyID.attachLongFilename where isString && (name.isUnicode || !draft.long.isUnicode): draft.long = name
                case PropertyID.attachFilename where isString && (name.isUnicode || !draft.short.isUnicode): draft.short = name
                case PropertyID.displayName where isString && (name.isUnicode || !draft.display.isUnicode): draft.display = name
                case PropertyID.attachMethod where property.type == PropertyType.int32 && property.value.count == 4:
                    draft.method = bytes.le32(at: property.value.lowerBound)
                case PropertyID.creationTime where property.type == PropertyType.time && property.value.count == 8:
                    draft.propertyCreated = fileTime(property.value, in: bytes)
                case PropertyID.lastModificationTime where property.type == PropertyType.time && property.value.count == 8:
                    draft.propertyModified = fileTime(property.value, in: bytes)
                case PropertyID.attachData where property.type == PropertyType.object && property.value.count >= 16:
                    let start = property.value.lowerBound
                    draft.isMessage = bytes.le64(at: start) == Stream.messageInterface.0 && bytes.le64(at: start + 8) == Stream.messageInterface.1
                    // The object's bytes after its interface: an embedded message's stream, or an OLE storage.
                    draft.object = (start + 16)..<property.value.upperBound
                case PropertyID.attachData where property.type == PropertyType.binary:
                    draft.object = property.value
                    draft.isMessage = false
                default: break
                }
            }
        } catch {
            report(error)
            if case .truncated = error, draft.dataAttribute == nil { draft.isTruncated = true }
        }
    }

    private func fileTime(_ range: Range<Int>, in bytes: RawSpan) -> Timestamp? {
        let value = bytes.le64(at: range.lowerBound)
        return value == 0 ? nil : Timestamp(windowsFileTime: value)
    }

    /// `dtr`: year, month, day, hour, minute, second, weekday, 16 bits each; local time.
    private mutating func date(_ range: Range<Int>, in bytes: RawSpan) -> Timestamp? {
        guard range.count >= 12 else { return nil }
        func field(_ index: Int) -> Int { Int(bytes.le16(at: range.lowerBound + 2 * index)) }
        let year = field(0), month = field(1), day = field(2), hour = field(3), minute = field(4), second = field(5)
        guard (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        guard (1980...2107).contains(year) else {
            // Outside MS-DOS's years: read as UTC.
            return (1601...9999).contains(year)
                ? Timestamp(seconds: UTCDateTime.secondsSince1970(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
                : nil
        }
        let dosDate = UInt16(truncatingIfNeeded: (year - 1980) << 9 | month << 5 | day)
        let dosTime = UInt16(truncatingIfNeeded: hour << 11 | minute << 5 | second >> 1)
        return Timestamp(seconds: dosTimes.time(dosDate: dosDate, dosTime: dosTime) + Int64(second & 1))
    }

    /// Makes the attachment's record, and reads the message it is, if it is one.
    private mutating func finish(
        _ draft: inout Draft, in bytes: RawSpan, parent: Range<Int>, parentBound: Int, depth: Int, codePage: UInt32
    ) {
        guard draft.exists else { return }
        var isMessage = draft.object != nil && draft.isMessage && draft.method != 6
        // The embedded message's stream has its own signature and key.
        if isMessage, let object = draft.object, !TNEFArchive.hasMagic(bytes.extracting(object)) {
            report(.invalid("embedded message at offset \(object.lowerBound)"))
            isMessage = false
        }
        if isMessage, let object = draft.object, let version = TNEFArchive.unsupportedVersion(bytes, in: object) {
            report(.unsupportedVersion(version))
            isMessage = false
        }
        if isMessage, depth + 1 >= Stream.maximumDepth {
            report(.nestedTooDeeply)
            isMessage = false
        }
        let subject = isMessage ? subjectName(draft.object!, in: bytes, codePage: codePage) : StoredName()
        let candidates: InlineArray<5, StoredName> = [draft.long, draft.short, draft.title, draft.display, subject]
        // Three bytes of UTF-8 a byte of 1252, at most; 'Untitled', a number, and a separator.
        var nameBytes = 0
        for index in candidates.indices { nameBytes = max(nameBytes, min(candidates[index].range.count, 1024) * 3) }
        let bound = parentBound + min(nameBytes, MacNames.maximumByteCount) + 32
        // Every entry's path holds its folders': a small file of thousands of attachments deep inside messages with long names
        // would take gigabytes of them.
        guard nameBound + bound <= max(16 << 20, bytes.byteCount * 4) else {
            report(.invalid("list of attachments: their paths take too much memory"))
            return
        }
        count += 1
        nameBound += bound

        // The data: a property's object, else `attAttachData` (which a message or OLE object's writer may leave as a
        // rendering, ignored then).
        let holder = draft.object != nil ? draft.properties : draft.dataAttribute
        let loser = draft.object != nil ? draft.dataAttribute : draft.properties
        if let loser { check(loser, in: bytes) }
        var record = Record()
        record.kind = isMessage ? .directory : .file
        // By reference (`PidTagAttachMethod` 2, 3, 4) there's a path and no data. Else an attachment of no length still has
        // its `attAttachData`: with neither that nor a property's, it's lost.
        if !isMessage, AttachMethod.byReference.contains(draft.method), draft.object?.isEmpty ?? true, holder?.data.isEmpty ?? true {
            record.lack = .storedElsewhere
        } else if !isMessage, holder == nil || draft.object == nil && (draft.isOLE || draft.method == 6) {
            // (MS-OXTNEF 2.3.3.7: an OLE object's `attAttachData` isn't its data.)
            record.lack = .noData
        }
        record.modified = draft.propertyModified ?? draft.modified
        record.created = draft.propertyCreated ?? draft.created
        record.isTruncated = draft.isTruncated
        if isMessage {
            if let holder { check(holder, in: bytes) }
        } else if let holder {
            record.payload = draft.object ?? holder.data
            if !holder.isTruncated {
                // The attribute's sum, less what of it isn't the data.
                var others = AttributeSum.checksum(bytes.extracting(holder.data.lowerBound..<record.payload.lowerBound))
                others = AttributeSum.checksum(bytes.extracting(record.payload.upperBound..<holder.data.upperBound), continuing: others)
                record.sum = holder.checksum &- others
                record.hasSum = true
            }
        }
        var isUnread = false
        let path = isCounting ? 0..<0 : appendPath(candidates, parent: parent, codePage: codePage, in: bytes, isUnread: &isUnread)
        if isUnread { report(.unreadableName(String(decoding: names[path], as: UTF8.self), codePage: codePage)) }
        if !isCounting {
            record.path = path
            records.append(record)
        }
        if isMessage {
            let object = draft.object!
            message(
                (object.lowerBound + Stream.headerSize)..<object.upperBound, in: bytes, parent: path, parentBound: bound,
                depth: depth + 1, codePage: codePage
            )
        }
    }

    /// The embedded message's subject, from its properties or `attSubject`, in its own code page.
    private func subjectName(_ object: Range<Int>, in bytes: RawSpan, codePage: UInt32) -> StoredName {
        var walker = AttributeWalker(position: object.lowerBound + Stream.headerSize, end: object.upperBound)
        var subject = StoredName()
        var codePage = codePage, statedCodePage = false
        do throws(TNEFError) {
            while let attribute = try walker.next(in: bytes), attribute.level == 1 {
                if attribute.id == AttributeID.oemCodepage, attribute.data.count >= 4, bytes.le32(at: attribute.data.lowerBound) != 0 {
                    codePage = bytes.le32(at: attribute.data.lowerBound)
                    statedCodePage = true
                } else if attribute.id == AttributeID.subject, !subject.isUnicode {
                    subject = StoredName(range: attribute.data)
                } else if attribute.id == AttributeID.messageProperties {
                    var properties = try PropertyWalker(attribute.data, in: bytes)
                    var internet: UInt32?, message: UInt32?
                    while let property = try properties.next(in: bytes) {
                        if property.type == PropertyType.int32, property.value.count == 4 {
                            if property.id == PropertyID.internetCodepage { internet = bytes.le32(at: property.value.lowerBound) }
                            if property.id == PropertyID.messageCodepage { message = bytes.le32(at: property.value.lowerBound) }
                        }
                        guard property.id == PropertyID.subject,
                              property.type == PropertyType.unicode || property.type == PropertyType.string8 && subject.isEmpty
                        else { continue }
                        subject = StoredName(range: property.value, isUnicode: property.type == PropertyType.unicode)
                    }
                    if !statedCodePage, let stated = internet ?? message { codePage = stated }
                }
            }
        } catch {
            // The message's walk reports it.
        }
        subject.codePage = codePage
        return subject
    }

    /// Appends the entry's path to ``names``: the first usable name, numbered if it's taken. Where the code page has no
    /// table, the UTF-16 names are tried first.
    private mutating func appendPath(
        _ candidates: InlineArray<5, StoredName>, parent: Range<Int>, codePage: UInt32, in bytes: RawSpan, isUnread: inout Bool
    ) -> Range<Int> {
        let start = names.count
        if !parent.isEmpty {
            for index in parent { names.append(names[index]) }
            names.append(UInt8(ascii: "/"))
        }
        let base = names.count
        var found = false
        // Two passes: UTF-16 first and then the rest, where the code page has no table; else one pass of all.
        var unicodeOnly = !Names.hasTable(codePage)
        while !found {
            for index in candidates.indices where !candidates[index].isEmpty && (!unicodeOnly || candidates[index].isUnicode) {
                found = Names.append(candidates[index], codePage: codePage, in: bytes, to: &names, isUnread: &isUnread)
                if found { break }
            }
            if !unicodeOnly { break }
            unicodeOnly = false
        }
        if !found {
            isUnread = false
            names.append(contentsOf: "Untitled".utf8)
        }
        if !table.insert(names.span.bytes.extracting(start...)).isNew { number(names: base, path: start) }
        return start..<names.count
    }

    /// Makes the component from `base` one of its own, `a 2.txt`, the number before the extension and within a name's
    /// length. The next number is kept by the stem as it's written, cut to leave any number room: so a name tried once
    /// isn't tried again, whatever the names.
    private mutating func number(names base: Int, path start: Int) {
        let component = [UInt8](names[base...])
        let suffix = Names.extensionLength(component, from: 0)
        // " 4294967295".
        var end = min(component.count - suffix, max(MacNames.maximumByteCount - suffix - 11, 1))
        while end > 0, end < component.count, component[end] & 0xC0 == 0x80 { end -= 1 }
        func write(_ digits: String, to names: inout [UInt8]) {
            names.removeSubrange(base...)
            names.append(contentsOf: component[..<end])
            names.append(contentsOf: digits.utf8)
            names.append(contentsOf: component.suffix(suffix))
        }
        write("", to: &names)
        var families = families ?? NameTable(count: table.next.capacity)
        let family = families.insert(names.span.bytes.extracting(start...)).index
        while true {
            write(" \(families.next[family])", to: &names)
            families.next[family] += 1
            if table.insert(names.span.bytes.extracting(start...)).isNew { break }
        }
        self.families = families
    }
}
