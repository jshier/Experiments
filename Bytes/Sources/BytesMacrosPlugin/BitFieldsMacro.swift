public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@BitFields(Byte.self, reserved: 0...0)`: a struct of flags and fields packed into one value.
///
/// Generates `init(rawValue:) throws(BytesError)` (decoding every field, checking the reserved bits), `rawValue`
/// (encoding), a memberwise `init`, and `BinaryParsable`, `BinaryWritable`, and `FixedSizeBinary` conformances,
/// so a reader reads it in one call: `try reader.read(ConnectFlags.self)`.
public struct BitFieldsMacro: MemberMacro, ExtensionMacro {
    /// The storage type and how it's read and written.
    struct Storage {
        let type: String
        let byteCount: Int
        let bitCount: Int
        /// The byte order, for storage wider than a byte; `nil` there for the cursor's.
        let byteOrder: String?

        /// Whether the fields are stored in the byte order of the cursor that reads them.
        var inCursorOrder: Bool { byteCount > 1 && byteOrder == nil }

        var zero: String { type == "Byte" ? "Byte.zero" : "0" }

        func read(_ reader: String) -> String {
            switch type {
            case "Byte": "\(reader).read(Byte.self)"
            case "UInt8": "\(reader).read(UInt8.self)"
            default: byteOrder.map { "\(reader).read(Byte\(byteCount).self, \($0))" } ?? "\(reader).read(\(type).self)"
            }
        }

        func write(_ value: String, _ writer: String) -> String {
            switch type {
            case "Byte", "UInt8": "\(writer).write(\(value))"
            default: byteOrder.map { "\(writer).write(\(value), as: Byte\(byteCount).self, \($0))" } ?? "\(writer).write(\(value))"
            }
        }
    }

    static func storage(of node: AttributeSyntax) throws -> Storage {
        guard case let .argumentList(arguments) = node.arguments, let first = arguments.first else {
            throw MacroError("@BitFields needs its storage type: @BitFields(Byte.self)")
        }
        let type = first.expression.metatypeName
        let order = arguments.dropFirst().first { $0.label == nil }?.expression.trimmedDescription
        switch type {
        case "Byte", "UInt8": return Storage(type: type, byteCount: 1, bitCount: 8, byteOrder: nil)
        case "UInt16", "UInt32", "UInt64":
            let bytes = type == "UInt16" ? 2 : type == "UInt32" ? 4 : 8
            // Without a byte order, the cursor's: read only from byte-ordered cursors.
            return Storage(type: type, byteCount: bytes, bitCount: bytes * 8, byteOrder: order)
        default:
            throw MacroError("@BitFields stores its fields in Byte, UInt8, UInt16, UInt32, or UInt64, not \(type)")
        }
    }

    /// Each property's descriptor expression, kind, and name.
    struct Field {
        let name: String
        let type: String
        let kind: FieldValueKind
        /// `BitFlag(bit: 7)` or `BitField<…>(bits: 3...4)`.
        let descriptor: String
        /// The value the field must hold (`expecting:`), as source text.
        var expected: String?
        /// The bits it covers, counted from the least significant, when its position is a literal.
        var bits: ClosedRange<Int>?
    }

    /// Rejects fields that overlap each other or a reserved range, or reach past the storage, where the positions
    /// are literals.
    static func checkLayout(_ fields: [Field], reserved: [String], storage: Storage, properties: [MarkedProperty]) throws {
        var claimed: [(name: String, bits: ClosedRange<Int>, node: VariableDeclSyntax?)] = []
        for range in reserved {
            if let bits = closedRangeBounds(ExprSyntax(stringLiteral: range)) {
                claimed.append(("reserved bits \(bits.lowerBound)...\(bits.upperBound)", bits, nil))
            }
        }
        for (field, property) in zip(fields, properties) {
            guard let bits = field.bits else { continue }
            guard bits.lowerBound >= 0 && bits.upperBound < storage.bitCount else {
                throw MacroError("'\(field.name)' covers bits \(bits.lowerBound)...\(bits.upperBound), past \(storage.type)'s \(storage.bitCount)",
                                 at: property.declaration)
            }
            if let other = claimed.first(where: { $0.bits.overlaps(bits) }) {
                throw MacroError("'\(field.name)' overlaps \(other.node == nil ? other.name : "'\(other.name)'")", at: property.declaration)
            }
            claimed.append((field.name, bits, property.declaration))
        }
    }

    /// Rejects an integer property too narrow for its field when the bit range is a literal: decoding would drop
    /// the field's high bits (or, for a signed type as wide as the field, its top values would turn negative).
    static func checkWidth(of range: ExprSyntax?, fitsIn type: String, _ property: MarkedProperty) throws {
        let typeBits: Int? = switch type {
        case "Int8": 7
        case "UInt8": 8
        case "Int16": 15
        case "UInt16": 16
        case "Int32": 31
        case "UInt32": 32
        default: nil // 64-bit types hold any field.
        }
        // `0...11` arrives unfolded from the compiler (a sequence) and folded from tests (an infix expression).
        guard let typeBits, let bounds = closedRangeBounds(range) else { return }
        let width = bounds.count
        guard width <= typeBits else {
            throw MacroError(
                "@Field '\(property.name)' is \(width) bits, more than \(type) holds: use a wider type", at: property.declaration
            )
        }
    }

    static func fields(of declaration: some DeclGroupSyntax, storage: Storage) throws -> [Field] {
        try declaration.markedProperties().map { property in
            let kind = FieldValueKind(type: property.type)
            switch property.markerName {
            case "Flag":
                guard case .bool = kind else { throw MacroError("@Flag '\(property.name)' must be a Bool", at: property.declaration) }
                let expected = property.argument("expecting")?.trimmedDescription
                if let bit = property.argument("bit") {
                    let position = bit.integerLiteralValue.flatMap { Int(exactly: $0) }.map { $0...$0 }
                    return Field(name: property.name, type: property.type, kind: kind, descriptor: "BitFlag(bit: \(bit.trimmedDescription))",
                                 expected: expected, bits: position)
                }
                if let bit = property.argument("bitFromMostSignificant") {
                    let position = bit.integerLiteralValue.flatMap { Int(exactly: $0) }.map { storage.bitCount - 1 - $0 }.map { $0...$0 }
                    return Field(name: property.name, type: property.type, kind: kind,
                                 descriptor: "BitFlag(bitFromMostSignificant: \(bit.trimmedDescription), of: \(storage.bitCount))",
                                 expected: expected, bits: position)
                }
                throw MacroError("@Flag needs bit: or bitFromMostSignificant:", at: property.declaration)
            case "Field":
                let valueType: String = switch kind {
                case .bool: throw MacroError("A Bool field is a @Flag", at: property.declaration)
                case .float: throw MacroError("'\(property.name)': a floating-point field belongs in a @BinaryRecord", at: property.declaration)
                case .integer: "Int"
                case let .bits(type), let .rawRepresentable(type): type
                }
                if case let .integer(type) = kind {
                    try checkWidth(of: property.argument("bits") ?? property.argument("bitsFromMostSignificant"), fitsIn: type, property)
                }
                let expected = property.argument("expecting")?.trimmedDescription
                if let bits = property.argument("bits") {
                    return Field(name: property.name, type: property.type, kind: kind,
                                 descriptor: "BitField<\(valueType)>(bits: \(bits.trimmedDescription))",
                                 expected: expected, bits: closedRangeBounds(bits))
                }
                if let bits = property.argument("bitsFromMostSignificant") {
                    let fromLeast = closedRangeBounds(bits).map { (storage.bitCount - 1 - $0.upperBound)...(storage.bitCount - 1 - $0.lowerBound) }
                    return Field(name: property.name, type: property.type, kind: kind,
                                 descriptor: "BitField<\(valueType)>(bitsFromMostSignificant: \(bits.trimmedDescription), of: \(storage.bitCount))",
                                 expected: expected, bits: fromLeast)
                }
                throw MacroError("@Field needs bits: or bitsFromMostSignificant:", at: property.declaration)
            case "Magic":
                throw MacroError("@Magic belongs in a @BinaryRecord", at: property.declaration)
            default:
                throw MacroError("'\(property.name)' needs @Flag or @Field: every stored property of a @BitFields struct is a field", at: property.declaration)
            }
        }
    }

    static func reservedRanges(of node: AttributeSyntax) -> [String] {
        guard case let .argumentList(arguments) = node.arguments else { return [] }
        var ranges: [String] = []
        var collecting = false
        for argument in arguments {
            if argument.label?.text == "reserved" { collecting = true } else if argument.label != nil { collecting = false }
            if collecting { ranges.append(argument.expression.trimmedDescription) }
        }
        return ranges
    }

    public static func expansion(
        of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        try context.reportingAtProperties {
            let storage = try storage(of: node)
            let fields = try fields(of: declaration, storage: storage)
            try checkLayout(fields, reserved: reservedRanges(of: node), storage: storage, properties: declaration.markedProperties())
            let access = declaration.accessPrefix
            let inlinable = inliningAttributes(access)

            var decode = reservedRanges(of: node).map { "try rawValue.requireZero(BitField<Int>(bits: \($0)))" }
            var encode: [String] = []
            for field in fields {
                switch field.kind {
                case .bool, .bits:
                    decode.append("self.\(field.name) = rawValue[\(field.descriptor)]")
                    encode.append("raw[\(field.descriptor)] = \(field.name)")
                case let .integer(type):
                    decode.append("self.\(field.name) = \(type)(truncatingIfNeeded: rawValue[\(field.descriptor)])")
                    encode.append("raw[\(field.descriptor)] = Int(\(field.name))")
                case .rawRepresentable, .float:
                    decode.append("self.\(field.name) = try rawValue.value(of: \(field.descriptor))")
                    encode.append("raw[\(field.descriptor)] = \(field.name)")
                }
                if let expected = field.expected {
                    decode.append("guard self.\(field.name) == \(expected) else { throw .mismatch }")
                }
            }
            let parameters = fields.map { field in
                field.expected.map { "\(field.name): \(field.type) = \($0)" } ?? "\(field.name): \(field.type)"
            }.joined(separator: ", ")
            let assignments = fields.map { "self.\($0.name) = \($0.name)" }.joined(separator: "\n")

            return [
                """
                \(raw: inlinable)\(raw: access)init(\(raw: parameters)) {
                \(raw: assignments)
                }
                """,
                """
                /// Decodes every field from `rawValue`, checking its reserved bits, then calls `validate()`.
                ///
                /// - Throws: `BytesError.invalidValue` if a reserved bit is set or a field has no matching case;
                ///   `BytesError.mismatch` if a field with an expected value holds another; what `validate()` throws.
                \(raw: inlinable)\(raw: access)init(rawValue: \(raw: storage.type)) throws(BytesError) {
                \(raw: decode.joined(separator: "\n"))
                try self.validate()
                }
                """,
                """
                /// The fields packed into one value.
                \(raw: inlinable)\(raw: access)var rawValue: \(raw: storage.type) {
                var raw: \(raw: storage.type) = \(raw: storage.zero)
                \(raw: encode.joined(separator: "\n"))
                return raw
                }
                """,
            ]
        }
    }

    public static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // Errors are reported once, by the member expansion: here they just mean no extension.
        do {
            let storage = try storage(of: node)
            let access = declaration.accessPrefix
            let inlinable = inliningAttributes(access)
            let generic = genericInliningAttributes(access)
            let (conformances, mode) = storage.inCursorOrder
                ? ("ByteOrderedParsable, ByteOrderedWritable", "ByteOrderedCursorMode")
                : ("BinaryParsable, BinaryWritable", "BytesCursorMode")
            let declaration: DeclSyntax = """
            extension \(type.trimmed): \(raw: conformances), FixedSizeBinary {
            /// Reads the value and decodes its fields. Consumes nothing if it throws: a reserved bit set, or a field
            /// with no matching case.
            \(raw: generic)\(raw: access)init<Mode: \(raw: mode)>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            let __start = reader.position
            let __rawValue = try \(raw: storage.read("reader"))
            do throws(BytesError) {
            try self.init(rawValue: __rawValue)
            } catch {
            reader.rewind(to: __start)
            throw error
            }
            }
            \(raw: generic)\(raw: access)func write<Mode: \(raw: mode)>(to writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
            try \(raw: storage.write("rawValue", "writer"))
            }
            \(raw: inlinable)\(raw: access)static var byteCount: Int { \(raw: storage.byteCount) }
            }
            """
            return [declaration.cast(ExtensionDeclSyntax.self)]
        } catch {
            return []
        }
    }
}
