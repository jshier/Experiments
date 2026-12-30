import BytesMacrosPlugin
import MacroTesting
import SnapshotTesting
import SwiftSyntaxBuilder
import SwiftSyntaxMacroExpansion
import Testing

@Suite(.macros([
    "JSONRecord": MacroSpec(type: JSONRecordMacro.self, conformances: ["JSONReadable", "JSONWritable", "JSONObjectValue"]), "JSONName": MacroSpec(type: FieldMarkerMacro.self),
    "JSONUnknown": MacroSpec(type: FieldMarkerMacro.self),
], record: .missing))
struct JSONEnumExpansionTests {
    @Test func `values as Codable has them`() {
        assertMacro {
            """
            @JSONRecord(names: .snakeCase) public enum Shape: Codable {
                case circle(radius: Double)
                case topLeft(Int, cornerRadius: Int? = 4, `in`: Int)
                @JSONName("nothing") case empty
            }
            """
        } expansion: {
            #"""
            public enum Shape: Codable {
                case circle(radius: Double)
                case topLeft(Int, cornerRadius: Int? = 4, `in`: Int)
                case empty
            }

            extension Shape: JSONReadable {
                public static func read(from _source: inout JSONScanner) -> Self? {
                    func _read0(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        let _start = _scanner._offset
                        var _member0: (Double)? = nil
                        if _scanner.beginObject() {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                                case 0 where _scanner._takeName("radius\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "radius")
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Double).self) else {
                                        _scanner._fail(in: "radius")
                                        break members
                                    }
                                    _member0 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Double).valueIfMissing else {
                            _scanner._failMissing("radius", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.circle(radius: _value0)
                    }
                    func _read1(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        let _start = _scanner._offset
                        var _member0: (Int)? = nil
                        var _member1: (Int?)? = nil
                        var _member2: (Int)? = nil
                        if _scanner.beginObject() {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 2) {
                                case 0 where _scanner._takeName("in\u{22}"):
                                    2
                                case 1 where _scanner._takeName("_0\u{22}"):
                                    0
                                case 2 where _scanner._takeName("corner_radius\u{22}"):
                                    1
                                default:
                                    _scanner._otherName(in: "_0\u{0}corner_radius\u{0}in")
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Int).self) else {
                                        _scanner._fail(in: "_0")
                                        break members
                                    }
                                    _member0 = _value
                                case 1 where _member1 == nil:
                                    guard let _value = _scanner.read((Int?).self) else {
                                        _scanner._fail(in: "corner_radius")
                                        break members
                                    }
                                    _member1 = _value
                                case 2 where _member2 == nil:
                                    guard let _value = _scanner.read((Int).self) else {
                                        _scanner._fail(in: "in")
                                        break members
                                    }
                                    _member2 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Int).valueIfMissing else {
                            _scanner._failMissing("_0", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        let _value1: Int? = _member1 ?? (4)
                        guard let _value2 = _member2 ?? (Int).valueIfMissing else {
                            _scanner._failMissing("in", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.topLeft(_value0, cornerRadius: _value1, in: _value2)
                    }
                    func _read2(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        if _scanner.beginObject() {
                            members: repeat {
                                _ = _scanner.memberName()
                                guard _scanner.skipValue() else {
                                    break
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        return Self.empty
                    }
                    var _scanner = _source
                    let _start = _scanner._offset
                    var _case = -1, _result: Self? = nil
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 2) {
                            case 0 where _scanner._takeName("nothing\u{22}"):
                                2
                            case 1 where _scanner._takeName("top_left\u{22}"):
                                1
                            case 3 where _scanner._takeName("circle\u{22}"):
                                0
                            default:
                                _scanner._otherName(in: "circle\u{0}top_left\u{0}nothing")
                            }
                            // (Of two with one name the first counts.)
                            guard _index >= 0, _index != _case else {
                                guard _scanner.skipValue() else {
                                    break members
                                }
                                continue members
                            }
                            guard _case < 0 else {
                                _scanner._refuse("two cases of Shape", at: _scanner._offset)
                                break members
                            }
                            _case = _index
                            var _copy = _scanner
                            switch _index {
                            case 0:
                                _result = _read0(&_copy)
                                if _result == nil {
                                    _copy._fail(in: "circle")
                                }
                            case 1:
                                _result = _read1(&_copy)
                                if _result == nil {
                                    _copy._fail(in: "top_left")
                                }
                            default:
                                _result = _read2(&_copy)
                                if _result == nil {
                                    _copy._fail(in: "nothing")
                                }
                            }
                            _scanner._resume(at: _copy._offset)
                            guard !_scanner.hasFailed else {
                                break members
                            }
                        } while _scanner.nextMember()
                    }
                    if _case < 0, !_scanner.hasFailed {
                        _scanner._refuse("no case of Shape", at: _start)
                    }
                    _source._resume(at: _scanner._offset)
                    return _scanner.hasFailed ? nil : _result
                }
            }

            extension Shape: JSONWritable {
                public func write(to _writer: inout JSONTextWriter) {
                    switch self {
                    case let .circle(_value0):
                        _writer._write(literal: "{\u{22}circle\u{22}:{\u{22}radius\u{22}:")
                        _value0.write(to: &_writer)
                        _writer._write(literal: "}}")
                    case let .topLeft(_value0, _value1, _value2):
                        _writer._write(literal: "{\u{22}top_left\u{22}:{\u{22}_0\u{22}:")
                        _value0.write(to: &_writer)
                        _writer._write(literal: ",\u{22}corner_radius\u{22}:")
                        _value1.write(to: &_writer)
                        _writer._write(literal: ",\u{22}in\u{22}:")
                        _value2.write(to: &_writer)
                        _writer._write(literal: "}}")
                    case .empty:
                        _writer._write(literal: "{\u{22}nothing\u{22}:{}}")
                    }
                }
            }
            """#
        }
    }

    @Test func `unknown members refused`() {
        assertMacro {
            """
            @JSONRecord(unknownMembers: .refused, uses: .reading) enum Shape {
                case circle(radius: Double?), empty
            }
            """
        } expansion: {
            #"""
            enum Shape {
                case circle(radius: Double?), empty
            }

            extension Shape: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    func _read0(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        let _start = _scanner._offset
                        var _member0: (Double?)? = nil
                        if _scanner.beginObject() {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                                case 0 where _scanner._takeName("radius\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "radius", isRefused: true)
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Double?).self) else {
                                        _scanner._fail(in: "radius")
                                        break members
                                    }
                                    _member0 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Double?).valueIfMissing else {
                            _scanner._failMissing("radius", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.circle(radius: _value0)
                    }
                    func _read1(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        if _scanner.beginObject() {
                            members: repeat {
                                let _name = _scanner.memberName()
                                _scanner._failUnknown(_name)
                                guard _scanner.skipValue() else {
                                    break
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        return Self.empty
                    }
                    var _scanner = _source
                    let _start = _scanner._offset
                    var _case = -1, _result: Self? = nil
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                            case 0 where _scanner._takeName("empty\u{22}"):
                                1
                            case 1 where _scanner._takeName("circle\u{22}"):
                                0
                            default:
                                _scanner._otherName(in: "circle\u{0}empty", isRefused: true)
                            }
                            // (Of two with one name the first counts.)
                            guard _index >= 0, _index != _case else {
                                guard _scanner.skipValue() else {
                                    break members
                                }
                                continue members
                            }
                            guard _case < 0 else {
                                _scanner._refuse("two cases of Shape", at: _scanner._offset)
                                break members
                            }
                            _case = _index
                            var _copy = _scanner
                            switch _index {
                            case 0:
                                _result = _read0(&_copy)
                                if _result == nil {
                                    _copy._fail(in: "circle")
                                }
                            default:
                                _result = _read1(&_copy)
                                if _result == nil {
                                    _copy._fail(in: "empty")
                                }
                            }
                            _scanner._resume(at: _copy._offset)
                            guard !_scanner.hasFailed else {
                                break members
                            }
                        } while _scanner.nextMember()
                    }
                    if _case < 0, !_scanner.hasFailed {
                        _scanner._refuse("no case of Shape", at: _start)
                    }
                    _source._resume(at: _scanner._offset)
                    return _scanner.hasFailed ? nil : _result
                }
            }
            """#
        }
    }

    @Test func `a tag among the members`() {
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Event<Body> {
                case push(Body)
                case moved(x: Int, y: Int?)
                case ping
            }
            """
        } expansion: {
            #"""
            enum Event<Body> {
                case push(Body)
                case moved(x: Int, y: Int?)
                case ping
            }

            extension Event: JSONReadable where Body: JSONReadable & JSONObjectValue {
                static func read(from _source: inout JSONScanner) -> Self? {
                    func _read1(_ _source: inout JSONScanner, _ _tag: Int, _ _start: Int) -> Self? {
                        var _scanner = _source
                        var _member0: (Int)? = nil
                        var _member1: (Int?)? = nil
                        if _scanner._beginMembers(after: _tag, from: _start) {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0x6E789E6A7D485921, bits: 1) {
                                case 0 where _scanner._takeName("y\u{22}"):
                                    1
                                case 1 where _scanner._takeName("x\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "x\u{0}y")
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Int).self) else {
                                        _scanner._fail(in: "x")
                                        break members
                                    }
                                    _member0 = _value
                                case 1 where _member1 == nil:
                                    guard let _value = _scanner.read((Int?).self) else {
                                        _scanner._fail(in: "y")
                                        break members
                                    }
                                    _member1 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Int).valueIfMissing else {
                            _scanner._failMissing("x", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        guard let _value1 = _member1 ?? (Int?).valueIfMissing else {
                            _scanner._failMissing("y", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.moved(x: _value0, y: _value1)
                    }
                    func _read2(_ _source: inout JSONScanner, _ _tag: Int, _ _start: Int) -> Self? {
                        var _scanner = _source
                        if _scanner._beginMembers(after: _tag, from: _start) {
                            members: repeat {
                                _ = _scanner.memberName()
                                guard _scanner.skipValue() else {
                                    break
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        return Self.ping
                    }
                    var _scanner = _source
                    let _start = _scanner._offset
                    let _tag = _scanner._beginTagged("type\u{22}")
                    let _case: Int = switch _scanner._slot(0x6E789E6A7D485921, bits: 2) {
                    case 1 where _scanner._takeString("ping\u{22}"):
                        2
                    case 2 where _scanner._takeString("push\u{22}"):
                        0
                    case 3 where _scanner._takeString("moved\u{22}"):
                        1
                    default:
                        _scanner._otherTag(in: "push\u{0}moved\u{0}ping", of: "Event", tag: "type")
                    }
                    switch _case {
                    case 0:
                        let _value = _scanner._readRecord((Body).self, tag: _tag, from: _start)
                        _source._resume(at: _scanner._offset)
                        guard let _value0 = _value else {
                            return nil
                        }
                        return Self.push(_value0)
                    case 1:
                        _source._resume(at: _scanner._offset)
                        return _read1(&_source, _tag, _start)
                    case 2:
                        _source._resume(at: _scanner._offset)
                        return _read2(&_source, _tag, _start)
                    default:
                        _source._resume(at: -1)
                        return nil
                    }
                }
            }

            extension Event: JSONWritable where Body: JSONWritable & JSONObjectValue {
                func write(to _writer: inout JSONTextWriter) {
                    switch self {
                    case let .push(_value0):
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}push\u{22}")
                        _writer._writeMembers(_value0)
                    case let .moved(_value0, _value1):
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}moved\u{22},\u{22}x\u{22}:")
                        _value0.write(to: &_writer)
                        if !_value1.isOmittedAsMember {
                            _writer._write(literal: ",\u{22}y\u{22}:")
                            _value1.write(to: &_writer)
                        }
                        _writer._write(literal: "}")
                    case .ping:
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}ping\u{22}}")
                    }
                }
            }
            """#
        }
    }

    @Test func `a tag among members that are refused otherwise`() {
        assertMacro {
            """
            @JSONRecord(tag: "type", unknownMembers: .refused, uses: .reading) indirect enum Event {
                case moved(x: Int, before: Event?)
                case ping
                @JSONUnknown case other
            }
            """
        } expansion: {
            #"""
            indirect enum Event {
                case moved(x: Int, before: Event?)
                case ping
                case other
            }

            extension Event: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    func _read0(_ _source: inout JSONScanner, _ _tag: Int, _ _start: Int) -> Self? {
                        var _scanner = _source
                        var _member0: (Int)? = nil
                        var _member1: (Event?)? = nil
                        if _scanner._beginMembers(after: _tag, from: _start) {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0x6E789E6A7D485921, bits: 2) {
                                case 0 where _scanner._takeName("type\u{22}"):
                                    2
                                case 1 where _scanner._takeName("before\u{22}"):
                                    1
                                case 3 where _scanner._takeName("x\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "x\u{0}before\u{0}type", isRefused: true)
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Int).self) else {
                                        _scanner._fail(in: "x")
                                        break members
                                    }
                                    _member0 = _value
                                case 1 where _member1 == nil:
                                    guard let _value = _scanner.read((Event?).self) else {
                                        _scanner._fail(in: "before")
                                        break members
                                    }
                                    _member1 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Int).valueIfMissing else {
                            _scanner._failMissing("x", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        guard let _value1 = _member1 ?? (Event?).valueIfMissing else {
                            _scanner._failMissing("before", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.moved(x: _value0, before: _value1)
                    }
                    func _read1(_ _source: inout JSONScanner, _ _tag: Int, _ _start: Int) -> Self? {
                        var _scanner = _source
                        if _scanner._beginMembers(after: _tag, from: _start) {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                                case 0 where _scanner._takeName("type\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "type", isRefused: true)
                                }
                                guard _index >= 0, _scanner.skipValue() else {
                                    break
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        return Self.ping
                    }
                    var _scanner = _source
                    let _start = _scanner._offset
                    let _tag = _scanner._beginTagged("type\u{22}")
                    let _case: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                    case 0 where _scanner._takeString("moved\u{22}"):
                        0
                    case 1 where _scanner._takeString("ping\u{22}"):
                        1
                    default:
                        _scanner._otherTag(in: "moved\u{0}ping", of: "Event", tag: "type", unknown: 2)
                    }
                    switch _case {
                    case 0:
                        _source._resume(at: _scanner._offset)
                        return _read0(&_source, _tag, _start)
                    case 1:
                        _source._resume(at: _scanner._offset)
                        return _read1(&_source, _tag, _start)
                    case 2:
                        while _scanner.nextMember() {
                            _ = _scanner.memberName()
                            guard _scanner.skipValue() else {
                                break
                            }
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        return Self.other
                    default:
                        _source._resume(at: -1)
                        return nil
                    }
                }
            }
            """#
        }
    }

    @Test func `a tag and a content`() {
        assertMacro {
            """
            @JSONRecord(tag: "type", content: "data") enum Reply {
                case push(Push)
                case limit(Int? = 20)
                case moved(x: Int, y: Int?)
                case ping
                @JSONUnknown case other(String)
            }
            """
        } expansion: {
            #"""
            enum Reply {
                case push(Push)
                case limit(Int? = 20)
                case moved(x: Int, y: Int?)
                case ping
                case other(String)
            }

            extension Reply: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    func _read2(_ _source: inout JSONScanner) -> Self? {
                        var _scanner = _source
                        let _start = _scanner._offset
                        var _member0: (Int)? = nil
                        var _member1: (Int?)? = nil
                        if _scanner.beginObject() {
                            members: repeat {
                                let _index: Int = switch _scanner._slot(0x6E789E6A7D485921, bits: 1) {
                                case 0 where _scanner._takeName("y\u{22}"):
                                    1
                                case 1 where _scanner._takeName("x\u{22}"):
                                    0
                                default:
                                    _scanner._otherName(in: "x\u{0}y")
                                }
                                switch _index {
                                case 0 where _member0 == nil:
                                    guard let _value = _scanner.read((Int).self) else {
                                        _scanner._fail(in: "x")
                                        break members
                                    }
                                    _member0 = _value
                                case 1 where _member1 == nil:
                                    guard let _value = _scanner.read((Int?).self) else {
                                        _scanner._fail(in: "y")
                                        break members
                                    }
                                    _member1 = _value
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            } while _scanner.nextMember()
                        }
                        _source._resume(at: _scanner._offset)
                        guard !_scanner.hasFailed else {
                            return nil
                        }
                        guard let _value0 = _member0 ?? (Int).valueIfMissing else {
                            _scanner._failMissing("x", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        guard let _value1 = _member1 ?? (Int?).valueIfMissing else {
                            _scanner._failMissing("y", at: _start)
                            _source._resume(at: -1)
                            return nil
                        }
                        return Self.moved(x: _value0, y: _value1)
                    }
                    var _scanner = _source
                    let _start = _scanner._offset
                    func _readContent(_ _case: Int, _ _source: inout JSONScanner) -> Self? {
                        switch _case {
                        case 0:
                            guard let _value0 = _source.read((Push).self) else {
                                return nil
                            }
                            return Self.push(_value0)
                        case 1:
                            guard let _value0 = _source.read((Int?).self) else {
                                return nil
                            }
                            return Self.limit(_value0)
                        default:
                            return _read2(&_source)
                        }
                    }
                    var _case = -1, _content = -1, _result: Self? = nil
                    var _text = -1
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                            case 0 where _scanner._takeName("type\u{22}"):
                                0
                            case 1 where _scanner._takeName("data\u{22}"):
                                1
                            default:
                                _scanner._otherName(in: "type\u{0}data")
                            }
                            switch _index {
                            case 0 where _case < 0:
                                _text = _scanner._offset
                                _case = switch _scanner._slot(0x1B39896A67DB664F, bits: 2) {
                                case 0 where _scanner._takeString("ping\u{22}"):
                                    3
                                case 1 where _scanner._takeString("limit\u{22}"):
                                    1
                                case 2 where _scanner._takeString("moved\u{22}"):
                                    2
                                case 3 where _scanner._takeString("push\u{22}"):
                                    0
                                default:
                                    _scanner._otherTag(in: "push\u{0}limit\u{0}moved\u{0}ping", of: "Reply", tag: "type", unknown: 4)
                                }
                                guard _case >= 0 else {
                                    break members
                                }
                            case 1 where _content < 0:
                                _content = _scanner._offset
                                switch _case {
                                case 0, 1, 2:
                                    var _copy = _scanner
                                    _result = _readContent(_case, &_copy)
                                    if _result == nil {
                                        _copy._fail(in: "data")
                                    }
                                    _scanner._resume(at: _copy._offset)
                                    guard !_scanner.hasFailed else {
                                        break members
                                    }
                                default:
                                    guard _scanner.skipValue() else {
                                        break members
                                    }
                                }
                            default:
                                guard _scanner.skipValue() else {
                                    break members
                                }
                            }
                        } while _scanner.nextMember()
                    }
                    if _case < 0, !_scanner.hasFailed {
                        _scanner._failMissing("type", at: _start)
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    if let _result {
                        return _result
                    }
                    switch _case {
                    case 3:
                        return Self.ping
                    case 4:
                        _scanner._resume(at: _text)
                        guard let _value0 = _scanner.read(String.self) else {
                            return nil
                        }
                        return Self.other(_value0)
                    case _ where _content >= 0:
                        _scanner._resume(at: _content)
                        let _late = _readContent(_case, &_scanner)
                        if _late == nil {
                            _scanner._fail(in: "data")
                            _source._resume(at: -1)
                        }
                        return _late
                    case 0:
                        if let _value0 = (Push).valueIfMissing {
                            return Self.push(_value0)
                        }
                    case 1:
                        let _value0: Int? = (20)
                        return Self.limit(_value0)
                    default:
                        break
                    }
                    _scanner._failMissing("data", at: _start)
                    _source._resume(at: -1)
                    return nil
                }
            }

            extension Reply: JSONWritable {
                func write(to _writer: inout JSONTextWriter) {
                    switch self {
                    case let .push(_value0):
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}push\u{22}")
                        if !_value0.isOmittedAsMember {
                            _writer._write(literal: ",\u{22}data\u{22}:")
                            _value0.write(to: &_writer)
                        }
                        _writer._write(literal: "}")
                    case let .limit(_value0):
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}limit\u{22},\u{22}data\u{22}:")
                        _value0.write(to: &_writer)
                        _writer._write(literal: "}")
                    case let .moved(_value0, _value1):
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}moved\u{22},\u{22}data\u{22}:{\u{22}x\u{22}:")
                        _value0.write(to: &_writer)
                        if !_value1.isOmittedAsMember {
                            _writer._write(literal: ",\u{22}y\u{22}:")
                            _value1.write(to: &_writer)
                        }
                        _writer._write(literal: "}}")
                    case .ping:
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}ping\u{22}}")
                    case let .other(_value0):
                        _writer._write(literal: "{\u{22}type\u{22}:")
                        _value0.write(to: &_writer)
                        _writer._write(literal: "}")
                    }
                }
            }
            """#
        }
    }

    @Test func `a tag for cases without values`() {
        assertMacro {
            """
            @JSONRecord(tag: "type", content: "data") enum Reply { case ping, pong }
            """
        } expansion: {
            #"""
            enum Reply { case ping, pong 
            }

            extension Reply: JSONReadable {
                static func read(from _source: inout JSONScanner) -> Self? {
                    var _scanner = _source
                    let _start = _scanner._offset
                    var _case = -1
                    if _scanner.beginObject() {
                        members: repeat {
                            let _index: Int = switch _scanner._slot(0xE220A838BF5C9DDF, bits: 1) {
                            case 0 where _scanner._takeName("type\u{22}"):
                                0
                            case 1 where _scanner._takeName("data\u{22}"):
                                1
                            default:
                                _scanner._otherName(in: "type\u{0}data")
                            }
                            switch _index {
                            case 0 where _case < 0:
                                _case = switch _scanner._slot(0x6C45D188D81FF7F, bits: 1) {
                                case 0 where _scanner._takeString("ping\u{22}"):
                                    0
                                case 1 where _scanner._takeString("pong\u{22}"):
                                    1
                                default:
                                    _scanner._otherTag(in: "ping\u{0}pong", of: "Reply", tag: "type")
                                }
                                guard _case >= 0 else {
                                    break members
                                }
                            default:
                                guard _scanner.skipValue() else {
                                    break members
                                }
                            }
                        } while _scanner.nextMember()
                    }
                    if _case < 0, !_scanner.hasFailed {
                        _scanner._failMissing("type", at: _start)
                    }
                    _source._resume(at: _scanner._offset)
                    guard !_scanner.hasFailed else {
                        return nil
                    }
                    switch _case {
                    case 0:
                        return Self.ping
                    case 1:
                        return Self.pong
                    default:
                        return nil
                    }
                }
            }

            extension Reply: JSONWritable {
                func write(to _writer: inout JSONTextWriter) {
                    switch self {
                    case .ping:
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}ping\u{22}}")
                    case .pong:
                        _writer._write(literal: "{\u{22}type\u{22}:\u{22}pong\u{22}}")
                    }
                }
            }
            """#
        }
    }

    // MARK: What isn't one

    @Test func `what an enum needs`() {
        assertMacro {
            """
            @JSONRecord enum Kind { case user }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { case user }
                             ┬───
                             ╰─ 🛑 @JSONRecord enums have raw values
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind: Codable, Sendable { case user, page }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind: Codable, Sendable { case user, page }
                             ┬───
                             ╰─ 🛑 @JSONRecord enums have raw values
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind: Swift.Hashable { @JSONUnknown case user }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind: Swift.Hashable { @JSONUnknown case user }
                                                    ┬─────────────────────
                                                    ╰─ 🛑 @JSONUnknown is for enums with a tag
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind {}
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind {}
                             ┬───
                             ╰─ 🛑 @JSONRecord enums have raw values
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind {}
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind {}
                                          ┬───
                                          ╰─ 🛑 @JSONRecord needs a case that has a name
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { @JSONUnknown case other(String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { @JSONUnknown case other(String) }
                                          ┬───
                                          ╰─ 🛑 @JSONRecord needs a case that has a name
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind {
                case user(Int)
                #if DEBUG
                case page(Int)
                #endif
            }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind {
                case user(Int)
                #if DEBUG
                ╰─ 🛑 @JSONRecord can't see which of the cases in an #if there are
                case page(Int)
                #endif
            }
            """
        }
    }

    @Test func `tags that can't be`() {
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind: String { case user, page }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind: String { case user, page }
            ┬───────────────────────
            ╰─ 🛑 an enum of Strings is written as its raw value: it can't have a tag as well
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind: Int { case user = 1 }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind: Int { case user = 1 }
            ┬───────────────────────
            ╰─ 🛑 an enum of Ints is written as its raw value: it can't have a tag as well
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type", content: "type") enum Kind { case user(Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type", content: "type") enum Kind { case user(Int) }
            ┬────────────────────────────────────────
            ╰─ 🛑 the tag and the content can't both be "type"
            """
        }
        assertMacro {
            """
            @JSONRecord(content: "type") enum Kind { case user(Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(content: "type") enum Kind { case user(Int) }
            ┬───────────────────────────
            ╰─ 🛑 'content' is beside a tag: say what that's called, too
            """
        }
        assertMacro {
            #"""
            @JSONRecord(tag: "a\"b") enum Kind { case user(id: Int) }
            """#
        } diagnostics: {
            #"""
            @JSONRecord(tag: "a\"b") enum Kind { case user(id: Int) }
                             ┬─────
                             ╰─ 🛑 'tag' is a string literal without quotes, backslashes, and control characters
            """#
        }
        assertMacro {
            """
            @JSONRecord(tag: name) enum Kind { case user(id: Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: name) enum Kind { case user(id: Int) }
                             ┬───
                             ╰─ 🛑 'tag' is a string literal without quotes, backslashes, and control characters
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") struct User { var id: Int }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") struct User { var id: Int }
            ┬───────────────────────
            ╰─ 🛑 a tag tells an enum's cases apart: a struct has none
            """
        }
    }

    @Test func `names that aren't one case's`() {
        assertMacro {
            """
            @JSONRecord enum Kind {
                case user(id: Int)
                case user(name: String)
            }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind {
                case user(id: Int)
                case user(name: String)
                ┬──────────────────────
                ╰─ 🛑 'user' is there twice: @JSONRecord tells cases apart by their names, not by their labels
            }
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind { @JSONName("x") case a(Int), b }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { @JSONName("x") case a(Int), b }
                                    ┬────────────────────────────
                                    ╰─ 🛑 @JSONName is for one case: declare them one by one
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind {
                case a(Int)
                @JSONName("a") case b
            }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind {
                case a(Int)
                @JSONName("a") case b
                ┬────────────────────
                ╰─ 🛑 'b' and 'a' are both "a"
            }
            """
        }
        assertMacro {
            """
            @JSONRecord(names: .snakeCase) enum Kind {
                case oneTwo(Int)
                case one_two
            }
            """
        } diagnostics: {
            """
            @JSONRecord(names: .snakeCase) enum Kind {
                case oneTwo(Int)
                case one_two
                ┬───────────
                ╰─ 🛑 'one_two' and 'oneTwo' are both "one_two"
            }
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind: String { @JSONName("x") case a }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind: String { @JSONName("x") case a }
                                            ┬────────────────────
                                            ╰─ 🛑 a case's raw value is its name: @JSONName has no use here
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind { @JSONName(name) case a(Int) }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { @JSONName(name) case a(Int) }
                                    ┬──────────────────────────
                                    ╰─ 🛑 'a': @JSONName takes a string literal without NULs
            """
        }
    }

    @Test func `values that can't be beside a tag`() {
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int, type: String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int, type: String) }
                                                 ┬───────────────────────────────
                                                 ╰─ 🛑 'user' has a value with the tag's name, "type"
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "user_id", names: .snakeCase) enum Kind { case user(userID: Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "user_id", names: .snakeCase) enum Kind { case user(userID: Int) }
                                                                       ┬─────────────────────
                                                                       ╰─ 🛑 'user' has a value with the tag's name, "user_id"
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(Int, String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(Int, String) }
                                                 ┬─────────────────────
                                                 ╰─ 🛑 'user': values beside a tag need labels
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(Int, name: String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(Int, name: String) }
                                                 ┬───────────────────────────
                                                 ╰─ 🛑 'user': values beside a tag need labels
            """
        }
        assertMacro {
            """
            @JSONRecord enum Kind { case user(Int, _0: String) }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { case user(Int, _0: String) }
                                    ┬─────────────────────────
                                    ╰─ 🛑 'user' has two values called "_0"
            """
        }
        assertMacro {
            """
            @JSONRecord(names: .snakeCase) enum Kind { case user(userID: Int, user_id: Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(names: .snakeCase) enum Kind { case user(userID: Int, user_id: Int) }
                                                       ┬───────────────────────────────────
                                                       ╰─ 🛑 'user' has two values called "user_id"
            """
        }
    }

    @Test func `unknown cases that can't be`() {
        assertMacro {
            """
            @JSONRecord enum Kind { case user(Int), page; @JSONUnknown case other }
            """
        } diagnostics: {
            """
            @JSONRecord enum Kind { case user(Int), page; @JSONUnknown case other }
                                                          ┬──────────────────────
                                                          ╰─ 🛑 @JSONUnknown is for enums with a tag
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other }
                                                                     ┬──────────────────────
                                                                     ╰─ 🛑 'other' can't be written, as it doesn't keep the tag: give it one String for that, or say `uses: .reading`
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(name: String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(name: String) }
                                                                     ┬────────────────────────────────────
                                                                     ╰─ 🛑 'other': a @JSONUnknown case has no values, or one String without a label for the tag
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(Int) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(Int) }
                                                                     ┬───────────────────────────
                                                                     ╰─ 🛑 'other': a @JSONUnknown case has no values, or one String without a label for the tag
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(String), more(String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown case other(String), more(String) }
                                                                     ┬────────────────────────────────────────────
                                                                     ╰─ 🛑 only one case can be @JSONUnknown
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind {
                case user(id: Int)
                @JSONUnknown case other(String)
                @JSONUnknown case more(String)
            }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind {
                case user(id: Int)
                @JSONUnknown case other(String)
                @JSONUnknown case more(String)
                ┬─────────────────────────────
                ╰─ 🛑 only one case can be @JSONUnknown
            }
            """
        }
        assertMacro {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown @JSONName("x") case other(String) }
            """
        } diagnostics: {
            """
            @JSONRecord(tag: "type") enum Kind { case user(id: Int); @JSONUnknown @JSONName("x") case other(String) }
                                                                     ┬─────────────────────────────────────────────
                                                                     ╰─ 🛑 'other': a @JSONUnknown case has no name
            """
        }
    }
}
