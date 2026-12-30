public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@JSONRecord`: a struct's or an enum's `JSONReadable` and `JSONWritable` conformances. (Enums whose cases have values are in JSONRecordEnums.swift.)
///
/// A struct's `read(from:)` is one loop over the object's members. Which member a name is, a `switch` over its length and comparisons of its bytes as words of eight decide, their constants made
/// here; the CPU foresees all of that as long as objects have their members in the same order. Then the value is read by its type, straight into a local.
public struct JSONRecordMacro: ExtensionMacro {
    struct Member {
        let property: String, type: String, name: String, defaultValue: String?
    }

    public static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard !protocols.isEmpty else { return [] }
        return try context.reportingAtProperties { try conformances(of: node, declaration, type, Set(protocols.map { $0.trimmedDescription.split(separator: ".").last.map(String.init) ?? "" }), in: context) }
    }

    /// - Parameter missing: The protocols that the type doesn't conform to by itself.
    private static func conformances(
        of node: AttributeSyntax, _ declaration: some DeclGroupSyntax, _ type: some TypeSyntaxProtocol, _ missing: Set<String>, in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // What would come out as errors in code that nobody wrote.
        if !context.lexicalContext.isEmpty, declaration.modifiers.contains(where: { $0.name.text == "private" }) {
            throw MacroError("@JSONRecord can't extend a private type inside another: make it fileprivate", at: node)
        }
        if declaration.attributes.contains(where: { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "MainActor" }) {
            throw MacroError("@JSONRecord types are read anywhere, not only on the main actor", at: node)
        }
        // (In a private type, a method that says nothing would be less private than its result.)
        let isInPrivate = context.lexicalContext.contains { outer in
            outer.asProtocol((any WithModifiersSyntax).self)?.modifiers.contains { $0.name.text == "private" || $0.name.text == "fileprivate" } == true
        }
        let access = isInPrivate ? "fileprivate " : declaration.accessPrefix
        let isSnakeCase = argument("names", of: node) == "snakeCase", refusesUnknown = argument("unknownMembers", of: node) == "refused", use = argument("uses", of: node)
        let isRead = use != "writing" && missing.contains("JSONReadable"), isWritten = use != "reading" && missing.contains("JSONWritable")
        let tag = try text("tag", of: node), content = try text("content", of: node)
        let reading: String, writing: String, parameters: GenericParameterClauseSyntax?
        // The parameters that have to be records, as a tag is put among their members.
        var records: Set<String> = []
        if let enumeration = declaration.as(EnumDeclSyntax.self) {
            if let cases = try CasesBody(enumeration, tag: tag, content: content, isSnakeCase: isSnakeCase, refusesUnknown: refusesUnknown, isWritten: isWritten, node: node) {
                (reading, writing) = (cases.reading(access), cases.writing(access))
                records = cases.recordTypes
            } else {
                (reading, writing) = try enumBodies(enumeration, access)
            }
            parameters = enumeration.genericParameterClause
        } else if let structure = declaration.as(StructDeclSyntax.self) {
            guard tag == nil, content == nil else { throw MacroError("a tag tells an enum's cases apart: a struct has none", at: node) }
            let members = try members(of: structure, isSnakeCase: isSnakeCase)
            reading = structBody(members, refusesUnknown: refusesUnknown, access)
            writing = structWritingBody(members, access)
            parameters = structure.genericParameterClause
        } else {
            throw MacroError("@JSONRecord is for structs and enums", at: node)
        }
        var extensions = try [("JSONReadable", reading, isRead), ("JSONWritable", writing, isWritten)].compactMap { name, body, isWanted -> ExtensionDeclSyntax? in
            guard isWanted else { return nil }
            let conditions = parameters.map { clause in
                " where " + clause.parameters.map { "\($0.name.text): \(name)\(records.contains($0.name.text) ? " & JSONObjectValue" : "")" }.joined(separator: ", ")
            } ?? ""
            return try ExtensionDeclSyntax("extension \(type.trimmed): \(raw: name)\(raw: conditions) {\n\(raw: body)\n}")
        }
        // What lets a struct be the value of a case beside its enum's tag.
        if declaration.is(StructDeclSyntax.self), missing.contains("JSONObjectValue") { try extensions.append(ExtensionDeclSyntax("extension \(type.trimmed): JSONObjectValue {}")) }
        return extensions
    }

    /// The case that an argument names.
    private static func argument(_ label: String, of node: AttributeSyntax) -> String? {
        guard case let .argumentList(arguments) = node.arguments else { return nil }
        return arguments.first { $0.label?.text == label }?.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }

    /// The string that an argument is.
    private static func text(_ label: String, of node: AttributeSyntax) throws -> String? {
        guard case let .argumentList(arguments) = node.arguments, let argument = arguments.first(where: { $0.label?.text == label })?.expression, !argument.is(NilLiteralExprSyntax.self) else { return nil }
        // (Compared as it's written, so that it can't have what's always written with an escape.)
        guard let bytes = argument.stringLiteralBytes, bytes.allSatisfy({ $0 >= 0x20 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }) else {
            throw MacroError("'\(label)' is a string literal without quotes, backslashes, and control characters", at: argument)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The name that a `@JSONName` gives.
    static func givenName(in attributes: AttributeListSyntax, for subject: String, at node: some SyntaxProtocol) throws -> String? {
        guard let marker = attribute("JSONName", in: attributes) else { return nil }
        guard case let .argumentList(arguments) = marker.arguments, let bytes = arguments.first?.expression.stringLiteralBytes, !bytes.contains(0) else {
            throw MacroError("'\(subject)': @JSONName takes a string literal without NULs", at: node)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func attribute(_ name: String, in attributes: AttributeListSyntax) -> AttributeSyntax? {
        attributes.compactMap { $0.as(AttributeSyntax.self) }.first { $0.attributeName.as(IdentifierTypeSyntax.self)?.name.text == name }
    }

    // MARK: Structs

    private static func members(of structure: StructDeclSyntax, isSnakeCase: Bool) throws -> [Member] {
        var members: [Member] = [], properties: [[UInt8]: String] = [:]
        for item in structure.memberBlock.members {
            guard !item.decl.is(IfConfigDeclSyntax.self) else { throw MacroError("@JSONRecord can't see which of the members in an #if there are", at: item) }
            guard let variable = item.decl.as(VariableDeclSyntax.self), !variable.modifiers.contains(where: { $0.name.text == "static" }) else { continue }
            let isConstant = variable.bindingSpecifier.tokenKind == .keyword(.let)
            for binding in variable.bindings {
                // Computed properties aren't members; those with observers are.
                if case .getter = binding.accessorBlock?.accessors { continue }
                if case let .accessors(list) = binding.accessorBlock?.accessors, list.contains(where: { $0.accessorSpecifier.tokenKind == .keyword(.get) }) { continue }
                guard let property = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
                    throw MacroError("@JSONRecord's properties are declared one by one", at: variable)
                }
                guard !variable.modifiers.contains(where: { $0.name.text == "lazy" }) else { throw MacroError("'\(property)': @JSONRecord can't read a lazy property", at: variable) }
                // A constant that has its value already isn't read.
                if isConstant, binding.initializer != nil { continue }
                guard let written = binding.typeAnnotation?.type else { throw MacroError("'\(property)' needs a type annotation", at: variable) }
                // (`Int!` is a way to declare a property, not a type.)
                let unwrapped = written.as(ImplicitlyUnwrappedOptionalTypeSyntax.self)?.wrappedType.trimmedDescription, type = unwrapped.map { "\($0)?" } ?? written.trimmedDescription
                var name = property.filter { $0 != "`" }
                if isSnakeCase { name = snakeCase(name) }
                if let given = try givenName(in: variable.attributes, for: property, at: variable) { name = given }
                if let other = properties[Array(name.utf8)] { throw MacroError("'\(property)' and '\(other)' are both \"\(name)\"", at: variable) }
                properties[Array(name.utf8)] = property
                // (`var x: Int?` is `nil` without saying so.)
                let isImplicitlyNil = !isConstant && binding.initializer == nil && (unwrapped != nil || written.is(OptionalTypeSyntax.self))
                members.append(Member(property: property, type: type, name: name, defaultValue: isImplicitlyNil ? "nil" : binding.initializer?.value.trimmedDescription))
            }
        }
        return members
    }

    /// More members than this are kept in memory.
    private static let largestInline = 48

    private static func structBody(_ members: [Member], refusesUnknown: Bool, _ access: String) -> String {
        let isLarge = members.count > largestInline
        var lines = readingLines(members, refusesUnknown: refusesUnknown, signature: "\(access)static func read(from _source: inout JSONScanner) -> Self?", isLarge: isLarge,
                                 result: "Self(_json: (\(members.indices.map { "_value\($0)" }.joined(separator: ", "))))")
        lines.append("")
        if isLarge { lines += largeReadingLines(members) }
        // (An initializer of its own: the memberwise one is missing where the type has others.)
        if isLarge {
            // (Not a tuple: the compiler would ask of all its elements whether they're `Sendable`, wherever one is used. For few it doesn't matter, and it makes better code of one.)
            lines += ["private struct _JSONMembers {"] + members.enumerated().map { "    var _\($0): (\($1.type))? = nil" } + ["}", ""]
            lines.append("@inline(never) private init(_json members: _JSONMembers) {")
            for (index, member) in members.enumerated() {
                // (What's missing and can't be has been looked for.)
                lines.append("    self.\(member.property) = members._\(index) ?? \(member.defaultValue.map { "(\($0))" } ?? "(\(member.type)).valueIfMissing!")")
            }
        } else {
            lines.append("@inline(always) private init(_json members: (\(members.map(\.type).joined(separator: ", ")))) {")
            for (index, member) in members.enumerated() { lines.append("    self.\(member.property) = members\(members.count > 1 ? ".\(index)" : "")") }
        }
        return (lines + ["}"]).map { "    " + $0 }.joined(separator: "\n")
    }

    /// A function that reads an object's members, and makes a value of them.
    ///
    /// - Parameters:
    ///   - signature: The function's; its scanner is `_source`.
    ///   - knowsStart: Whether the function is told where the object starts, as `_start`.
    ///   - opening: What goes to the first member, and says whether there's one.
    ///   - others: Names that are allowed beside the members, and gone past.
    ///   - result: The value, made of `_value0` and so on.
    static func readingLines(
        _ members: [Member], refusesUnknown: Bool, signature: String, isLarge: Bool = false, knowsStart: Bool = false, opening: String = "_scanner.beginObject()", others: [String] = [],
        result: String
    ) -> [String] {
        // The scanner is copied, so its parts can be in registers.
        var lines = ["\(signature) {", "    var _scanner = _source"]
        if !knowsStart, members.contains(where: { $0.defaultValue == nil }) { lines.append("    let _start = _scanner._offset") }
        let fail = "_source._resume(at: -1)"
        // Many members are in memory, and read by a function of their own. As variables of one function, each would come together with all others after every one of them that's read: time to
        // compile that grows with the square of how many there are (minutes for 200). They wouldn't fit in registers in any case.
        if isLarge {
            lines.append("    var _members = _JSONMembers()")
        } else {
            for (index, member) in members.enumerated() { lines.append("    var _member\(index): (\(member.type))? = nil") }
        }
        lines += ["    if \(opening) {", "        members: repeat {"]
        let allowed = refusesUnknown ? others : []
        if members.isEmpty, allowed.isEmpty {
            lines += refusesUnknown ? ["            let _name = _scanner.memberName()", "            _scanner._failUnknown(_name)", "            guard _scanner.skipValue() else { break }"]
                : ["            _ = _scanner.memberName()", "            guard _scanner.skipValue() else { break }"]
        } else {
            let names = members.map(\.name) + allowed, slots = Slots(names)
            lines += ["            let _index: Int = switch _scanner.\(slots.call) {"]
            lines += slots.places.map { "            case \($0.slot) where _scanner._takeName(\(literal(names[$0.index] + "\""))): \($0.index)" }
            lines += ["            default: _scanner._otherName(in: \(literal(names.joined(separator: "\0")))\(refusesUnknown ? ", isRefused: true" : ""))", "            }"]
            if isLarge {
                lines.append("            guard _readJSON(_index, from: &_scanner, into: &_members) else { break members }")
            } else if members.isEmpty {
                lines.append("            guard _index >= 0, _scanner.skipValue() else { break }")
            } else {
                lines.append("            switch _index {")
                for (index, member) in members.enumerated() {
                    lines += [
                        "            case \(index) where _member\(index) == nil:",
                        "                guard let _value = _scanner.read((\(member.type)).self) else {",
                        "                    _scanner._fail(in: \(literal(member.name)))",
                        "                    break members",
                        "                }",
                        "                _member\(index) = _value",
                    ]
                }
                lines += ["            default:", "                guard _scanner.skipValue() else { break members }", "            }"]
            }
        }
        lines += ["        } while _scanner.nextMember()", "    }", "    _source._resume(at: _scanner._offset)", "    guard !_scanner.hasFailed else { return nil }"]
        if isLarge {
            // (Looked for before any is taken: an exit for each would have to let go of all those before it.)
            let needed = members.enumerated().filter { $0.element.defaultValue == nil }
            if !needed.isEmpty {
                lines += ["    if let _name = _missingJSON(in: _members) {", "        _scanner._failMissing(_name, at: _start)", "        \(fail)", "        return nil", "    }"]
            }
            lines += ["    return Self(_json: _members)", "}"]
        } else {
            for (index, member) in members.enumerated() {
                if let value = member.defaultValue {
                    lines.append("    let _value\(index): \(member.type) = _member\(index) ?? (\(value))")
                } else {
                    lines += [
                        "    guard let _value\(index) = _member\(index) ?? (\(member.type)).valueIfMissing else {",
                        "        _scanner._failMissing(\(literal(member.name)), at: _start)",
                        "        \(fail)",
                        "        return nil",
                        "    }",
                    ]
                }
            }
            lines += ["    return \(result)", "}"]
        }
        return lines
    }

    /// What a struct with many members has beside `read(from:)`.
    private static func largeReadingLines(_ members: [Member]) -> [String] {
        var lines: [String] = []
        let needed = members.enumerated().filter { $0.element.defaultValue == nil }
        if !needed.isEmpty {
            lines.append("@inline(never) private static func _missingJSON(in _members: _JSONMembers) -> StaticString? {")
            lines += needed.map { "    if _members._\($0.offset) == nil, (\($0.element.type)).valueIfMissing == nil { return \(literal($0.element.name)) }" }
            lines += ["    return nil", "}", ""]
        }
        lines += ["@inline(never) private static func _readJSON(_ _index: Int, from _source: inout JSONScanner, into _members: inout _JSONMembers) -> Bool {", "    var _scanner = _source", "    switch _index {"]
        for (index, member) in members.enumerated() {
            lines += [
                "    case \(index) where _members._\(index) == nil:",
                "        guard let _value = _scanner.read((\(member.type)).self) else {",
                "            _scanner._fail(in: \(literal(member.name)))",
                "            _source = _scanner",
                "            return false",
                "        }",
                "        _members._\(index) = _value",
            ]
        }
        return lines + ["    default:", "        guard _scanner.skipValue() else {", "            _source = _scanner", "            return false", "        }", "    }", "    _source = _scanner", "    return true", "}", ""]
    }

    /// `write(to:)`: each member's name, with what comes before and after it, as one literal, and its value.
    private static func structWritingBody(_ members: [Member], _ access: String) -> String {
        let lines = ["\(access)func write(to _writer: inout JSONTextWriter) {"] + writingLines(members, opening: "{", closing: "}", of: "self.") + ["}"]
        return lines.map { "    " + $0 }.joined(separator: "\n")
    }

    /// Writes members, each its name and its value.
    ///
    /// - Parameters:
    ///   - opening: What's before the first.
    ///   - hasFirst: Whether that has a member already.
    ///   - owner: What's before a property's name to get its value.
    static func writingLines(_ members: [Member], opening: String, hasFirst: Bool = false, closing: String, of owner: String = "") -> [String] {
        var lines: [String] = []
        // Whether there's a member before each that's always written, so that a comma has to follow. Until then the writer looks.
        var opening = opening, hasFirst = hasFirst
        if members.first.map({ canBeLeftOut($0) }) ?? true {
            lines.append("    _writer._write(literal: \(literal(opening)))")
            opening = ""
        }
        for member in members {
            let name = literal(opening + (hasFirst ? "," : "") + quoted(member.name) + ":"), value = owner + member.property
            if canBeLeftOut(member) {
                lines += ["    if !\(value).isOmittedAsMember {"] + (hasFirst ? [] : ["        _writer._separateMember()"]) + [
                    "        _writer._write(literal: \(name))", "        \(value).write(to: &_writer)", "    }",
                ]
            } else {
                if !hasFirst, opening.isEmpty { lines.append("    _writer._separateMember()") }
                lines += ["    _writer._write(literal: \(name))", "    \(value).write(to: &_writer)"]
                hasFirst = true
                opening = ""
            }
        }
        lines.append("    _writer._write(literal: \(literal(closing)))")
        return lines
    }

    /// Whether a member isn't written if its value is `nil`: not where reading would then give it another value, its default.
    static func canBeLeftOut(_ member: Member) -> Bool {
        // (The type's name doesn't tell what's optional: it can be an alias, or a parameter. The compiler drops the question where it's always `false`.)
        let scalars: Set = ["String", "Bool", "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "Double", "Float"]
        let isCollection = member.type.hasPrefix("[") && member.type.hasSuffix("]")
        return (member.defaultValue ?? "nil") == "nil" && !scalars.contains(member.type) && !isCollection
    }

    /// A name as JSON writes it.
    static func quoted(_ name: String) -> String {
        "\"" + name.unicodeScalars.map { scalar in
            switch scalar {
            case "\"": "\\\""
            case "\\": "\\\\"
            case "\u{8}": "\\b"
            case "\t": "\\t"
            case "\n": "\\n"
            case "\u{C}": "\\f"
            case "\r": "\\r"
            case _ where scalar.value < 0x20: "\\u00" + (scalar.value < 0x10 ? "0" : "") + String(scalar.value, radix: 16)
            default: String(scalar)
            }
        }.joined() + "\""
    }

    // MARK: Enums with raw values

    private static func enumBodies(_ enumeration: EnumDeclSyntax, _ access: String) throws -> (reading: String, writing: String) {
        var names: [(property: String, name: String)] = [], hasOtherValues = false
        for item in enumeration.memberBlock.members {
            guard let declaration = item.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in declaration.elements {
                if let value = element.rawValue?.value {
                    if let bytes = value.stringLiteralBytes, !bytes.contains(0) { names.append((element.name.text, String(decoding: bytes, as: UTF8.self))) } else { hasOtherValues = true }
                } else {
                    names.append((element.name.text, element.name.text.filter { $0 != "`" }))
                }
            }
        }
        guard let raw = enumeration.rawType else {
            throw MacroError("@JSONRecord enums have raw values", at: enumeration.name)
        }
        guard raw == "String", !hasOtherValues else {
            let reading = """
                \(access)static func read(from scanner: inout JSONScanner) -> Self? {
                    let start = scanner._offset
                    guard let value = \(raw).read(from: &scanner) else { return nil }
                    if let result = Self(rawValue: value) { return result }
                    scanner._resume(at: start)
                    return scanner.refuse("no \(enumeration.name.text) is \\(value)")
                }
            """
            return (reading, "    \(access)func write(to writer: inout JSONTextWriter) { self.rawValue.write(to: &writer) }")
        }
        let slots = Slots(names.map(\.name))
        var lines = ["\(access)static func read(from scanner: inout JSONScanner) -> Self? {", "    switch scanner.\(slots.call) {"]
        // (With its type: `.none` would be the optional's.)
        lines += slots.places.map { "    case \($0.slot) where scanner._takeString(\(literal(names[$0.index].name + "\""))): return Self.\(names[$0.index].property)" }
        // With escapes, or near the text's end.
        lines += ["    default:", "        let _token = scanner._string()", "        switch scanner._index(of: _token, in: \(literal(names.map(\.name).joined(separator: "\0")))) {"]
        for (index, name) in names.enumerated() { lines.append("        case \(index): return Self.\(name.property)") }
        lines += ["        default:", "            scanner._failCase(_token, of: \(literal(enumeration.name.text)))", "            return nil", "        }", "    }", "}"]
        var writing = ["\(access)func write(to writer: inout JSONTextWriter) {", "    switch self {"]
        for name in names { writing.append("    case .\(name.property): writer._write(literal: \(literal(quoted(name.name))))") }
        writing += ["    }", "}"]
        return (lines.map { "    " + $0 }.joined(separator: "\n"), writing.map { "    " + $0 }.joined(separator: "\n"))
    }

    // MARK: Names

    /// Numbers for names, each its own if there's a way: what `JSONScanner._slot` computes from a text's.
    struct Slots {
        /// The names' numbers, in order. Those that aren't in a text as they are, but always with escapes, have none.
        let places: [(slot: Int, index: Int)]
        /// `_slot(…)`, with what was found.
        let call: String

        init(_ names: [String]) {
            let plain = names.indices.filter { index in names[index].utf8.allSatisfy { $0 >= 0x20 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") } }
            let beginnings = plain.map { index in (Array(names[index].utf8) + [UInt8(ascii: "\"")]).prefix(8).enumerated().reduce(0 as UInt64) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) } }
            // By their first eight bytes, if those tell them apart, and otherwise by their lengths too, which take longer to find.
            let isCounted = Set(beginnings).count < plain.count
            let words = zip(plain, beginnings).map { isCounted ? $1 ^ UInt64(min(names[$0].utf8.count, 32)) << 32 : $1 }
            // Always the same for the same names. A few tries are enough for a few names; for many, numbers up to eight times as many as there are.
            let smallest = max(1, Int.bitWidth - max(plain.count - 1, 1).leadingZeroBitCount)
            var best: (shared: Int, multiplier: UInt64, bits: Int) = (.max, 1, smallest), state: UInt64 = 0
            search: for bits in smallest...smallest + 3 {
                for _ in 0..<500 {
                    // SplitMix64.
                    state &+= 0x9E37_79B9_7F4A_7C15
                    var multiplier = (state ^ state >> 30) &* 0xBF58_476D_1CE4_E5B9
                    multiplier = (multiplier ^ multiplier >> 27) &* 0x94D0_49BB_1331_11EB
                    multiplier |= 1
                    let shared = words.count - Set(words.map { ($0 &* multiplier) >> UInt64(64 - bits) }).count
                    if shared < best.shared { best = (shared, multiplier, bits) }
                    if shared == 0 { break search }
                }
            }
            places = zip(plain, words).map { (Int(($1 &* best.multiplier) >> UInt64(64 - best.bits)), $0) }.sorted { $0.slot < $1.slot }
            call = "_slot(\(isCounted ? "countedBy: " : "")0x\(String(best.multiplier, radix: 16, uppercase: true)), bits: \(best.bits))"
        }
    }

    /// A string literal, all ASCII.
    static func literal(_ text: String) -> String {
        "\"" + text.unicodeScalars.map { scalar in
            0x20..<0x7F ~= scalar.value && scalar != "\"" && scalar != "\\" ? String(scalar) : "\\u{\(String(scalar.value, radix: 16))}"
        }.joined() + "\""
    }

    /// `createdAt` as `created_at`, as Foundation does: a word starts at a capital after a small letter, and at the last of several capitals if a small letter follows it.
    static func snakeCase(_ name: String) -> String {
        let letters = Array(name)
        var result = ""
        for (index, letter) in letters.enumerated() {
            if index > 0, letter.isUppercase, letters[index - 1] != "_" {
                let isAfterSmall = !letters[index - 1].isUppercase, isBeforeSmall = index + 1 < letters.count && letters[index + 1].isLowercase
                if isAfterSmall || isBeforeSmall { result += "_" }
            }
            result += letter.lowercased()
        }
        return result
    }
}
