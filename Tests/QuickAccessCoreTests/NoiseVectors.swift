import Foundation

/// Test vectors for the desktop app's IPC, written by snow 0.10.0, ciborium 0.2.2 and serde_json:
/// the libraries and versions that the Bitwarden SDK in the desktop app 2026.11.1 uses. The
/// handshake ran with the fixed ephemeral keys below; copies of the SDK's serde types encoded the
/// frames and messages. These come from that independent implementation, never from this package's output.
enum NoiseVectors {
    /// The client's ephemeral P-256 private key.
    static let initiatorEphemeralPrivateKey = Data(
        hex: "1111111111111111111111111111111111111111111111111111111111111111")
    /// The desktop app's ephemeral P-256 private key.
    static let responderEphemeralPrivateKey = Data(
        hex: "2222222222222222222222222222222222222222222222222222222222222222")
    /// The Noise message `-> e`.
    static let handshakeStartNoiseFrame = Data(
        hex:
            "040217e617f0b6443928278f96999e69a23a4f2c152bdf6d6cdf66e5b80282d4ed194a7debcb97712d2dda3ca85aa876"
            + "5a56f45fc758599652f2897c65306e5794"
    )
    /// The Noise message `<- e, ee`.
    static let handshakeFinishNoiseFrame = Data(
        hex:
            "04d65a93977caa3d1b081852ff57a79e465f1660577304baead505dd3a48589cf350185e895372df6221ea3a137557e4"
            + "73fddb6755f05bd507c3c533fce9c91285548b16c5c22cf3c39251a21d25adcca4"
    )
    /// An RPC request, as the SDK serializes it.
    static let statusRequestJson = Data(
        (#"{"request":{"user_id":"11111111-2222-3333-4444-555555555555"},"#
            + #""request_id":"00000000-0000-4000-8000-000000000001","request_type":"GetBiometricsStatus","#
            + #""response_topic":"RpcResponseMessage:00000000-0000-4000-8000-000000000001"}"#).utf8
    )
    /// `statusRequestJson` sealed with the initiator-to-responder key at nonce 1.
    static let statusRequestCiphertextNonce1 = Data(
        hex:
            "c0104abcea6fe45f41f2d793b8fa2e3d8051e06797d2eb00d1fa25f8914f984da21c92cacb61032e862441490454c41f"
            + "b1a712ca5ea6f13dbce4606e48d1ea31e2d504d2020b41d79aa803fd3ff0bb40fb86b24235f0f350a0aec90edb068f62"
            + "cfa900204e1026c031c0449d6156dc29a796c3c67a6eaf16e611f7ff7f7a172ff506c851f8477168293e884c848f24ea"
            + "0cf19b919044944fc193930273fc4cca96d76e4bcc40b1fec4dce498ac293453c964aaf3efc89e1c07b631f46800f4bc"
            + "c2bee9fe744f8a75216da3e27d69a195897ad1b0b6f61674837949ee3cab34de2a304a14298f26e1d184ad9d7a66b38b"
            + "2dcc"
    )
    /// The answer to `statusRequestJson`, as the SDK serializes it.
    static let statusResponseJson = Data(
        (#"{"result":{"Ok":"Available"},"request_id":"00000000-0000-4000-8000-000000000001","#
            + #""request_type":"GetBiometricsStatus"}"#).utf8
    )
    /// `statusResponseJson` sealed with the responder-to-initiator key at nonce 1.
    static let statusResponseCiphertextNonce1 = Data(
        hex:
            "028acdf254f2772d30158f2b95df0cdf69afba2e3339c50d2306954ba514441d0a821eb5008e53dd2035367cdd8a33c0"
            + "3f289d185ce77a000b494e389343beec5159b1e6cee704eeae723fda43eee75cf189ec6e892e8ae0f9c655dab8a2aae6"
            + "e9f1afb60511a4fafabf12c0c2e7417822a53385c3237c97027b9279f3f6d53a542c6ce72a22"
    )
    /// `Frame::HandshakeStart` carrying `handshakeStartNoiseFrame`.
    static let handshakeStartFrameCbor = Data(
        hex:
            "a16e48616e647368616b655374617274a26b6369706865727375697465781b4e6f6973655f4e4e5f503235365f414553"
            + "47434d5f5348413235366b6e6f6973655f6672616d65984104021718e61718f018b61844183918281827188f18961899"
            + "189e186918a2183a184f182c15182b18df186d186c18df186618e518b802188218d418ed1819184a187d18eb18cb1897"
            + "1871182d182d18da183c18a8185a18a81876185a185618f4185f18c7185818591896185218f21889187c18651830186e"
            + "18571894"
    )
    /// `Frame::HandshakeFinish` carrying `handshakeFinishNoiseFrame`.
    static let handshakeFinishFrameCbor = Data(
        hex:
            "a16f48616e647368616b6546696e69736898510418d6185a18931897187c18aa183d181b081818185218ff185718a718"
            + "9e1846185f161860185718730418ba18ea18d50518dd183a18481858189c18f318501818185e18891853187218df1862"
            + "182118ea183a131875185718e4187318fd18db1867185518f0185b18d50718c318c5183318fc18e918c9121885185418"
            + "8b1618c518c2182c18f318c31892185118a2181d182518ad18cc18a4"
    )
    /// `Frame::TransportFrame` carrying `statusRequestCiphertextNonce1`.
    static let statusRequestTransportFrameCbor = Data(
        hex:
            "a16e5472616e73706f72744672616d65a2677061796c6f616458f2c0104abcea6fe45f41f2d793b8fa2e3d8051e06797"
            + "d2eb00d1fa25f8914f984da21c92cacb61032e862441490454c41fb1a712ca5ea6f13dbce4606e48d1ea31e2d504d202"
            + "0b41d79aa803fd3ff0bb40fb86b24235f0f350a0aec90edb068f62cfa900204e1026c031c0449d6156dc29a796c3c67a"
            + "6eaf16e611f7ff7f7a172ff506c851f8477168293e884c848f24ea0cf19b919044944fc193930273fc4cca96d76e4bcc"
            + "40b1fec4dce498ac293453c964aaf3efc89e1c07b631f46800f4bcc2bee9fe744f8a75216da3e27d69a195897ad1b0b6"
            + "f61674837949ee3cab34de2a304a14298f26e1d184ad9d7a66b38b2dcc656e6f6e636501"
    )
    /// `Frame::TransportFrame` with 300 bytes of 0xAB at nonce 0x0102030405060708.
    static let largeNonceTransportFrameCbor = Data(
        hex:
            "a16e5472616e73706f72744672616d65a2677061796c6f616459012cabababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababababababababababab"
            + "abababababababababababababababababababababababababababababababababababababababab656e6f6e63651b01"
            + "02030405060708"
    )
    /// `Frame::CryptoInvalidated`.
    static let cryptoInvalidatedFrameCbor = Data(hex: "7143727970746f496e76616c696461746564")
}

extension Data {
    /// Test vectors only: traps on anything but an even number of hexadecimal digits.
    init(hex: String) {
        let digits = Array(hex.utf8)
        precondition(digits.count.isMultiple(of: 2), "odd number of hexadecimal digits")
        self.init(
            stride(from: 0, to: digits.count, by: 2).map { index in
                UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16)!
            })
    }
}
