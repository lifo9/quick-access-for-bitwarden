import Foundation
import QuickAccessTestSupport
import XCTest

@testable import QuickAccessCore

/// Plays the Bitwarden desktop app's main and renderer processes in the Bitwarden SDK's IPC, with
/// a responder checked against snow, so the client is tested through its real wire format.
private final class FakeDesktopApp: DesktopTransport, @unchecked Sendable {
    struct Behavior {
        var biometricsStatusName = "Available"
        /// `nil` plays a cancelled Touch ID prompt.
        var userKeyToHandOver: SymmetricCryptoKey? = Fixtures.userKey
        /// The name of an `RpcError` variant to answer with, such as `NoHandlerFound`.
        var answersWithError: String?
        /// Makes the error a variant that carries this message, which serde writes as an object.
        var errorMessage: String?
        var ignoresHandshake = false
        var unlockAnswerDelay = Duration.zero
        var ignoresUnlockRequest = false
        var answersWithAnotherRequestId = false
        var invalidatesSessionInsteadOfReplying = false
        var closesConnectionInsteadOfReplying = false
    }

    struct ReceivedRequest: Equatable {
        let requestType: String
        let userId: String
        let requestId: String
        let responseTopic: String
    }

    struct SentMessage: Equatable {
        let destination: String
        let topic: String?
    }

    let receivedPayloads: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let behavior: Behavior
    private let lock = NSLock()
    private var requests = [ReceivedRequest]()
    private var messages = [SentMessage]()
    private var transportCipher: NoiseTransportCipher?
    private var closed = false

    var receivedRequests: [ReceivedRequest] {
        lock.withLock { requests }
    }

    var receivedMessages: [SentMessage] {
        lock.withLock { messages }
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    init(behavior: Behavior = Behavior()) {
        self.behavior = behavior
        (receivedPayloads, continuation) = AsyncStream.makeStream(of: Data.self)
        // What `desktop_proxy` reports once it has reached the desktop app.
        emit(["command": "connected"])
    }

    func close() {
        lock.withLock { closed = true }
        continuation.finish()
    }

    func send(payload: Data) throws {
        let outerMessage = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
        XCTAssertEqual(outerMessage["type"] as? String, "bitwarden-ipc-message")
        let message = outerMessage["message"] as! [String: Any]
        let topic = message["topic"] as? String
        lock.withLock {
            messages.append(SentMessage(destination: message["destination"] as! String, topic: topic))
        }
        let frame = try NoiseFrame(decoding: Data((message["payload"] as! [Int]).map { UInt8($0) }))

        switch frame {
        case .handshakeStart where behavior.ignoresHandshake:
            break
        case .handshakeStart(let startMessage):
            let (finishMessage, responderCipher) = try NoiseNnResponder.respond(to: startMessage)
            lock.withLock { transportCipher = responderCipher }
            // Another endpoint's traffic passes through the same connection.
            emitForwarded(.cryptoInvalidated, topic: nil, originalSource: ["BrowserBackground": ["id": ["Id": 7]]])
            emitForwarded(.handshakeFinish(noiseMessage: finishMessage), topic: nil)
        case .transport(let ciphertext, let nonce):
            try answer(try lock.withLock { try transportCipher!.open(ciphertext, nonce: nonce) })
        case .handshakeFinish, .cryptoInvalidated:
            XCTFail("the client sent \(frame)")
        }
    }

    private func answer(_ requestJson: Data) throws {
        let request = try JSONSerialization.jsonObject(with: requestJson) as! [String: Any]
        let receivedRequest = ReceivedRequest(
            requestType: request["request_type"] as! String,
            userId: (request["request"] as! [String: Any])["user_id"] as! String,
            requestId: request["request_id"] as! String,
            responseTopic: request["response_topic"] as! String
        )
        lock.withLock { requests.append(receivedRequest) }

        guard !behavior.closesConnectionInsteadOfReplying else {
            close()
            return
        }
        guard !behavior.invalidatesSessionInsteadOfReplying else {
            emitForwarded(.cryptoInvalidated, topic: nil)
            return
        }
        let isUnlockRequest = receivedRequest.requestType == "UnlockBiometrics"
        guard !(isUnlockRequest && behavior.ignoresUnlockRequest) else {
            return
        }

        let result: Any =
            if let errorName = behavior.answersWithError {
                ["Err": behavior.errorMessage.map { [errorName: $0] as Any } ?? errorName]
            } else {
                switch receivedRequest.requestType {
                case "GetBiometricsStatus":
                    ["Ok": behavior.biometricsStatusName]
                case "UnlockBiometrics":
                    // serde writes a missing key as null.
                    [
                        "Ok": [
                            "user_key": behavior.userKeyToHandOver.map { $0.encodedKey.base64EncodedString() as Any }
                                ?? NSNull()
                        ]
                    ]
                default:
                    fatalError("the fake desktop app does not know the request \(receivedRequest.requestType)")
                }
            }
        let response: [String: Any] = [
            "result": result,
            "request_id": behavior.answersWithAnotherRequestId
                ? UUID().uuidString.lowercased() : receivedRequest.requestId,
            "request_type": receivedRequest.requestType,
        ]

        let responseJson = try JSONSerialization.data(withJSONObject: response)
        guard isUnlockRequest, behavior.unlockAnswerDelay > .zero else {
            try emitAnswer(responseJson, topic: receivedRequest.responseTopic)
            return
        }
        // Like a person who takes a while to touch the sensor.
        Task {
            try? await Task.sleep(for: behavior.unlockAnswerDelay)
            do {
                try emitAnswer(responseJson, topic: receivedRequest.responseTopic)
            } catch {
                XCTFail("the fake desktop app could not answer: \(error)")
            }
        }
    }

    private func emitAnswer(_ responseJson: Data, topic: String) throws {
        // An answer to someone else's request comes first; it also uses up a nonce.
        try emitEncrypted(Data("{}".utf8), topic: "RpcResponseMessage:\(UUID().uuidString.lowercased())")
        try emitEncrypted(responseJson, topic: topic)
    }

    private func emitEncrypted(_ plaintext: Data, topic: String) throws {
        let (ciphertext, nonce) = try lock.withLock { try transportCipher!.seal(plaintext) }
        emitForwarded(.transport(ciphertext: ciphertext, nonce: nonce), topic: topic)
    }

    /// How the desktop app's main process relays what another endpoint sent to this client.
    private func emitForwarded(_ frame: NoiseFrame, topic: String?, originalSource: Any = "DesktopRenderer") {
        var message: [String: Any] = [
            "destination": ["Cli": ["id": ["Id": 4]]],
            "payload": [UInt8](frame.encoded()).map(Int.init),
        ]
        message["topic"] = topic
        emit(["type": "forwarded-bitwarden-ipc-message", "message": message, "originalSource": originalSource])
    }

    private func emit(_ message: [String: Any]) {
        continuation.yield(try! JSONSerialization.data(withJSONObject: message))
    }
}

final class DesktopBiometricsClientTests: XCTestCase {
    static let userId = "11111111-2222-3333-4444-555555555555"

    private func makeClient(
        _ desktopApp: FakeDesktopApp,
        statusTimeLimit: Duration = .seconds(5),
        touchIdTimeLimit: Duration = .seconds(60)
    ) -> DesktopBiometricsClient {
        DesktopBiometricsClient(
            transport: desktopApp,
            statusTimeLimit: statusTimeLimit,
            touchIdTimeLimit: touchIdTimeLimit
        )
    }

    private func assertThrows(
        _ expectedError: DesktopIpcError,
        from request: () async throws -> some Any,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await request()
            XCTFail("expected \(expectedError)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DesktopIpcError, expectedError, file: file, line: line)
        }
    }

    func test_requestUnlock__returnsUserKeyAfterDesktopApproves() async throws {
        let desktopApp = FakeDesktopApp()

        let outcome = try await makeClient(desktopApp).requestUnlock(userId: Self.userId)

        XCTAssertEqual(outcome, .unlocked(Fixtures.userKey))
        XCTAssertEqual(desktopApp.receivedRequests.map(\.requestType), ["GetBiometricsStatus", "UnlockBiometrics"])
        XCTAssertEqual(desktopApp.receivedRequests.map(\.userId), [Self.userId, Self.userId])
        XCTAssertTrue(desktopApp.isClosed)
    }

    func test_requestUnlock__returnsDeniedWhenTouchIdIsCancelled() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(userKeyToHandOver: nil))

        let outcome = try await makeClient(desktopApp).requestUnlock(userId: Self.userId)

        XCTAssertEqual(outcome, .denied)
    }

    func test_requestUnlock__doesNotPromptWhenDesktopNeedsMasterPasswordFirst() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(biometricsStatusName: "UnlockNeeded"))

        let outcome = try await makeClient(desktopApp).requestUnlock(userId: Self.userId)

        XCTAssertEqual(outcome, .unavailable(.unlockNeeded))
        XCTAssertEqual(desktopApp.receivedRequests.map(\.requestType), ["GetBiometricsStatus"])
    }

    func test_requestUnlock__addressesTheRendererAndNamesAResponseTopicPerRequest() async throws {
        let desktopApp = FakeDesktopApp()

        _ = try await makeClient(desktopApp).requestUnlock(userId: Self.userId)

        XCTAssertEqual(
            desktopApp.receivedMessages,
            [
                .init(destination: "DesktopRenderer", topic: nil),
                .init(destination: "DesktopRenderer", topic: "RpcRequestMessage"),
                .init(destination: "DesktopRenderer", topic: "RpcRequestMessage"),
            ]
        )
        let requests = desktopApp.receivedRequests
        XCTAssertEqual(requests.map(\.responseTopic), requests.map { "RpcResponseMessage:\($0.requestId)" })
        XCTAssertNotEqual(requests[0].requestId, requests[1].requestId)
    }

    func test_requestStatus__returnsStatusReportedByDesktop() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(biometricsStatusName: "NotEnabled"))

        let status = try await makeClient(desktopApp).requestStatus(userId: Self.userId)

        XCTAssertEqual(status, .notEnabled)
    }

    func test_requestStatus__throwsMalformedReplyForAnUnknownStatus() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(biometricsStatusName: "SomethingNew"))

        await assertThrows(.malformedReply) { try await makeClient(desktopApp).requestStatus(userId: Self.userId) }
    }

    func test_requestStatus__throwsTheNameOfTheErrorTheDesktopReports() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(answersWithError: "NoHandlerFound"))

        await assertThrows(.requestFailed(errorName: "NoHandlerFound")) {
            try await makeClient(desktopApp).requestStatus(userId: Self.userId)
        }
    }

    func test_requestUnlock__givesTheHandshakeOnlyTheStatusTimeLimit() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(ignoresHandshake: true))
        let client = makeClient(desktopApp, statusTimeLimit: .milliseconds(200), touchIdTimeLimit: .seconds(60))
        let startInstant = ContinuousClock.now

        await assertThrows(.noReply) { try await client.requestUnlock(userId: Self.userId) }

        XCTAssertLessThan(ContinuousClock.now - startInstant, .seconds(10))
        XCTAssertTrue(desktopApp.isClosed)
    }

    func test_requestUnlock__waitsForTouchIdLongerThanTheStatusTimeLimit() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(unlockAnswerDelay: .milliseconds(600)))
        let client = makeClient(desktopApp, statusTimeLimit: .milliseconds(200), touchIdTimeLimit: .seconds(60))

        let outcome = try await client.requestUnlock(userId: Self.userId)

        XCTAssertEqual(outcome, .unlocked(Fixtures.userKey))
    }

    func test_requestUnlock__throwsNoReplyWhenTouchIdIsNotAnsweredInTime() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(ignoresUnlockRequest: true))
        let client = makeClient(desktopApp, statusTimeLimit: .seconds(5), touchIdTimeLimit: .milliseconds(200))

        await assertThrows(.noReply) { try await client.requestUnlock(userId: Self.userId) }

        XCTAssertEqual(desktopApp.receivedRequests.map(\.requestType), ["GetBiometricsStatus", "UnlockBiometrics"])
        XCTAssertTrue(desktopApp.isClosed)
    }

    func test_requestStatus__throwsNoReplyWhenTheHandshakeIsNotAnswered() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(ignoresHandshake: true))
        let client = makeClient(desktopApp, statusTimeLimit: .milliseconds(200))

        await assertThrows(.noReply) { try await client.requestStatus(userId: Self.userId) }
        XCTAssertTrue(desktopApp.isClosed)
    }

    func test_requestStatus__throwsTheNameOfAnErrorThatCarriesAMessage() async throws {
        let desktopApp = FakeDesktopApp(
            behavior: .init(answersWithError: "RequestDeserialization", errorMessage: "invalid user id"))

        await assertThrows(.requestFailed(errorName: "RequestDeserialization")) {
            try await makeClient(desktopApp).requestStatus(userId: Self.userId)
        }
    }

    func test_requestStatus__throwsMalformedReplyForAnAnswerToAnotherRequest() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(answersWithAnotherRequestId: true))

        await assertThrows(.malformedReply) { try await makeClient(desktopApp).requestStatus(userId: Self.userId) }
    }

    func test_requestStatus__throwsWhenTheDesktopDropsTheSession() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(invalidatesSessionInsteadOfReplying: true))

        await assertThrows(.secureChannelRejected) {
            try await makeClient(desktopApp).requestStatus(userId: Self.userId)
        }
        XCTAssertTrue(desktopApp.isClosed)
    }

    func test_requestStatus__throwsNoReplyWhenDesktopClosesTheConnection() async throws {
        let desktopApp = FakeDesktopApp(behavior: .init(closesConnectionInsteadOfReplying: true))

        await assertThrows(.noReply) { try await makeClient(desktopApp).requestStatus(userId: Self.userId) }
    }
}

final class NativeMessagingFrameTests: XCTestCase {
    func test_encode__prefixesPayloadWithItsLength() throws {
        let frame = try NativeMessagingFrame.encode(payload: Data("{}".utf8))

        // Both Mac architectures are little endian, which is the native order the proxy expects.
        XCTAssertEqual([UInt8](frame), [2, 0, 0, 0, 0x7B, 0x7D])
    }

    func test_splitPayloads__returnsCompletePayloadsAndKeepsTheUnfinishedRest() throws {
        let firstFrame = try NativeMessagingFrame.encode(payload: Data("first".utf8))
        let secondFrame = try NativeMessagingFrame.encode(payload: Data("second".utf8))
        let receivedBytes = firstFrame + secondFrame + secondFrame.prefix(7)

        let (payloads, remainder) = try NativeMessagingFrame.splitPayloads(from: receivedBytes)

        XCTAssertEqual(payloads.map { String(decoding: $0, as: UTF8.self) }, ["first", "second"])
        XCTAssertEqual(remainder, Data(secondFrame.prefix(7)))
    }

    func test_splitPayloads__throwsWhenLengthExceedsWhatTheProxySends() throws {
        let oversizedFrame = Data([0xFF, 0xFF, 0xFF, 0x7F]) + Data("x".utf8)

        XCTAssertThrowsError(try NativeMessagingFrame.splitPayloads(from: oversizedFrame))
    }
}
