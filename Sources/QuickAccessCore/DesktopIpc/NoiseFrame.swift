import Foundation

/// A frame of the encryption layer of the desktop app's IPC: the `Frame` enum of the Bitwarden SDK's
/// Noise crypto provider, in the CBOR that serde and ciborium write for it. An enum variant is a
/// map with the variant name as its one key, a unit variant just the name, `Vec<u8>` an array of
/// integers and the transport payload a byte string.
enum NoiseFrame: Equatable {
    /// The first handshake message, from the side that starts the session.
    case handshakeStart(noiseMessage: Data)
    /// The second handshake message, which completes the session.
    case handshakeFinish(noiseMessage: Data)
    /// An encrypted message; `nonce` counts the messages sent in one direction of the session.
    case transport(ciphertext: Data, nonce: UInt64)
    /// Sent by a side that has no session for a transport frame it received.
    case cryptoInvalidated

    enum DecodingError: Error, Equatable {
        case unexpectedShape
        case unsupportedCipherSuite(String)
    }

    private static let handshakeStartName = "HandshakeStart"
    private static let handshakeFinishName = "HandshakeFinish"
    private static let transportName = "TransportFrame"
    private static let cryptoInvalidatedName = "CryptoInvalidated"

    func encoded() -> Data {
        cborValue.encoded()
    }

    init(decoding encoded: Data) throws {
        switch try CborValue(decoding: encoded) {
        case .textString(Self.cryptoInvalidatedName):
            self = .cryptoInvalidated
        case .map(let entries) where entries.count == 1:
            self = try Self.decodeVariant(named: entries[0].key, content: entries[0].value)
        default:
            throw DecodingError.unexpectedShape
        }
    }

    private var cborValue: CborValue {
        switch self {
        case .handshakeStart(let noiseMessage):
            .map([
                CborMapEntry(
                    key: Self.handshakeStartName,
                    value: .map([
                        CborMapEntry(key: "ciphersuite", value: .textString(NoiseHandshake.protocolName)),
                        CborMapEntry(key: "noise_frame", value: Self.encodeByteArray(noiseMessage)),
                    ])
                )
            ])
        case .handshakeFinish(let noiseMessage):
            .map([CborMapEntry(key: Self.handshakeFinishName, value: Self.encodeByteArray(noiseMessage))])
        case .transport(let ciphertext, let nonce):
            .map([
                CborMapEntry(
                    key: Self.transportName,
                    value: .map([
                        CborMapEntry(key: "payload", value: .byteString(ciphertext)),
                        CborMapEntry(key: "nonce", value: .unsignedInteger(nonce)),
                    ])
                )
            ])
        case .cryptoInvalidated:
            .textString(Self.cryptoInvalidatedName)
        }
    }

    private static func decodeVariant(named name: String, content: CborValue) throws -> NoiseFrame {
        switch (name, content) {
        case (handshakeStartName, .map(let fields)):
            let cipherSuite = try field("ciphersuite", in: fields)
            guard case .textString(let cipherSuiteName) = cipherSuite else {
                throw DecodingError.unexpectedShape
            }
            guard cipherSuiteName == NoiseHandshake.protocolName else {
                throw DecodingError.unsupportedCipherSuite(cipherSuiteName)
            }
            return .handshakeStart(noiseMessage: try decodeByteArray(field("noise_frame", in: fields)))
        case (handshakeFinishName, _):
            return .handshakeFinish(noiseMessage: try decodeByteArray(content))
        case (transportName, .map(let fields)):
            guard case .byteString(let ciphertext) = try field("payload", in: fields),
                case .unsignedInteger(let nonce) = try field("nonce", in: fields)
            else {
                throw DecodingError.unexpectedShape
            }
            return .transport(ciphertext: ciphertext, nonce: nonce)
        default:
            throw DecodingError.unexpectedShape
        }
    }

    private static func field(_ name: String, in fields: [CborMapEntry]) throws -> CborValue {
        guard let value = fields.first(where: { $0.key == name })?.value else {
            throw DecodingError.unexpectedShape
        }
        return value
    }

    private static func encodeByteArray(_ bytes: Data) -> CborValue {
        .array(bytes.map { .unsignedInteger(UInt64($0)) })
    }

    private static func decodeByteArray(_ value: CborValue) throws -> Data {
        guard case .array(let elements) = value else {
            throw DecodingError.unexpectedShape
        }
        return Data(
            try elements.map { element in
                guard case .unsignedInteger(let number) = element, let byte = UInt8(exactly: number) else {
                    throw DecodingError.unexpectedShape
                }
                return byte
            })
    }
}
