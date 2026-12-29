import CryptoKit
import Foundation

/// Signs for one Ed25519 key that the implementation holds; the kit never sees the key.
///
/// The kit builds, serializes and hashes everything itself and hands over only the final bytes.
/// It does not trust the answer: a signature that is not 64 bytes, or that does not verify for
/// `publicKey` and the bytes it asked to sign, is refused with `Kit.SignError` before anything is
/// broadcast or returned. An error the signer throws, `CancellationError` included, reaches the
/// caller unchanged, and nothing is broadcast or recorded.
public protocol ISigner: Sendable {
    /// The raw 32-byte Ed25519 public key that is signed for, without the `ed25519:` prefix or
    /// base58. `Signer.address(publicKey:)` gives its implicit account id.
    var publicKey: Data { get }

    /// Signs `message` with pure Ed25519 (RFC 8032), exactly as given: no extra hashing, no prefix.
    ///
    /// `message` is always the 32 bytes NEAR signs:
    /// - for a transaction, SHA-256 of its Borsh encoding (`NearTransaction.hash()`, also the
    ///   transaction hash);
    /// - for a NEP-413 message, SHA-256 of the Borsh encoding of the tagged payload
    ///   (`MessagePayload.hash()`).
    ///
    /// Returns the 64-byte signature `R ‖ S`.
    func sign(message: Data) async throws -> Data
}

public extension Kit {
    /// What an `ISigner` handed to the kit got wrong.
    enum SignError: Error, Equatable {
        /// `publicKey` is not a 32-byte Ed25519 key.
        case invalidPublicKey
        /// The signature is not 64 bytes.
        case invalidSignatureLength
        /// The signature is not one of `publicKey` over the bytes the kit asked to sign.
        case invalidSignature
    }
}

extension Kit.SignError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey: return "Signer public key is not a 32-byte Ed25519 key"
        case .invalidSignatureLength: return "Signature is not 64 bytes"
        case .invalidSignature: return "Signature does not match the signer's public key"
        }
    }
}

/// The one place a signature is asked for and checked, for the seed-based `Signer` and an injected
/// `ISigner` alike.
enum Signing {
    static func publicKey(of signer: any ISigner) throws -> PublicKey {
        let data = signer.publicKey
        guard data.count == PublicKey.size, (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil else {
            throw Kit.SignError.invalidPublicKey
        }
        return try PublicKey(data: data)
    }

    /// Throws unless `signature` is a 64-byte Ed25519 signature of `publicKey` over `message`.
    static func verify(signature: Data, message: Data, publicKey: PublicKey) throws {
        guard signature.count == SignedTransaction.signatureSize else {
            throw Kit.SignError.invalidSignatureLength
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey.data) else {
            throw Kit.SignError.invalidPublicKey
        }
        guard key.isValidSignature(signature, for: message) else {
            throw Kit.SignError.invalidSignature
        }
    }

    /// Asks `signer` for a signature over `message` and returns it only if it verifies. A caller
    /// cancelled while the signer worked gets `CancellationError`, even if the signer answered.
    static func signature(of message: Data, signer: any ISigner, publicKey: PublicKey) async throws -> Data {
        let signature = try await signer.sign(message: message)
        try Task.checkCancellation()
        try verify(signature: signature, message: message, publicKey: publicKey)
        return signature
    }

    /// Signs the transaction's hash. The transaction must name the signer's key.
    static func sign(_ transaction: NearTransaction, signer: any ISigner) async throws -> SignedTransaction {
        guard try transaction.publicKey == publicKey(of: signer) else {
            throw SendError.signerMismatch
        }
        let signature = try await signature(of: transaction.hash(), signer: signer, publicKey: transaction.publicKey)
        return try SignedTransaction(transaction: transaction, signature: signature)
    }
}

/// The seed-based `Signer` behind `ISigner`, so both ways of signing run the same code. Internal on
/// purpose: `Signer` itself must not offer to sign caller-chosen bytes.
struct KeySigner: ISigner {
    let signingKey: Curve25519.Signing.PrivateKey

    var publicKey: Data {
        signingKey.publicKey.rawRepresentation
    }

    func signature(for message: Data) throws -> Data {
        do {
            return try Data(signingKey.signature(for: message))
        } catch {
            throw Signer.SignError.signingFailed(underlying: error)
        }
    }

    func sign(message: Data) async throws -> Data {
        try signature(for: message)
    }
}
