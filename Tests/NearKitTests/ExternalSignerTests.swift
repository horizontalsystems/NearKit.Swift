import BigInt
import CryptoKit
@testable import NearKit
import XCTest

/// Signing through an injected `ISigner`: the signer gets exactly the hash NEAR signs, the kit
/// checks what comes back before anything is submitted, and the seed-based `Signer` takes the same
/// path. CryptoKit Ed25519 signatures are randomized, so the two paths are compared by the bytes
/// they sign and by verification, not signature byte for signature byte.
final class ExternalSignerTests: XCTestCase {
    private struct SignerFailure: Error, Equatable {}

    /// An `ISigner` whose answer the test chooses; records what it was asked to sign.
    private final class TestSigner: ISigner, @unchecked Sendable {
        let publicKey: Data
        private let handler: (Data) async throws -> Data
        private let lock = NSLock()
        private var _messages = [Data]()

        init(publicKey: Data, handler: @escaping (Data) async throws -> Data) {
            self.publicKey = publicKey
            self.handler = handler
        }

        var messages: [Data] {
            lock.withLock { _messages }
        }

        func sign(message: Data) async throws -> Data {
            lock.withLock { _messages.append(message) }
            return try await handler(message)
        }
    }

    private var near: FakeNear!
    private var sender: TransactionSender!
    private var kit: Kit!
    private var reported: [String]!
    private var key: Curve25519.Signing.PrivateKey!
    private var otherKey: Curve25519.Signing.PrivateKey!
    private var legacySigner: Signer!
    private var accountId: String!

    private let included = StubRpcTransport.Answer.result(["final_execution_status": "INCLUDED"])
    private let transfer: [Action] = [.transfer(deposit: 10)]

    override func setUpWithError() throws {
        near = try FakeNear()
        reported = []
        key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        otherKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 8, count: 32))
        legacySigner = try Signer(privateKey: key.rawRepresentation)
        accountId = legacySigner.publicKey.implicitAccountId
        sender = TransactionSender(accountId: accountId, rpcApiProvider: near.rpcApiProvider, mainStorage: near.mainStorage, transactionStorage: near.transactionStorage) { [unowned self] transaction in
            reported.append(transaction.hash)
        }
        kit = try near.kit(accountId: accountId)
    }

    override func tearDown() {
        near.assertNoUnexpectedRequests()
        super.tearDown()
    }

    private func honestSigner() throws -> TestSigner {
        let key = try XCTUnwrap(key)
        return TestSigner(publicKey: key.publicKey.rawRepresentation) { try key.signature(for: $0) }
    }

    private func signer(_ handler: @escaping (Data) async throws -> Data) -> TestSigner {
        TestSigner(publicKey: key.publicKey.rawRepresentation, handler: handler)
    }

    private func verifies(_ signature: Data, _ message: Data) -> Bool {
        key.publicKey.isValidSignature(signature, for: message)
    }

    private func sentTransactions() throws -> [SignedTransaction] {
        try near.rpc.calls("send_tx").map {
            try SignedTransaction.decode(XCTUnwrap(Data(base64Encoded: XCTUnwrap($0.params["signed_tx_base64"] as? String))))
        }
    }

    private func assertThrows(_ check: (Error) -> Bool, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> some Any) async {
        do {
            _ = try await body()
            XCTFail("no error", file: file, line: line)
        } catch {
            XCTAssertTrue(check(error), "unexpected \(error)", file: file, line: line)
        }
    }

    private func assertNothingSent(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(near.rpc.calls("send_tx").isEmpty, file: file, line: line)
        XCTAssertEqual(reported, [], file: file, line: line)
        XCTAssertEqual(try near.transactionStorage.pendingTransactions().count, 0, file: file, line: line)
    }

    private func transaction(publicKey: PublicKey? = nil, signerId: String? = nil) throws -> NearTransaction {
        try NearTransaction(signerId: signerId ?? accountId, publicKey: publicKey ?? legacySigner.publicKey, nonce: 9, receiverId: "bob.near", blockHash: Data(repeating: 3, count: 32), actions: transfer)
    }

    // MARK: - Sending

    func testSignerGetsTheTransactionHashAndItsSignatureIsBroadcast() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey(nonce: 41)))
        near.rpc.answer("send_tx", included)
        let signer = try honestSigner()

        let transaction = try await sender.send(signer: signer, receiverId: "bob.near", actions: transfer)

        let sent = try XCTUnwrap(sentTransactions().first)
        XCTAssertEqual(signer.messages, [sent.transaction.hash()])
        XCTAssertEqual(signer.messages.first, Hashes.sha256(sent.transaction.encode()))
        XCTAssertEqual(sent.transaction.publicKey.data, signer.publicKey)
        XCTAssertEqual(sent.transaction.signerId, accountId)
        XCTAssertEqual(sent.transaction.nonce, 42)
        XCTAssertTrue(verifies(sent.signature, sent.transaction.hash()))
        XCTAssertEqual(transaction.hash, sent.hash)
        XCTAssertEqual(near.rpc.calls("query.view_access_key").first?.params["public_key"] as? String, legacySigner.publicKey.description)
    }

    func testSeedSignerAndExternalSignerSendTheSameTransaction() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey(nonce: 41)), .result(FakeNear.accessKey(nonce: 41)))
        near.rpc.answer("send_tx", included, included)
        let actions = try FtActions.transfer(receiverId: "bob.near", amount: 5, memo: "hi", storageDeposit: BigUInt("1250000000000000000000"))

        _ = try await sender.send(signer: legacySigner.keySigner, receiverId: "usdt.tether-token.near", actions: actions)
        _ = try await sender.send(signer: honestSigner(), receiverId: "usdt.tether-token.near", actions: actions)

        let sent = try sentTransactions()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].transaction.encode(), sent[1].transaction.encode())
        XCTAssertEqual(sent[0].hash, sent[1].hash)
        // identical apart from the randomized signature: transaction ‖ key type ‖ signature
        XCTAssertEqual(sent[0].encode().dropLast(64), sent[1].encode().dropLast(64))
        XCTAssertTrue(verifies(sent[0].signature, sent[0].transaction.hash()))
        XCTAssertTrue(verifies(sent[1].signature, sent[1].transaction.hash()))
    }

    func testSignatureOfAnotherKeyIsNotBroadcast() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()))
        let otherKey = try XCTUnwrap(otherKey)

        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignature }) {
            try await sender.send(signer: signer { try otherKey.signature(for: $0) }, receiverId: "bob.near", actions: transfer)
        }
        try assertNothingSent()
    }

    func testSignatureOverOtherBytesIsNotBroadcast() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()))
        let key = try XCTUnwrap(key)

        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignature }) {
            // signs the hash of the hash: a signer that hashes once more
            try await sender.send(signer: signer { try key.signature(for: Hashes.sha256($0)) }, receiverId: "bob.near", actions: transfer)
        }
        try assertNothingSent()
    }

    func testSignatureOfWrongLengthIsNotBroadcast() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))
        let key = try XCTUnwrap(key)

        for extra in [Data(), Data([0])] {
            await assertThrows({ ($0 as? Kit.SignError) == .invalidSignatureLength }) {
                try await sender.send(signer: signer { try extra.isEmpty ? key.signature(for: $0).dropLast() : key.signature(for: $0) + extra }, receiverId: "bob.near", actions: transfer)
            }
        }
        try assertNothingSent()
    }

    func testSignerErrorIsRethrownUnchangedAndNothingIsBroadcast() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))

        await assertThrows({ ($0 as? SignerFailure) == SignerFailure() }) {
            try await sender.send(signer: signer { _ in throw SignerFailure() }, receiverId: "bob.near", actions: transfer)
        }
        await assertThrows({ $0 is CancellationError }) {
            try await sender.send(signer: signer { _ in throw CancellationError() }, receiverId: "bob.near", actions: transfer)
        }
        try assertNothingSent()
    }

    func testPublicKeyOfWrongSizeIsRefusedBeforeAnyRequest() async throws {
        let key = try XCTUnwrap(key)
        let signer = TestSigner(publicKey: key.publicKey.rawRepresentation.dropLast()) { try key.signature(for: $0) }

        await assertThrows({ ($0 as? Kit.SignError) == .invalidPublicKey }) {
            try await sender.send(signer: signer, receiverId: "bob.near", actions: transfer)
        }
        XCTAssertEqual(signer.messages, [])
        XCTAssertTrue(near.rpc.calls.isEmpty)
    }

    /// Cancelled while the signer worked: its valid signature is dropped, for a send, a signed
    /// transaction and a signed message alike.
    func testCancellationDuringSigningWinsOverAValidSignature() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))
        let key = try XCTUnwrap(key)
        let payload = try MessagePayload(message: "hi", nonce: Data(repeating: 1, count: 32), recipient: "app.near")
        let transaction = try transaction()
        let cancelling = signer {
            withUnsafeCurrentTask { $0?.cancel() }
            return try key.signature(for: $0)
        }

        await assertThrows({ $0 is CancellationError }) {
            try await sender.send(signer: cancelling, receiverId: "bob.near", actions: transfer)
        }
        let kit = try XCTUnwrap(kit)
        let signings: [@Sendable () async throws -> Void] = [
            { _ = try await kit.signTransaction(transaction, signer: cancelling) },
            { _ = try await kit.signMessage(payload, signer: cancelling) },
        ]
        for sign in signings {
            let task = Task { try await sign() }
            await assertThrows({ $0 is CancellationError }) {
                try await task.value
            }
        }
        // the signer was asked each time: the cancellation came after its answer
        XCTAssertEqual(Array(cancelling.messages.dropFirst()), [transaction.hash(), try payload.hash()])
        XCTAssertEqual(cancelling.messages.count, 3)
        try assertNothingSent()
    }

    /// The failed send must not hold the queue: the next one goes through.
    func testSendAfterRefusedSignatureStillWorks() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))
        near.rpc.answer("send_tx", included)

        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignatureLength }) {
            try await sender.send(signer: signer { _ in Data() }, receiverId: "bob.near", actions: transfer)
        }
        _ = try await sender.send(signer: honestSigner(), receiverId: "bob.near", actions: transfer)

        XCTAssertEqual(try sentTransactions().count, 1)
    }

    // MARK: - Signing without sending

    func testSignTransactionWithFreshNonce() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey(nonce: 5)), .result(FakeNear.accessKey(nonce: 5)))
        let signer = try honestSigner()

        let signed = try await kit.signTransaction(receiverId: "bob.near", actions: transfer, signer: signer)
        let legacy = try await kit.signTransaction(receiverId: "bob.near", actions: transfer, signer: legacySigner)

        XCTAssertEqual(signer.messages, [signed.transaction.hash()])
        XCTAssertTrue(verifies(signed.signature, signed.transaction.hash()))
        XCTAssertEqual(signed.transaction, legacy.transaction)
        XCTAssertTrue(verifies(legacy.signature, legacy.transaction.hash()))
    }

    func testSignGivenTransaction() async throws {
        let transaction = try transaction()
        let signer = try honestSigner()

        let signed = try await kit.signTransaction(transaction, signer: signer)
        let legacy = try kit.signTransaction(transaction, signer: legacySigner)

        XCTAssertEqual(signer.messages, [transaction.hash()])
        XCTAssertEqual(signed.transaction, transaction)
        XCTAssertTrue(verifies(signed.signature, transaction.hash()))
        XCTAssertEqual(signed.encode().dropLast(64), legacy.encode().dropLast(64))
        XCTAssertTrue(verifies(legacy.signature, transaction.hash()))
    }

    func testSignGivenTransactionRefusesForeignSignature() async throws {
        let transaction = try transaction()
        let otherKey = try XCTUnwrap(otherKey)

        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignature }) {
            try await kit.signTransaction(transaction, signer: signer { try otherKey.signature(for: $0) })
        }
        await assertThrows({ ($0 as? SignerFailure) == SignerFailure() }) {
            try await kit.signTransaction(transaction, signer: signer { _ in throw SignerFailure() })
        }
    }

    /// A transaction of another key or account never reaches the signer.
    func testSignGivenTransactionOfAnotherKeyOrAccountIsNotSigned() async throws {
        let signer = try honestSigner()
        let otherPublicKey = try PublicKey(data: otherKey.publicKey.rawRepresentation)

        await assertThrows({ ($0 as? SendError) == .signerMismatch }) {
            try await kit.signTransaction(transaction(publicKey: otherPublicKey), signer: signer)
        }
        await assertThrows({ ($0 as? SendError) == .signerMismatch }) {
            try await kit.signTransaction(transaction(signerId: "mallory.near"), signer: signer)
        }
        XCTAssertEqual(signer.messages, [])
    }

    // MARK: - NEP-413 messages

    func testSignMessageHandsOverThePayloadHash() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))
        let payload = try MessagePayload(message: "hi", nonce: Data(repeating: 1, count: 32), recipient: "app.near", callbackUrl: "https://app.near/cb")
        let signer = try honestSigner()

        let signed = try await kit.signMessage(payload, signer: signer)
        let legacy = try await kit.signMessage(payload, signer: legacySigner)

        XCTAssertEqual(signer.messages, [try payload.hash()])
        XCTAssertEqual(signed.accountId, accountId)
        XCTAssertEqual(signed.publicKey, legacySigner.publicKey)
        XCTAssertTrue(verifies(signed.signature, try payload.hash()))
        XCTAssertEqual(legacy.accountId, signed.accountId)
        XCTAssertEqual(legacy.publicKey, signed.publicKey)
        XCTAssertTrue(verifies(legacy.signature, try payload.hash()))
    }

    func testSignMessageRefusesBadSignatureAndPassesSignerError() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey()), .result(FakeNear.accessKey()), .result(FakeNear.accessKey()))
        let payload = try MessagePayload(message: "hi", nonce: Data(repeating: 1, count: 32), recipient: "app.near")
        let transaction = try transaction()
        let key = try XCTUnwrap(key), otherKey = try XCTUnwrap(otherKey)

        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignature }) {
            try await kit.signMessage(payload, signer: signer { try otherKey.signature(for: $0) })
        }
        // a valid signature of this key, but over a transaction instead of the message
        await assertThrows({ ($0 as? Kit.SignError) == .invalidSignature }) {
            try await kit.signMessage(payload, signer: signer { _ in try key.signature(for: transaction.hash()) })
        }
        await assertThrows({ $0 is CancellationError }) {
            try await kit.signMessage(payload, signer: signer { _ in throw CancellationError() })
        }
    }

    func testSignMessageNeedsFullAccessBeforeAskingTheSigner() async throws {
        near.rpc.answer("query.view_access_key", .result(FakeNear.accessKey(fullAccess: false)))
        let payload = try MessagePayload(message: "hi", nonce: Data(repeating: 1, count: 32), recipient: "app.near")
        let signer = try honestSigner()

        await assertThrows({ ($0 as? SendError) == .notFullAccessKey }) {
            try await kit.signMessage(payload, signer: signer)
        }
        XCTAssertEqual(signer.messages, [])
    }

    // MARK: - Account id

    func testAddressFromPublicKey() throws {
        let vectors = try Fixtures.json("near-js-vectors")
        for v in try Fixtures.objects(vectors, "keys") {
            let publicKey = try PublicKey(string: v.text("publicKey"))
            XCTAssertEqual(try Signer.address(publicKey: publicKey.data), try v.text("implicitAccount"))
        }
        XCTAssertEqual(try Signer.address(publicKey: honestSigner().publicKey), accountId)

        XCTAssertThrowsError(try Signer.address(publicKey: Data(count: 31))) { error in
            XCTAssertEqual(error as? Kit.SignError, .invalidPublicKey)
        }
    }
}
