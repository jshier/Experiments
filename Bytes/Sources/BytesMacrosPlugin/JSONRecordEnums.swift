internal import SwiftSyntax

/// What `@JSONRecord` writes for an enum whose cases have values, or a tag.
///
/// Three shapes: `{"circle":{"radius":1}}`, as `Codable` has it; `{"type":"circle","radius":1}`; and `{"type":"circle","data":{"radius":1}}`. In all of them the values of a case are read by the loop
/// that reads a struct's members, in a function of its own. (Local ones that capture nothing: they need no names that the macro has to declare, and know `Self`.)
struct CasesBody {
    private typealias Member = JSONRecordMacro.Member

    private struct Case {
        /// As it's written after a point.
        let property: String, name: String, declaration: EnumCaseDeclSyntax
        /// What it's made of. A member's `property` is the variable it's bound to.
        let values: [Member], labels: [String?]

        /// The only value, if it has no label: with a tag it's what's beside it, or the content, itself.
        var single: Member? { values.count == 1 && labels[0] == nil ? values[0] : nil }

        /// The case with its values as `_value0` and so on.
        var made: String {
            values.isEmpty ? "Self.\(property)" : "Self.\(property)(\(zip(labels, values).map { label, value in (label.map { "\($0): " } ?? "") + value.property }.joined(separator: ", ")))"
        }

        /// The same as a pattern.
        var pattern: String { values.isEmpty ? "case .\(property):" : "case let .\(property)(\(values.map(\.property).joined(separator: ", "))):" }
    }

    private enum Shape {
        case untagged, tagged(String), adjacent(tag: String, content: String)
    }

    private let type: String, shape: Shape, refusesUnknown: Bool
    /// The cases that have a name, and the one for tags that are nobody's.
    private let cases: [Case], unknown: Case?

    /// Whether a tag that's nobody's is a case's value.
    private var keepsTag: Bool { unknown?.values.isEmpty == false }

    /// The types of values whose members a tag is put beside.
    var recordTypes: Set<String> {
        guard case .tagged = shape else { return [] }
        return Set(cases.compactMap { $0.single?.type })
    }

    // MARK: The declaration

    /// - Parameter isWritten: Whether the enum's values are written too, which not all can be.
    /// - Returns: `nil` if the enum has neither values nor a tag.
    init?(_ enumeration: EnumDeclSyntax, tag: String?, content: String?, isSnakeCase: Bool, refusesUnknown: Bool, isWritten: Bool, node: AttributeSyntax) throws {
        let declarations = enumeration.memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
        for item in enumeration.memberBlock.members {
            guard let condition = item.decl.as(IfConfigDeclSyntax.self), condition.hasCases else { continue }
            throw MacroError("@JSONRecord can't see which of the cases in an #if there are", at: item)
        }
        let hasValues = declarations.contains { $0.elements.contains { $0.parameterClause != nil } }, raw = enumeration.rawType
        let marked = declarations.first { JSONRecordMacro.attribute("JSONUnknown", in: $0.attributes) != nil }
        guard tag != nil || content == nil else { throw MacroError("'content' is beside a tag: say what that's called, too", at: node) }
        guard hasValues || tag != nil else {
            if let marked { throw MacroError("@JSONUnknown is for enums with a tag", at: marked) }
            if raw != nil, let named = declarations.first(where: { JSONRecordMacro.attribute("JSONName", in: $0.attributes) != nil }) {
                throw MacroError("a case's raw value is its name: @JSONName has no use here", at: named)
            }
            return nil
        }
        if let raw, !hasValues { throw MacroError("an enum of \(raw)s is written as its raw value: it can't have a tag as well", at: node) }
        if let tag, tag == content { throw MacroError("the tag and the content can't both be \"\(tag)\"", at: node) }
        if tag == nil, let marked { throw MacroError("@JSONUnknown is for enums with a tag", at: marked) }

        type = enumeration.name.text
        shape = if let tag { content.map { .adjacent(tag: tag, content: $0) } ?? .tagged(tag) } else { .untagged }
        self.refusesUnknown = refusesUnknown
        var cases: [Case] = [], unknown: Case?, names: [[UInt8]: String] = [:], properties: Set<String> = []
        for declaration in declarations {
            let isUnknown = JSONRecordMacro.attribute("JSONUnknown", in: declaration.attributes) != nil
            for element in declaration.elements {
                let property = element.name.text, plain = property.filter { $0 != "`" }
                guard properties.insert(plain).inserted else { throw MacroError("'\(plain)' is there twice: @JSONRecord tells cases apart by their names, not by their labels", at: declaration) }
                let given = try JSONRecordMacro.givenName(in: declaration.attributes, for: plain, at: declaration)
                if given != nil, declaration.elements.count > 1 { throw MacroError("@JSONName is for one case: declare them one by one", at: declaration) }
                let (values, labels) = try Self.values(of: element, isSnakeCase: isSnakeCase, in: declaration)
                let name = given ?? (isSnakeCase ? JSONRecordMacro.snakeCase(plain) : plain)
                let item = Case(property: property, name: name, declaration: declaration, values: values, labels: labels)
                if isUnknown {
                    guard unknown == nil, declaration.elements.count == 1 else { throw MacroError("only one case can be @JSONUnknown", at: declaration) }
                    guard given == nil else { throw MacroError("'\(plain)': a @JSONUnknown case has no name", at: declaration) }
                    guard values.isEmpty || (item.single?.type == "String" && item.single?.defaultValue == nil) else {
                        throw MacroError("'\(plain)': a @JSONUnknown case has no values, or one String without a label for the tag", at: declaration)
                    }
                    guard !isWritten || !values.isEmpty else {
                        throw MacroError("'\(plain)' can't be written, as it doesn't keep the tag: give it one String for that, or say `uses: .reading`", at: declaration)
                    }
                    unknown = item
                    continue
                }
                if let other = names.updateValue(plain, forKey: Array(name.utf8)) { throw MacroError("'\(plain)' and '\(other)' are both \"\(name)\"", at: declaration) }
                if case let .tagged(tag) = shape, item.single == nil {
                    guard labels.allSatisfy({ $0 != nil }) else { throw MacroError("'\(plain)': values beside a tag need labels", at: declaration) }
                    if values.contains(where: { $0.name.utf8.elementsEqual(tag.utf8) }) { throw MacroError("'\(plain)' has a value with the tag's name, \"\(tag)\"", at: declaration) }
                }
                cases.append(item)
            }
        }
        guard !cases.isEmpty else { throw MacroError("@JSONRecord needs a case that has a name", at: enumeration.name) }
        (self.cases, self.unknown) = (cases, unknown)
    }

    private static func values(of element: EnumCaseElementSyntax, isSnakeCase: Bool, in declaration: EnumCaseDeclSyntax) throws -> ([Member], [String?]) {
        var members: [Member] = [], labels: [String?] = [], names: Set<[UInt8]> = []
        for (index, parameter) in (element.parameterClause?.parameters ?? []).enumerated() {
            let label = parameter.firstName.flatMap { $0.tokenKind == .wildcard ? nil : $0.text }, plain = label?.filter { $0 != "`" }
            // (As `Codable` has it.)
            let name = plain.map { isSnakeCase ? JSONRecordMacro.snakeCase($0) : $0 } ?? "_\(index)"
            guard names.insert(Array(name.utf8)).inserted else {
                throw MacroError("'\(element.name.text)' has two values called \"\(name)\"", at: declaration)
            }
            members.append(Member(property: "_value\(index)", type: parameter.type.trimmedDescription, name: name, defaultValue: parameter.defaultValue?.value.trimmedDescription))
            // (Only three words need backticks before a colon.)
            labels.append(plain.map { ["inout", "var", "let"].contains($0) ? "`\($0)`" : $0 })
        }
        return (members, labels)
    }

    // MARK: Reading

    func reading(_ access: String) -> String {
        var lines = ["\(access)static func read(from _source: inout JSONScanner) -> Self? {"]
        for (index, item) in cases.enumerated() { lines += function(for: item, index).map { "    " + $0 } }
        lines += ["    var _scanner = _source", "    let _start = _scanner._offset"]
        let own = switch shape {
        case .untagged: untaggedLines
        case let .tagged(tag): taggedLines(tag)
        case let .adjacent(tag, content): adjacentLines(tag, content)
        }
        return (lines + own + ["}"]).map { "    " + $0 }.joined(separator: "\n")
    }

    /// The function that reads a case's values as the members of an object; none where they aren't.
    private func function(for item: Case, _ index: Int) -> [String] {
        switch shape {
        case .untagged:
            return JSONRecordMacro.readingLines(item.values, refusesUnknown: refusesUnknown, signature: "func _read\(index)(_ _source: inout JSONScanner) -> Self?", result: item.made)
        case let .tagged(tag):
            guard item.single == nil else { return [] }
            return JSONRecordMacro.readingLines(
                item.values, refusesUnknown: refusesUnknown, signature: "func _read\(index)(_ _source: inout JSONScanner, _ _tag: Int, _ _start: Int) -> Self?", knowsStart: true,
                opening: "_scanner._beginMembers(after: _tag, from: _start)", others: [tag], result: item.made
            )
        case .adjacent:
            guard item.single == nil, !item.values.isEmpty else { return [] }
            return JSONRecordMacro.readingLines(item.values, refusesUnknown: refusesUnknown, signature: "func _read\(index)(_ _source: inout JSONScanner) -> Self?", result: item.made)
        }
    }

    /// One known name, and any others.
    private var untaggedLines: [String] {
        var lines = [
            "    var _case = -1, _result: Self? = nil",
            "    if _scanner.beginObject() {",
            "        members: repeat {",
        ]
        lines += names(cases.map(\.name), refusesUnknown: refusesUnknown)
        lines += [
            "            // (Of two with one name the first counts.)",
            "            guard _index >= 0, _index != _case else {",
            "                guard _scanner.skipValue() else { break members }",
            "                continue members",
            "            }",
            "            guard _case < 0 else {",
            "                _scanner._refuse(\(literal("two cases of \(type)")), at: _scanner._offset)",
            "                break members",
            "            }",
            "            _case = _index",
            "            var _copy = _scanner",
            "            switch _index {",
        ]
        for (index, item) in cases.enumerated() {
            lines += [
                "            \(label(index, of: cases.count))",
                "                _result = _read\(index)(&_copy)",
                "                if _result == nil { _copy._fail(in: \(literal(item.name))) }",
            ]
        }
        lines += [
            "            }",
            "            _scanner._resume(at: _copy._offset)",
            "            guard !_scanner.hasFailed else { break members }",
            "        } while _scanner.nextMember()",
            "    }",
            "    if _case < 0, !_scanner.hasFailed { _scanner._refuse(\(literal("no case of \(type)")), at: _start) }",
            "    _source._resume(at: _scanner._offset)",
            "    return _scanner.hasFailed ? nil : _result",
        ]
        return lines
    }

    /// The tag, and then the values from the object's members.
    private func taggedLines(_ tag: String) -> [String] {
        var lines = ["    let _tag = _scanner._beginTagged(\(literal(tag + "\"")))"]
        if keepsTag { lines.append("    let _text = _scanner._offset") }
        lines += self.tag(tag, assignment: "let _case: Int =", indent: "    ")
        lines.append("    switch _case {")
        for (index, item) in cases.enumerated() {
            lines.append("    case \(index):")
            if let value = item.single {
                lines += [
                    "        let _value = _scanner._readRecord((\(value.type)).self, tag: _tag, from: _start)",
                    "        _source._resume(at: _scanner._offset)",
                    "        guard let _value0 = _value else { return nil }",
                    "        return \(item.made)",
                ]
            } else {
                lines += ["        _source._resume(at: _scanner._offset)", "        return _read\(index)(&_source, _tag, _start)"]
            }
        }
        if let unknown {
            lines += ["    case \(cases.count):", "        while _scanner.nextMember() {", "            _ = _scanner.memberName()", "            guard _scanner.skipValue() else { break }", "        }"]
            // (After a tag that isn't the first member this is the rest of them: those before it have been gone past.)
            lines += ["        _source._resume(at: _scanner._offset)", "        guard !_scanner.hasFailed else { return nil }"] + unknownLines(unknown)
        }
        return lines + ["    default:", "        _source._resume(at: -1)", "        return nil", "    }"]
    }

    /// Both in any order; a content that comes before its tag waits where it is.
    private func adjacentLines(_ tag: String, _ content: String) -> [String] {
        let withContent = cases.indices.filter { !cases[$0].values.isEmpty }, withoutContent = cases.indices.filter { cases[$0].values.isEmpty }
        var lines: [String] = []
        if !withContent.isEmpty {
            lines += ["    func _readContent(_ _case: Int, _ _source: inout JSONScanner) -> Self? {", "        switch _case {"]
            for (place, index) in withContent.enumerated() {
                lines.append("        \(label(index, isLast: place == withContent.count - 1))")
                if let value = cases[index].single {
                    lines += ["            guard let _value0 = _source.read((\(value.type)).self) else { return nil }", "            return \(cases[index].made)"]
                } else {
                    lines.append("            return _read\(index)(&_source)")
                }
            }
            lines += ["        }", "    }"]
            lines.append("    var _case = -1, _content = -1, _result: Self? = nil")
        } else {
            lines.append("    var _case = -1")
        }
        if keepsTag { lines.append("    var _text = -1") }
        lines += ["    if _scanner.beginObject() {", "        members: repeat {"] + names([tag, content], refusesUnknown: refusesUnknown)
        lines += ["            switch _index {", "            case 0 where _case < 0:"]
        if keepsTag { lines.append("                _text = _scanner._offset") }
        lines += self.tag(tag, assignment: "_case =", indent: "                ") + ["                guard _case >= 0 else { break members }"]
        if !withContent.isEmpty {
            lines += [
                "            case 1 where _content < 0:",
                "                _content = _scanner._offset",
                "                switch _case {",
                "                case \(withContent.map(String.init).joined(separator: ", ")):",
                "                    var _copy = _scanner",
                "                    _result = _readContent(_case, &_copy)",
                "                    if _result == nil { _copy._fail(in: \(literal(content))) }",
                "                    _scanner._resume(at: _copy._offset)",
                "                    guard !_scanner.hasFailed else { break members }",
                "                default:",
                "                    guard _scanner.skipValue() else { break members }",
                "                }",
            ]
        }
        lines += [
            "            default:",
            "                guard _scanner.skipValue() else { break members }",
            "            }",
            "        } while _scanner.nextMember()",
            "    }",
            "    if _case < 0, !_scanner.hasFailed { _scanner._failMissing(\(literal(tag)), at: _start) }",
            "    _source._resume(at: _scanner._offset)",
            "    guard !_scanner.hasFailed else { return nil }",
        ]
        if !withContent.isEmpty { lines.append("    if let _result { return _result }") }
        lines.append("    switch _case {")
        for index in withoutContent { lines += ["    case \(index):", "        return \(cases[index].made)"] }
        if let unknown { lines += ["    case \(cases.count):"] + unknownLines(unknown) }
        guard !withContent.isEmpty else { return lines + ["    default:", "        return nil", "    }"] }
        lines += [
            "    case _ where _content >= 0:",
            "        _scanner._resume(at: _content)",
            "        let _late = _readContent(_case, &_scanner)",
            "        if _late == nil {",
            "            _scanner._fail(in: \(literal(content)))",
            "            _source._resume(at: -1)",
            "        }",
            "        return _late",
        ]
        // A content that isn't there is as a member that isn't.
        for index in withContent {
            guard let value = cases[index].single else { continue }
            lines.append("    case \(index):")
            if let other = value.defaultValue {
                lines += ["        let _value0: \(value.type) = (\(other))", "        return \(cases[index].made)"]
            } else {
                lines.append("        if let _value0 = (\(value.type)).valueIfMissing { return \(cases[index].made) }")
            }
        }
        return lines + ["    default:", "        break", "    }", "    _scanner._failMissing(\(literal(content)), at: _start)", "    _source._resume(at: -1)", "    return nil"]
    }

    /// `_index`: which of the names the member here has, as in a struct.
    private func names(_ names: [String], refusesUnknown: Bool) -> [String] {
        let slots = JSONRecordMacro.Slots(names)
        return ["            let _index: Int = switch _scanner.\(slots.call) {"]
            + slots.places.map { "            case \($0.slot) where _scanner._takeName(\(literal(names[$0.index] + "\""))): \($0.index)" }
            + ["            default: _scanner._otherName(in: \(literal(names.joined(separator: "\0")))\(refusesUnknown ? ", isRefused: true" : ""))", "            }"]
    }

    /// Which case the tag's value is that the scanner is at.
    private func tag(_ tag: String, assignment: String, indent: String) -> [String] {
        let names = cases.map(\.name), slots = JSONRecordMacro.Slots(names)
        let lines = ["\(assignment) switch _scanner.\(slots.call) {"]
            + slots.places.map { "case \($0.slot) where _scanner._takeString(\(literal(names[$0.index] + "\""))): \($0.index)" }
            + ["default: _scanner._otherTag(in: \(literal(names.joined(separator: "\0"))), of: \(literal(type)), tag: \(literal(tag))\(unknown == nil ? "" : ", unknown: \(cases.count)"))", "}"]
        return lines.map { indent + $0 }
    }

    /// Makes the case for tags that are nobody's, once everything has been read; the tag's value is at `_text`.
    private func unknownLines(_ unknown: Case) -> [String] {
        guard !unknown.values.isEmpty else { return ["        return \(unknown.made)"] }
        return ["        _scanner._resume(at: _text)", "        guard let _value0 = _scanner.read(String.self) else { return nil }", "        return \(unknown.made)"]
    }

    private func label(_ index: Int, of count: Int) -> String { label(index, isLast: index == count - 1) }

    /// (The last of the numbers is for all others: a `switch` has to have them.)
    private func label(_ index: Int, isLast: Bool) -> String { isLast ? "default:" : "case \(index):" }

    // MARK: Writing

    func writing(_ access: String) -> String {
        var lines = ["\(access)func write(to _writer: inout JSONTextWriter) {", "    switch self {"]
        for item in cases {
            let name = JSONRecordMacro.quoted(item.name)
            lines.append("    " + item.pattern)
            let body: [String] = switch shape {
            case .untagged:
                members(of: item, after: "{\(name):{", hasFirst: false, closing: "}}")
            case let .tagged(tag):
                if item.single != nil {
                    write("{\(JSONRecordMacro.quoted(tag)):\(name)") + ["    _writer._writeMembers(_value0)"]
                } else {
                    members(of: item, after: "{\(JSONRecordMacro.quoted(tag)):\(name)", hasFirst: true, closing: "}")
                }
            case let .adjacent(tag, content):
                if let value = item.single {
                    // (One member, which is left out as others are.)
                    JSONRecordMacro.writingLines(
                        [Member(property: value.property, type: value.type, name: content, defaultValue: value.defaultValue)], opening: "{\(JSONRecordMacro.quoted(tag)):\(name)", hasFirst: true, closing: "}"
                    )
                } else if item.values.isEmpty {
                    write("{\(JSONRecordMacro.quoted(tag)):\(name)}")
                } else {
                    members(of: item, after: "{\(JSONRecordMacro.quoted(tag)):\(name),\(JSONRecordMacro.quoted(content)):{", hasFirst: false, closing: "}}")
                }
            }
            lines += body.map { "    " + $0 }
        }
        if let unknown {
            let tag = switch shape {
            case .untagged: ""
            case let .tagged(tag), let .adjacent(tag, _): tag
            }
            lines.append("    " + unknown.pattern)
            lines += (write("{\(JSONRecordMacro.quoted(tag)):") + ["    _value0.write(to: &_writer)"] + write("}")).map { "    " + $0 }
        }
        return (lines + ["    }", "}"]).map { "    " + $0 }.joined(separator: "\n")
    }

    private func members(of item: Case, after opening: String, hasFirst: Bool, closing: String) -> [String] {
        item.values.isEmpty ? write(opening + closing) : JSONRecordMacro.writingLines(item.values, opening: opening, hasFirst: hasFirst, closing: closing)
    }

    private func write(_ text: String) -> [String] { ["    _writer._write(literal: \(literal(text)))"] }

    private func literal(_ text: String) -> String { JSONRecordMacro.literal(text) }
}

extension EnumDeclSyntax {
    /// The type of the cases' raw values, as far as the declaration tells: what it inherits first, if that isn't a protocol, or a case says its value.
    var rawType: String? {
        guard let first = inheritanceClause?.inheritedTypes.first?.type.trimmedDescription else { return nil }
        let hasRawValues = memberBlock.members.contains { $0.decl.as(EnumCaseDeclSyntax.self)?.elements.contains { $0.rawValue != nil } == true }
        // (Another protocol can't be told from a type.)
        let protocols: Set = [
            "Equatable", "Hashable", "Comparable", "Sendable", "CaseIterable", "Codable", "Encodable", "Decodable", "Error", "Identifiable", "CustomStringConvertible", "CustomDebugStringConvertible",
            "BitwiseCopyable", "Copyable", "Escapable", "JSONReadable", "JSONWritable",
        ]
        let name = first.split(separator: ".").last.map(String.init) ?? first
        let isProtocol = first.contains("&") || first.hasPrefix("~") || first.hasPrefix("@") || first.hasPrefix("nonisolated") || protocols.contains(name)
        return hasRawValues || !isProtocol ? first : nil
    }
}

extension IfConfigDeclSyntax {
    /// Whether there's a case in it, however deep.
    var hasCases: Bool {
        clauses.contains { clause in
            guard case let .decls(items) = clause.elements else { return false }
            return items.contains { $0.decl.is(EnumCaseDeclSyntax.self) || $0.decl.as(IfConfigDeclSyntax.self)?.hasCases == true }
        }
    }
}
