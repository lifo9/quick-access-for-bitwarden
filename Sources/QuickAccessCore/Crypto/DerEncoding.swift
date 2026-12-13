import Foundation

/// The small subset of ASN.1 DER needed to read the PKCS#8 private keys that Bitwarden stores and
/// hand the Security framework the PKCS#1 form that it imports.
enum DerEncoding {
    enum Tag: UInt8 {
        case integer = 0x02
        case octetString = 0x04
        case objectIdentifier = 0x06
        case sequence = 0x30
    }

    /// Object identifier 1.2.840.113549.1.1.1 (rsaEncryption), content bytes only.
    static let rsaEncryptionObjectIdentifier = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])

    /// Reads consecutive elements out of the content of a constructed element.
    struct Reader {
        private let bytes: [UInt8]
        private var offset = 0

        init(_ data: Data) {
            bytes = [UInt8](data)
        }

        var isAtEnd: Bool {
            offset >= bytes.count
        }

        mutating func readElement(expecting expectedTag: Tag) throws -> Data {
            guard offset < bytes.count, bytes[offset] == expectedTag.rawValue else {
                throw CryptoError.malformedPrivateKey
            }
            offset += 1
            let contentLength = try readLength()
            guard contentLength <= bytes.count - offset else {
                throw CryptoError.malformedPrivateKey
            }
            let content = Data(bytes[offset..<offset + contentLength])
            offset += contentLength
            return content
        }

        private mutating func readLength() throws -> Int {
            guard offset < bytes.count else {
                throw CryptoError.malformedPrivateKey
            }
            let firstByte = bytes[offset]
            offset += 1
            guard firstByte >= 0x80 else {
                return Int(firstByte)
            }
            let numLengthBytes = Int(firstByte & 0x7F)
            // Four length bytes cover 4 GiB, far beyond any key; more would be malformed input.
            guard numLengthBytes >= 1, numLengthBytes <= 4, numLengthBytes <= bytes.count - offset else {
                throw CryptoError.malformedPrivateKey
            }
            let length = bytes[offset..<offset + numLengthBytes].reduce(0) { ($0 << 8) | Int($1) }
            offset += numLengthBytes
            return length
        }
    }
}
