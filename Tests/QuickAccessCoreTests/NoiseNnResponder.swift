import CryptoKit
import Foundation

@testable import QuickAccessCore

/// The desktop app's side of the Noise handshake, for the fake desktop app. Checked against snow's
/// output by `NoiseHandshakeTests`, so the fake answers as the real desktop app does.
enum NoiseNnResponder {
    static func respond(
        to startMessage: Data,
        ephemeralPrivateKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey()
    ) throws -> (finishMessage: Data, transportCipher: NoiseTransportCipher) {
        var symmetricState = NoiseSymmetricState(protocolName: NoiseHandshake.protocolName)
        symmetricState.mixHash(Data())

        let remoteEphemeralPublicKeyBytes = Data(startMessage.prefix(NoiseHandshake.publicKeyByteCount))
        let remoteEphemeralPublicKey = try P256.KeyAgreement.PublicKey(
            x963Representation: remoteEphemeralPublicKeyBytes)
        symmetricState.mixHash(remoteEphemeralPublicKeyBytes)
        _ = try symmetricState.decryptAndHash(Data(startMessage.dropFirst(NoiseHandshake.publicKeyByteCount)))

        let ephemeralPublicKey = ephemeralPrivateKey.publicKey.x963Representation
        symmetricState.mixHash(ephemeralPublicKey)
        symmetricState.mixKey(try NoiseSymmetricState.agree(ephemeralPrivateKey, with: remoteEphemeralPublicKey))
        let finishMessage = ephemeralPublicKey + (try symmetricState.encryptAndHash(Data()))

        let (initiatorToResponderKey, responderToInitiatorKey) = symmetricState.split()
        return (
            finishMessage,
            NoiseTransportCipher(sendKey: responderToInitiatorKey, receiveKey: initiatorToResponderKey)
        )
    }
}
