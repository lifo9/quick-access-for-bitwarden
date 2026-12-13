import Foundation

/// The subset of CBOR (RFC 8949) that the frames of the desktop app's IPC use: unsigned integers,
/// byte strings, text strings, arrays and maps with text keys, all of definite length. Every other
/// item, such as a negative integer, a tag, a float or an indefinite length, is rejected.
enum CborValue: Equatable {
    case unsignedInteger(UInt64)
    case byteString(Data)
    case textString(String)
    case array([CborValue])
    /// The entries in their encoded order, which is the order serde writes a struct's fields in.
    case map([CborMapEntry])

    enum DecodingError: Error, Equatable {
        case truncated
        case unsupportedItem(initialByte: UInt8)
        case textIsNotUtf8
        case trailingBytes
        case nestedTooDeeply
    }

    /// Deeper than any frame of the IPC; the limit keeps hostile input from exhausting the stack.
    private static let maxNestingDepth = 16

    private enum MajorType: UInt8 {
        case unsignedInteger = 0
        case byteString = 2
        case textString = 3
        case array = 4
        case map = 5
    }

    func encoded() -> Data {
        switch self {
        case .unsignedInteger(let number):
            Self.encodeHead(.unsignedInteger, argument: number)
        case .byteString(let bytes):
            Self.encodeHead(.byteString, argument: UInt64(bytes.count)) + bytes
        case .textString(let text):
            Self.encodeHead(.textString, argument: UInt64(text.utf8.count)) + Data(text.utf8)
        case .array(let elements):
            elements.reduce(Self.encodeHead(.array, argument: UInt64(elements.count))) { $0 + $1.encoded() }
        case .map(let entries):
            entries.reduce(Self.encodeHead(.map, argument: UInt64(entries.count))) {
                $0 + CborValue.textString($1.key).encoded() + $1.value.encoded()
            }
        }
    }

    /// Decodes exactly one item that spans all of `encoded`.
    init(decoding encoded: Data) throws {
        var reader = Reader(bytes: [UInt8](encoded))
        self = try reader.readValue(depth: 0)
        guard reader.isAtEnd else {
            throw DecodingError.trailingBytes
        }
    }

    /// The shortest head, which is also what ciborium writes.
    private static func encodeHead(_ majorType: MajorType, argument: UInt64) -> Data {
        let majorTypeBits = majorType.rawValue << 5
        return switch argument {
        case 0..<24:
            Data([majorTypeBits | UInt8(argument)])
        case 24...UInt64(UInt8.max):
            Data([majorTypeBits | 24, UInt8(argument)])
        case (UInt64(UInt8.max) + 1)...UInt64(UInt16.max):
            Data([majorTypeBits | 25]) + bigEndianBytes(of: UInt16(argument))
        case (UInt64(UInt16.max) + 1)...UInt64(UInt32.max):
            Data([majorTypeBits | 26]) + bigEndianBytes(of: UInt32(argument))
        default:
            Data([majorTypeBits | 27]) + bigEndianBytes(of: argument)
        }
    }

    private static func bigEndianBytes<Integer: FixedWidthInteger>(of integer: Integer) -> Data {
        withUnsafeBytes(of: integer.bigEndian) { Data($0) }
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool {
            offset == bytes.count
        }

        mutating func readValue(depth: Int) throws -> CborValue {
            guard depth < CborValue.maxNestingDepth else {
                throw DecodingError.nestedTooDeeply
            }
            guard let initialByte = try readBytes(count: 1).first else {
                throw DecodingError.truncated
            }
            guard let majorType = MajorType(rawValue: initialByte >> 5) else {
                throw DecodingError.unsupportedItem(initialByte: initialByte)
            }
            let argument = try readArgument(initialByte: initialByte)
            return switch majorType {
            case .unsignedInteger:
                .unsignedInteger(argument)
            case .byteString:
                .byteString(Data(try readBytes(count: argument)))
            case .textString:
                .textString(try readText(byteCount: argument))
            case .array:
                .array(try (0..<checkedElementCount(argument)).map { _ in try readValue(depth: depth + 1) })
            case .map:
                .map(
                    try (0..<checkedElementCount(argument)).map { _ in
                        guard case .textString(let key) = try readValue(depth: depth + 1) else {
                            throw DecodingError.unsupportedItem(initialByte: initialByte)
                        }
                        return CborMapEntry(key: key, value: try readValue(depth: depth + 1))
                    })
            }
        }

        private mutating func readArgument(initialByte: UInt8) throws -> UInt64 {
            let additionalInformation = initialByte & 0x1F
            return switch additionalInformation {
            case 0..<24:
                UInt64(additionalInformation)
            case 24:
                try readBigEndianInteger(byteCount: 1)
            case 25:
                try readBigEndianInteger(byteCount: 2)
            case 26:
                try readBigEndianInteger(byteCount: 4)
            case 27:
                try readBigEndianInteger(byteCount: 8)
            default:
                // 28 to 30 are reserved, 31 is an indefinite length.
                throw DecodingError.unsupportedItem(initialByte: initialByte)
            }
        }

        private mutating func readBigEndianInteger(byteCount: Int) throws -> UInt64 {
            try readBytes(count: UInt64(byteCount)).reduce(0) { ($0 << 8) | UInt64($1) }
        }

        /// Every element takes at least one byte, so a count beyond the remaining bytes is a lie
        /// that would otherwise make the decoder reserve memory for it.
        private func checkedElementCount(_ count: UInt64) throws -> Int {
            guard count <= UInt64(bytes.count - offset) else {
                throw DecodingError.truncated
            }
            return Int(count)
        }

        private mutating func readBytes(count: UInt64) throws -> ArraySlice<UInt8> {
            guard count <= UInt64(bytes.count - offset) else {
                throw DecodingError.truncated
            }
            let end = offset + Int(count)
            defer { offset = end }
            return bytes[offset..<end]
        }

        private mutating func readText(byteCount: UInt64) throws -> String {
            guard let text = String(validating: try readBytes(count: byteCount), as: UTF8.self) else {
                throw DecodingError.textIsNotUtf8
            }
            return text
        }
    }
}

struct CborMapEntry: Equatable {
    let key: String
    let value: CborValue
}
