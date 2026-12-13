import CryptoKit
import Foundation

/// The Noise protocol (revision 34, noiseprotocol.org) as the desktop app's IPC uses it: the NN
/// pattern, P-256 key agreement, AES-256-GCM and SHA-256. NN exchanges two ephemeral keys and
/// authenticates neither side, so it protects against reading, not against a process that sits
/// between the two ends.
enum NoiseHandshake {
    /// The Bitwarden SDK's default cipher suite, in Noise's naming.
    static let protocolName = "Noise_NN_P256_AESGCM_SHA256"
    /// An uncompressed SEC1 point, the encoding the SDK's Noise library (snow) writes.
    static let publicKeyByteCount = 65
    static let authenticationTagByteCount = 16
}

/// The client's side of the handshake, after it has sent its ephemeral public key: it reads the
/// desktop app's ephemeral public key and the tag that proves both derived the same keys.
struct NoiseNnInitiator {
    private let ephemeralPrivateKey: P256.KeyAgreement.PrivateKey
    private let symmetricState: NoiseSymmetricState

    /// Writes the message for `-> e`: the ephemeral public key and an empty, unencrypted payload.
    ///
    /// - Parameter ephemeralPrivateKey: A fresh key for every session; fixed only by tests.
    static func start(
        ephemeralPrivateKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey()
    ) throws -> (startMessage: Data, initiator: NoiseNnInitiator) {
        var symmetricState = NoiseSymmetricState(protocolName: NoiseHandshake.protocolName)
        // The prologue, which the SDK leaves empty.
        symmetricState.mixHash(Data())
        let ephemeralPublicKey = ephemeralPrivateKey.publicKey.x963Representation
        symmetricState.mixHash(ephemeralPublicKey)
        let startMessage = ephemeralPublicKey + (try symmetricState.encryptAndHash(Data()))
        return (
            startMessage, NoiseNnInitiator(ephemeralPrivateKey: ephemeralPrivateKey, symmetricState: symmetricState)
        )
    }

    /// Reads the message for `<- e, ee` and derives the keys of the session.
    func readFinishMessage(_ message: Data) throws -> NoiseTransportCipher {
        var symmetricState = symmetricState
        guard message.count == NoiseHandshake.publicKeyByteCount + NoiseHandshake.authenticationTagByteCount else {
            throw CryptoError.malformedNoiseMessage
        }
        let remoteEphemeralPublicKeyBytes = Data(message.prefix(NoiseHandshake.publicKeyByteCount))
        guard
            let remoteEphemeralPublicKey = try? P256.KeyAgreement.PublicKey(
                x963Representation: remoteEphemeralPublicKeyBytes)
        else {
            throw CryptoError.malformedNoiseMessage
        }
        symmetricState.mixHash(remoteEphemeralPublicKeyBytes)
        symmetricState.mixKey(try NoiseSymmetricState.agree(ephemeralPrivateKey, with: remoteEphemeralPublicKey))
        let payload = try symmetricState.decryptAndHash(Data(message.suffix(NoiseHandshake.authenticationTagByteCount)))
        guard payload.isEmpty else {
            throw CryptoError.malformedNoiseMessage
        }
        let (initiatorToResponderKey, responderToInitiatorKey) = symmetricState.split()
        return NoiseTransportCipher(sendKey: initiatorToResponderKey, receiveKey: responderToInitiatorKey)
    }
}

/// The `SymmetricState` object of the Noise specification, section 5.2, for SHA-256 and AES-GCM.
struct NoiseSymmetricState {
    private static let hashByteCount = SHA256.byteCount

    private var chainingKey: Data
    private var handshakeHash: Data
    private var cipherKey: SymmetricKey?
    private var nonce: UInt64 = 0

    init(protocolName: String) {
        let protocolNameBytes = Data(protocolName.utf8)
        handshakeHash =
            protocolNameBytes.count <= Self.hashByteCount
            ? protocolNameBytes + Data(count: Self.hashByteCount - protocolNameBytes.count)
            : Data(SHA256.hash(data: protocolNameBytes))
        chainingKey = handshakeHash
    }

    /// The x coordinate of the shared point, which is the DH output for P-256 in snow.
    static func agree(
        _ privateKey: P256.KeyAgreement.PrivateKey,
        with publicKey: P256.KeyAgreement.PublicKey
    ) throws -> Data {
        try privateKey.sharedSecretFromKeyAgreement(with: publicKey).withUnsafeBytes { Data($0) }
    }

    mutating func mixHash(_ data: Data) {
        handshakeHash = Data(SHA256.hash(data: handshakeHash + data))
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (nextChainingKey, temporaryKey) = Self.deriveTwoKeys(
            chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial)
        chainingKey = nextChainingKey
        cipherKey = SymmetricKey(data: temporaryKey)
        nonce = 0
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext =
            try cipherKey.map { key in
                try NoiseTransportCipher.seal(plaintext, using: key, nonce: nonce, associatedData: handshakeHash)
            } ?? plaintext
        if cipherKey != nil {
            nonce += 1
        }
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext =
            try cipherKey.map { key in
                try NoiseTransportCipher.open(ciphertext, using: key, nonce: nonce, associatedData: handshakeHash)
            } ?? ciphertext
        if cipherKey != nil {
            nonce += 1
        }
        mixHash(ciphertext)
        return plaintext
    }

    /// The initiator-to-responder key, then the responder-to-initiator key.
    func split() -> (SymmetricKey, SymmetricKey) {
        let (firstKey, secondKey) = Self.deriveTwoKeys(chainingKey: chainingKey, inputKeyMaterial: Data())
        return (SymmetricKey(data: firstKey), SymmetricKey(data: secondKey))
    }

    /// `HKDF(chaining_key, input_key_material, 2)` of the specification, section 4.3.
    private static func deriveTwoKeys(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let temporaryKey = SymmetricKey(data: hmac(inputKeyMaterial, key: SymmetricKey(data: chainingKey)))
        let firstOutput = hmac(Data([0x01]), key: temporaryKey)
        let secondOutput = hmac(firstOutput + Data([0x02]), key: temporaryKey)
        return (firstOutput, secondOutput)
    }

    private static func hmac(_ data: Data, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }
}

/// The keys and nonces of a session after the handshake, one of each for either direction. Unlike
/// plain Noise, the SDK sends every nonce along with its ciphertext, starts counting at 1, and
/// accepts a received nonce only if it is higher than every nonce received before, which drops
/// replayed messages.
struct NoiseTransportCipher {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var lastSentNonce: UInt64 = 0
    private var highestReceivedNonce: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    mutating func seal(_ plaintext: Data) throws -> (ciphertext: Data, nonce: UInt64) {
        let (nonce, hasOverflowed) = lastSentNonce.addingReportingOverflow(1)
        // A reused nonce would reveal the key stream; a session never gets near 2^64 messages.
        precondition(!hasOverflowed, "Noise nonce overflow")
        lastSentNonce = nonce
        return (try Self.seal(plaintext, using: sendKey, nonce: nonce, associatedData: Data()), nonce)
    }

    mutating func open(_ ciphertext: Data, nonce: UInt64) throws -> Data {
        guard nonce > highestReceivedNonce else {
            throw CryptoError.replayedNoiseMessage
        }
        let plaintext = try Self.open(ciphertext, using: receiveKey, nonce: nonce, associatedData: Data())
        highestReceivedNonce = nonce
        return plaintext
    }

    /// AES-256-GCM with Noise's 96 bit nonce: 32 zero bits, then the counter in big endian.
    static func seal(_ plaintext: Data, using key: SymmetricKey, nonce: UInt64, associatedData: Data) throws -> Data {
        let sealedBox = try AES.GCM.seal(
            plaintext,
            using: key,
            nonce: try makeNonce(nonce),
            authenticating: associatedData
        )
        return sealedBox.ciphertext + sealedBox.tag
    }

    static func open(_ ciphertext: Data, using key: SymmetricKey, nonce: UInt64, associatedData: Data) throws -> Data {
        guard ciphertext.count >= NoiseHandshake.authenticationTagByteCount else {
            throw CryptoError.malformedNoiseMessage
        }
        do {
            let sealedBox = try AES.GCM.SealedBox(
                nonce: try makeNonce(nonce),
                ciphertext: ciphertext.dropLast(NoiseHandshake.authenticationTagByteCount),
                tag: ciphertext.suffix(NoiseHandshake.authenticationTagByteCount)
            )
            return try AES.GCM.open(sealedBox, using: key, authenticating: associatedData)
        } catch {
            throw CryptoError.authenticationFailed
        }
    }

    private static func makeNonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }
}
