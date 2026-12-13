import Foundation

/// The desktop app's answer to "can this account be unlocked with biometrics right now", in the
/// Bitwarden SDK's names.
public enum BiometricsStatus: String, Sendable, Equatable {
    case available = "Available"
    /// The desktop app was restarted and needs the master password once before biometrics work.
    case unlockNeeded = "UnlockNeeded"
    case hardwareUnavailable = "HardwareUnavailable"
    /// Switched off in the desktop app, or the account is not logged in there.
    case notEnabled = "NotEnabled"
}

public enum DesktopIpcError: Error, Equatable {
    /// The connection ended, or the time limit passed, before the desktop app answered.
    case noReply
    /// The desktop app has no encrypted session for this client any more.
    case secureChannelRejected
    case malformedReply
    /// The desktop app could not handle the request. Carries the name of its error only: the
    /// message that comes with it may quote the request.
    case requestFailed(errorName: String)
}

public enum BiometricUnlockOutcome: Sendable, Equatable {
    case unlocked(SymmetricCryptoKey)
    /// The Touch ID prompt was cancelled or failed.
    case denied
    case unavailable(BiometricsStatus)
}

/// Asks the running Bitwarden desktop app to unlock an account with biometrics, over the IPC of
/// the Bitwarden SDK, which the desktop app serves its browser extension and command line tool with.
///
/// Every request opens a conversation through a new connection:
/// 1. The proxy reports `connected` once it has reached the desktop app.
/// 2. A Noise handshake with the desktop app's renderer process sets up an encrypted session.
/// 3. Each request is an SDK RPC message, JSON in a Noise transport frame. The renderer answers on
///    a topic that the request names.
///
/// The desktop app owns the Touch ID prompt and its own settings decide whether it unlocks; this
/// client only receives the resulting user key.
public struct DesktopBiometricsClient: Sendable {
    private let transport: any DesktopTransport
    private let statusTimeLimit: Duration
    private let touchIdTimeLimit: Duration

    /// - Parameters:
    ///   - statusTimeLimit: For connecting, the handshake and the status request, which need no
    ///     person. A desktop app that cannot answer, for example with its window closed, fails
    ///     after this time.
    ///   - touchIdTimeLimit: For the unlock request, long enough for a person to notice the
    ///     Touch ID prompt and respond to it.
    public init(
        transport: any DesktopTransport,
        statusTimeLimit: Duration = .seconds(5),
        touchIdTimeLimit: Duration = .seconds(60)
    ) {
        self.transport = transport
        self.statusTimeLimit = statusTimeLimit
        self.touchIdTimeLimit = touchIdTimeLimit
    }

    public func requestStatus(userId: String) async throws -> BiometricsStatus {
        // A conversation is not reused.
        defer { transport.close() }
        return try await withTimeLimit(statusTimeLimit) {
            var conversation = try await openConversation(userId: userId)
            return try await conversation.requestStatus()
        }
    }

    /// Shows the desktop app's Touch ID prompt, if biometric unlock is available for the account.
    public func requestUnlock(userId: String) async throws -> BiometricUnlockOutcome {
        defer { transport.close() }
        let (openedConversation, status) = try await withTimeLimit(statusTimeLimit) {
            var conversation = try await openConversation(userId: userId)
            // Asked first because the unlock request answers only with a key or without one; the
            // status says why there is none.
            let status = try await conversation.requestStatus()
            return (conversation, status)
        }
        guard status == .available else {
            return .unavailable(status)
        }
        var conversation = openedConversation
        let response: UnlockBiometricsResponse = try await withTimeLimit(touchIdTimeLimit) {
            try await conversation.request(type: "UnlockBiometrics")
        }
        guard let encodedUserKey = response.userKey else {
            return .denied
        }
        return .unlocked(try SymmetricCryptoKey(base64Encoded: encodedUserKey))
    }

    /// Closing the transport ends the stream of received messages, which is what makes a waiting
    /// conversation give up.
    private func withTimeLimit<Outcome>(
        _ timeLimit: Duration,
        _ converse: () async throws -> Outcome
    ) async throws -> Outcome {
        let transport = transport
        let watchdog = Task {
            try await Task.sleep(for: timeLimit)
            transport.close()
        }
        defer { watchdog.cancel() }
        return try await converse()
    }

    private func openConversation(userId: String) async throws -> Conversation {
        var payloadIterator = transport.receivedPayloads.makeAsyncIterator()

        // The proxy announces when it has reached the desktop app's socket.
        while true {
            guard let payload = await payloadIterator.next() else {
                throw DesktopIpcError.noReply
            }
            if (try? JSONDecoder().decode(ProxyNotice.self, from: payload))?.command == "connected" {
                break
            }
        }

        let (startMessage, initiator) = try NoiseNnInitiator.start()
        try Conversation.send(.handshakeStart(noiseMessage: startMessage), topic: nil, through: transport)
        while true {
            // Until the session exists, every other frame is ignored, as the SDK does.
            let (frame, _) = try await Conversation.nextRendererFrame(from: &payloadIterator)
            if case .handshakeFinish(let finishMessage) = frame {
                return Conversation(
                    transport: transport,
                    payloadIterator: payloadIterator,
                    userId: userId,
                    transportCipher: try initiator.readFinishMessage(finishMessage)
                )
            }
        }
    }

    /// The encrypted part of the exchange. Used by one task from start to end.
    private struct Conversation {
        /// Where the SDK's biometrics handlers run in the desktop app.
        private static let rendererEndpoint = "DesktopRenderer"
        private static let requestTopic = "RpcRequestMessage"
        private static let responseTopicPrefix = "RpcResponseMessage:"

        let transport: any DesktopTransport
        var payloadIterator: AsyncStream<Data>.Iterator
        let userId: String
        var transportCipher: NoiseTransportCipher

        mutating func requestStatus() async throws -> BiometricsStatus {
            let statusName: String = try await request(type: "GetBiometricsStatus")
            guard let status = BiometricsStatus(rawValue: statusName) else {
                throw DesktopIpcError.malformedReply
            }
            return status
        }

        mutating func request<Response: Decodable>(type requestType: String) async throws -> Response {
            let requestId = UUID().uuidString.lowercased()
            let responseTopic = Self.responseTopicPrefix + requestId
            let request = RpcRequestMessage(
                request: UserRequest(userId: userId),
                requestId: requestId,
                requestType: requestType,
                responseTopic: responseTopic
            )
            let (requestCiphertext, requestNonce) = try transportCipher.seal(JSONEncoder().encode(request))
            try Self.send(
                .transport(ciphertext: requestCiphertext, nonce: requestNonce),
                topic: Self.requestTopic,
                through: transport
            )

            while true {
                let (frame, topic) = try await Self.nextRendererFrame(from: &payloadIterator)
                switch frame {
                case .cryptoInvalidated:
                    throw DesktopIpcError.secureChannelRejected
                case .transport(let responseCiphertext, let responseNonce) where topic == responseTopic:
                    let responseJson = try transportCipher.open(responseCiphertext, nonce: responseNonce)
                    guard
                        let response = try? JSONDecoder().decode(RpcResponseMessage<Response>.self, from: responseJson),
                        response.requestId == requestId,
                        response.requestType == requestType
                    else {
                        throw DesktopIpcError.malformedReply
                    }
                    switch response.result {
                    case .success(let value):
                        return value
                    case .failure(let errorName):
                        throw DesktopIpcError.requestFailed(errorName: errorName)
                    }
                case .transport, .handshakeStart, .handshakeFinish:
                    // Not an answer to this request; a renderer that wants a new session cannot
                    // get one from this client, and the request runs into its time limit.
                    continue
                }
            }
        }

        static func send(_ frame: NoiseFrame, topic: String?, through transport: any DesktopTransport) throws {
            let message = OutgoingIpcMessage(
                message: .init(destination: rendererEndpoint, payload: [UInt8](frame.encoded()), topic: topic)
            )
            try transport.send(payload: JSONEncoder().encode(message))
        }

        /// The next frame that the desktop app's main process forwarded from its renderer.
        static func nextRendererFrame(
            from payloadIterator: inout AsyncStream<Data>.Iterator
        ) async throws -> (frame: NoiseFrame, topic: String?) {
            while let payload = await payloadIterator.next() {
                // Anything else, such as a message from another endpoint, is not part of this
                // conversation.
                guard
                    let message = try? JSONDecoder().decode(ForwardedIpcMessage.self, from: payload),
                    message.type == ForwardedIpcMessage.forwardedType,
                    message.originalSource == rendererEndpoint
                else {
                    continue
                }
                guard let frame = try? NoiseFrame(decoding: Data(message.message.payload)) else {
                    throw DesktopIpcError.malformedReply
                }
                return (frame, message.message.topic)
            }
            throw DesktopIpcError.noReply
        }
    }
}

// MARK: - Wire format

/// What `desktop_proxy` itself says, such as `{"command": "connected"}`.
private struct ProxyNotice: Decodable {
    let command: String?
}

/// A message for another endpoint of the IPC, which the desktop app's main process routes by
/// its destination. Without a topic the key is left out, as JavaScript leaves out `undefined`.
private struct OutgoingIpcMessage: Encodable {
    struct Message: Encodable {
        let destination: String
        let payload: [UInt8]
        let topic: String?
    }

    let type = "bitwarden-ipc-message"
    let message: Message
}

/// A message that the desktop app's main process relays from another endpoint, named in
/// `originalSource`. Endpoints with an id are objects there, which this decoding rejects.
private struct ForwardedIpcMessage: Decodable {
    static let forwardedType = "forwarded-bitwarden-ipc-message"

    struct Message: Decodable {
        let payload: [UInt8]
        let topic: String?
    }

    let type: String
    let message: Message
    let originalSource: String
}

private struct UserRequest: Encodable {
    let userId: String

    private enum CodingKeys: String, CodingKey {
        case userId = "user_id"
    }
}

private struct RpcRequestMessage: Encodable {
    let request: UserRequest
    let requestId: String
    let requestType: String
    let responseTopic: String

    private enum CodingKeys: String, CodingKey {
        case request
        case requestId = "request_id"
        case requestType = "request_type"
        case responseTopic = "response_topic"
    }
}

private struct RpcResponseMessage<Value: Decodable>: Decodable {
    let result: RpcResult<Value>
    let requestId: String
    let requestType: String

    private enum CodingKeys: String, CodingKey {
        case result
        case requestId = "request_id"
        case requestType = "request_type"
    }
}

/// A Rust `Result` as serde writes it: `{"Ok": value}` or `{"Err": error}`, where the error is
/// the name of a unit variant or an object with the variant name as its one key.
private enum RpcResult<Value: Decodable>: Decodable {
    case success(Value)
    case failure(errorName: String)

    private enum CodingKeys: String, CodingKey {
        case ok = "Ok"
        case err = "Err"
    }

    private struct VariantNameKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch (container.contains(.ok), container.contains(.err)) {
        case (true, false):
            self = .success(try container.decode(Value.self, forKey: .ok))
        case (false, true):
            let errorDecoder = try container.superDecoder(forKey: .err)
            if let unitVariantName = try? errorDecoder.singleValueContainer().decode(String.self) {
                self = .failure(errorName: unitVariantName)
            } else {
                let variantKeys = try errorDecoder.container(keyedBy: VariantNameKey.self).allKeys
                guard variantKeys.count == 1 else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: decoder.codingPath, debugDescription: "an error with one variant"))
                }
                self = .failure(errorName: variantKeys[0].stringValue)
            }
        case (true, true), (false, false):
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "exactly one of Ok and Err"))
        }
    }
}

private struct UnlockBiometricsResponse: Decodable {
    /// Absent when the Touch ID prompt was cancelled or failed.
    let userKey: String?

    private enum CodingKeys: String, CodingKey {
        case userKey = "user_key"
    }
}
