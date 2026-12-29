# Change Log

All notable changes to this project will be documented in this file.

## Current Version

### 1.2.0

- Add `ISigner`, a protocol the app implements so that the kit never receives a seed or private key: `var publicKey: Data` (the raw 32-byte Ed25519 key) and `func sign(message: Data) async throws -> Data`. `message` is the 32 bytes NEAR signs, SHA-256 of the Borsh-encoded transaction or of the NEP-413 payload; the result is the 64-byte Ed25519 signature.
- `Kit.sendNear`, `sendFt`, `sendTransaction`, `signTransaction(receiverId:actions:signer:)`, `signTransaction(_:signer:)` and `signMessage` have overloads taking `any ISigner`. `signTransaction(_:signer:)` with an `ISigner` is `async`.
- The kit verifies every signature against the signer's public key and the bytes it asked to sign before it broadcasts or returns anything, and throws the new `Kit.SignError` (`invalidPublicKey`, `invalidSignatureLength`, `invalidSignature`) otherwise. An error thrown by the signer, `CancellationError` included, is rethrown unchanged. A caller cancelled while the signer worked gets `CancellationError` even if the signer returned a signature.
- Add `Signer.address(publicKey:)`, the implicit account id of a raw public key.
- Deprecate `Signer.instance(seed:)`, `Signer.instance(secretKey:)`, `Signer.instance(privateKey:)` and the `Kit` methods taking a `Signer`. They keep working and go through the same code as the `ISigner` overloads.
- HsCryptoKit and HdWalletKit are no longer pinned to exactly 1.3.2: the kit now requires 1.4.0 or any later 1.x.
