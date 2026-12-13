import CryptoKit
import Foundation
import XCTest

@testable import QuickAccessCore

final class NoiseHandshakeTests: XCTestCase {
    private func startWithVectorKey() throws -> (startMessage: Data, initiator: NoiseNnInitiator) {
        try NoiseNnInitiator.start(
            ephemeralPrivateKey: P256.KeyAgreement.PrivateKey(
                rawRepresentation: NoiseVectors.initiatorEphemeralPrivateKey)
        )
    }

    private func makeCipherFromVectorHandshake() throws -> NoiseTransportCipher {
        try startWithVectorKey().initiator.readFinishMessage(NoiseVectors.handshakeFinishNoiseFrame)
    }

    func test_start__writesTheStartMessageThatSnowWrites() throws {
        let (startMessage, _) = try startWithVectorKey()

        XCTAssertEqual(startMessage, NoiseVectors.handshakeStartNoiseFrame)
    }

    func test_readFinishMessage__derivesTheSendKeyOfSnow() throws {
        var transportCipher = try makeCipherFromVectorHandshake()

        let (ciphertext, nonce) = try transportCipher.seal(NoiseVectors.statusRequestJson)

        XCTAssertEqual(ciphertext, NoiseVectors.statusRequestCiphertextNonce1)
        XCTAssertEqual(nonce, 1)
    }

    func test_readFinishMessage__derivesTheReceiveKeyOfSnow() throws {
        var transportCipher = try makeCipherFromVectorHandshake()

        let plaintext = try transportCipher.open(NoiseVectors.statusResponseCiphertextNonce1, nonce: 1)

        XCTAssertEqual(plaintext, NoiseVectors.statusResponseJson)
    }

    func test_readFinishMessage__throwsWhenTheAuthenticationTagWasAltered() throws {
        var alteredFinishMessage = NoiseVectors.handshakeFinishNoiseFrame
        alteredFinishMessage[alteredFinishMessage.count - 1] ^= 0x01

        XCTAssertThrowsError(try startWithVectorKey().initiator.readFinishMessage(alteredFinishMessage)) { error in
            XCTAssertEqual(error as? CryptoError, .authenticationFailed)
        }
    }

    func test_readFinishMessage__throwsWhenThePublicKeyIsNotOnTheCurve() throws {
        let notOnTheCurve = Data([0x04]) + Data(repeating: 0, count: 64) + Data(repeating: 0, count: 16)

        XCTAssertThrowsError(try startWithVectorKey().initiator.readFinishMessage(notOnTheCurve)) { error in
            XCTAssertEqual(error as? CryptoError, .malformedNoiseMessage)
        }
    }

    func test_readFinishMessage__throwsWhenTheMessageCarriesAPayload() throws {
        let longerMessage = NoiseVectors.handshakeFinishNoiseFrame + Data([0])

        XCTAssertThrowsError(try startWithVectorKey().initiator.readFinishMessage(longerMessage)) { error in
            XCTAssertEqual(error as? CryptoError, .malformedNoiseMessage)
        }
    }

    func test_seal__countsNoncesUpFromOne() throws {
        var transportCipher = try makeCipherFromVectorHandshake()

        let nonces = try (0..<3).map { _ in try transportCipher.seal(Data("ping".utf8)).nonce }

        XCTAssertEqual(nonces, [1, 2, 3])
    }

    func test_open__rejectsANonceThatWasReceivedBefore() throws {
        var transportCipher = try makeCipherFromVectorHandshake()
        _ = try transportCipher.open(NoiseVectors.statusResponseCiphertextNonce1, nonce: 1)

        XCTAssertThrowsError(try transportCipher.open(NoiseVectors.statusResponseCiphertextNonce1, nonce: 1)) { error in
            XCTAssertEqual(error as? CryptoError, .replayedNoiseMessage)
        }
    }

    func test_open__throwsWhenTheCiphertextWasAltered() throws {
        var transportCipher = try makeCipherFromVectorHandshake()
        var alteredCiphertext = NoiseVectors.statusResponseCiphertextNonce1
        alteredCiphertext[0] ^= 0x01

        XCTAssertThrowsError(try transportCipher.open(alteredCiphertext, nonce: 1)) { error in
            XCTAssertEqual(error as? CryptoError, .authenticationFailed)
        }
    }

    func test_open__acceptsTheNextMessageAfterARejectedOne() throws {
        var transportCipher = try makeCipherFromVectorHandshake()
        var alteredCiphertext = NoiseVectors.statusResponseCiphertextNonce1
        alteredCiphertext[0] ^= 0x01
        _ = try? transportCipher.open(alteredCiphertext, nonce: 1)

        let plaintext = try transportCipher.open(NoiseVectors.statusResponseCiphertextNonce1, nonce: 1)

        XCTAssertEqual(plaintext, NoiseVectors.statusResponseJson)
    }

    func test_responderTestDouble__writesTheFinishMessageThatSnowWrites() throws {
        let (finishMessage, _) = try NoiseNnResponder.respond(
            to: NoiseVectors.handshakeStartNoiseFrame,
            ephemeralPrivateKey: P256.KeyAgreement.PrivateKey(
                rawRepresentation: NoiseVectors.responderEphemeralPrivateKey)
        )

        XCTAssertEqual(finishMessage, NoiseVectors.handshakeFinishNoiseFrame)
    }
}

final class NoiseFrameTests: XCTestCase {
    func test_encoded__writesTheHandshakeStartThatCiboriumWrites() {
        let frame = NoiseFrame.handshakeStart(noiseMessage: NoiseVectors.handshakeStartNoiseFrame)

        XCTAssertEqual(frame.encoded(), NoiseVectors.handshakeStartFrameCbor)
    }

    func test_encoded__writesTheTransportFrameThatCiboriumWrites() {
        let frame = NoiseFrame.transport(ciphertext: NoiseVectors.statusRequestCiphertextNonce1, nonce: 1)

        XCTAssertEqual(frame.encoded(), NoiseVectors.statusRequestTransportFrameCbor)
    }

    func test_encoded__writesCryptoInvalidatedAsCiboriumDoes() {
        XCTAssertEqual(NoiseFrame.cryptoInvalidated.encoded(), NoiseVectors.cryptoInvalidatedFrameCbor)
    }

    func test_init__readsTheHandshakeFinishThatCiboriumWrites() throws {
        let frame = try NoiseFrame(decoding: NoiseVectors.handshakeFinishFrameCbor)

        XCTAssertEqual(frame, .handshakeFinish(noiseMessage: NoiseVectors.handshakeFinishNoiseFrame))
    }

    func test_init__readsATransportFrameWithLongPayloadAndLargeNonce() throws {
        let frame = try NoiseFrame(decoding: NoiseVectors.largeNonceTransportFrameCbor)

        XCTAssertEqual(frame, .transport(ciphertext: Data(repeating: 0xAB, count: 300), nonce: 0x0102_0304_0506_0708))
    }

    func test_init__readsCryptoInvalidated() throws {
        XCTAssertEqual(try NoiseFrame(decoding: NoiseVectors.cryptoInvalidatedFrameCbor), .cryptoInvalidated)
    }

    func test_init__readsWhatItWrites() throws {
        let frame = NoiseFrame.handshakeStart(noiseMessage: NoiseVectors.handshakeStartNoiseFrame)

        XCTAssertEqual(try NoiseFrame(decoding: frame.encoded()), frame)
    }

    func test_init__rejectsAnotherCipherSuite() throws {
        let otherSuiteFrame = CborValue.map([
            CborMapEntry(
                key: "HandshakeStart",
                value: .map([
                    CborMapEntry(key: "ciphersuite", value: .textString("Noise_NN_25519_AESGCM_SHA256")),
                    CborMapEntry(key: "noise_frame", value: .array([.unsignedInteger(4)])),
                ])
            )
        ])

        XCTAssertThrowsError(try NoiseFrame(decoding: otherSuiteFrame.encoded())) { error in
            XCTAssertEqual(
                error as? NoiseFrame.DecodingError, .unsupportedCipherSuite("Noise_NN_25519_AESGCM_SHA256"))
        }
    }

    func test_init__rejectsAByteArrayElementAbove255() throws {
        let frame = CborValue.map([CborMapEntry(key: "HandshakeFinish", value: .array([.unsignedInteger(256)]))])

        XCTAssertThrowsError(try NoiseFrame(decoding: frame.encoded())) { error in
            XCTAssertEqual(error as? NoiseFrame.DecodingError, .unexpectedShape)
        }
    }

    func test_init__rejectsAnUnknownVariant() throws {
        XCTAssertThrowsError(try NoiseFrame(decoding: CborValue.textString("Unknown").encoded())) { error in
            XCTAssertEqual(error as? NoiseFrame.DecodingError, .unexpectedShape)
        }
    }
}

final class CborValueTests: XCTestCase {
    func test_init__rejectsTrailingBytes() {
        XCTAssertThrowsError(try CborValue(decoding: NoiseVectors.cryptoInvalidatedFrameCbor + Data([0]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .trailingBytes)
        }
    }

    func test_init__rejectsTruncatedInput() {
        XCTAssertThrowsError(try CborValue(decoding: NoiseVectors.handshakeFinishFrameCbor.dropLast())) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .truncated)
        }
    }

    func test_init__rejectsEmptyInput() {
        XCTAssertThrowsError(try CborValue(decoding: Data())) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .truncated)
        }
    }

    func test_init__rejectsAnIndefiniteLengthMap() {
        XCTAssertThrowsError(try CborValue(decoding: Data([0xBF, 0xFF]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .unsupportedItem(initialByte: 0xBF))
        }
    }

    func test_init__rejectsANegativeInteger() {
        XCTAssertThrowsError(try CborValue(decoding: Data([0x20]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .unsupportedItem(initialByte: 0x20))
        }
    }

    func test_init__rejectsATag() {
        XCTAssertThrowsError(try CborValue(decoding: Data([0xC0, 0x00]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .unsupportedItem(initialByte: 0xC0))
        }
    }

    func test_init__rejectsACountBeyondTheInput() {
        let arrayOfTwoToThe63Elements = Data([0x9B, 0x80, 0, 0, 0, 0, 0, 0, 0])

        XCTAssertThrowsError(try CborValue(decoding: arrayOfTwoToThe63Elements)) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .truncated)
        }
    }

    func test_init__rejectsTextThatIsNotUtf8() {
        XCTAssertThrowsError(try CborValue(decoding: Data([0x61, 0xFF]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .textIsNotUtf8)
        }
    }

    func test_init__rejectsNestingDeeperThanAnyFrame() {
        let deeplyNested = Data(repeating: 0x81, count: 100) + Data([0x00])

        XCTAssertThrowsError(try CborValue(decoding: deeplyNested)) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .nestedTooDeeply)
        }
    }

    func test_init__rejectsAMapKeyThatIsNotText() {
        XCTAssertThrowsError(try CborValue(decoding: Data([0xA1, 0x00, 0x00]))) { error in
            XCTAssertEqual(error as? CborValue.DecodingError, .unsupportedItem(initialByte: 0xA1))
        }
    }
}
