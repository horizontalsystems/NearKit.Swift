# NearKit.Swift

NEAR Protocol kit for iOS, in the style of the other Horizontal Systems `*Kit.Swift` libraries.
Parity target: [`near-android-kit`](https://github.com/horizontalsystems/near-android-kit).

Status: complete locally and untagged. It waits for the HsToolKit release with request timeouts (`NetworkManager(timeout:)`); until then `Package.swift` points at a local HsToolKit checkout. Design of record: Unstoppable Wallet iOS spec `docs/specs/2026-10-06-near-ios-kit-design.md`.

Test fixtures in `Tests/NearKitTests/Fixtures/`: signing and encoding vectors from [near-seed-phrase](https://github.com/near/near-seed-phrase) and [near-api-js](https://github.com/near/near-api-js) (`@near-js/transactions`, `@near-js/signers`), real mainnet and testnet responses shared with the Android kit, and a mainnet `EXPERIMENTAL_protocol_config` answer.

## Scope

- Keys: Ed25519 at SLIP-10 `m/44'/397'/0'` from a BIP39 seed, the derivation near-seed-phrase (MyNearWallet, near-cli) uses; `ed25519:…` secret keys import too. Implicit (64 hex), ETH-implicit (`0x…`) and named (`alice.near`) accounts.
- Sync: latest block and gas price, `view_account` and NEP-141 balances over JSON-RPC with endpoint failover; history and the account's tokens from the [FastNEAR](https://docs.fastnear.com) indexer. An optional FastNEAR API key is sent to FastNEAR hosts only.
- Balance: `availableBalance` is the balance minus storage staking (none up to 770 bytes, NEP-448).
- Sending: Borsh-encoded transactions signed with Ed25519, submitted with `send_tx` and tracked from pending to final. Token transfers include the receiver's NEP-145 storage deposit when it is not registered yet. NEP-413 message signing.
- Fees: from the runtime config. `fee` is what a send finally costs; `requiredBalance` is what the account must hold up front, gas bought at no less than `min_gas_purchase_price`, plus the 0.007 NEAR charge when a transfer creates an implicit account.
- Storage: GRDB, one database per wallet id and account. State published with Combine.

## Usage

```swift
let signer: any ISigner = …   // holds the key, see "Signing" below
let kit = try Kit.instance(
    accountId: try Signer.address(publicKey: signer.publicKey),
    network: .mainNet,
    rpcUrls: Network.mainNet.rpcUrls,
    walletId: "wallet-1"
)
kit.watchTokens(contractIds: ["usdt.tether-token.near"])
kit.start()

kit.availableBalancePublisher.sink { yocto in /* spendable NEAR */ }
kit.ftBalancesPublisher.sink { balances in /* contractId, balance in the token's smallest unit */ }
kit.transactionsPublisher(token: Kit.tokenNative).sink { changed in /* new or updated records */ }

let estimate = try await kit.estimateNearTransfer(receiverId: to)   // fee, requiredBalance
let max = try await kit.maxSendableNear(receiverId: to)
let tx = try await kit.sendNear(receiverId: to, amount: NearAmount.toYocto(near: 1.5)!, signer: signer)

let ftEstimate = try await kit.estimateFtTransfer(contractId: "usdt.tether-token.near", receiverId: to, amount: 1_000_000)
// show ftEstimate.storageDeposit to the user, then pass the confirmed estimate
let ftTx = try await kit.sendFt(contractId: "usdt.tether-token.near", receiverId: to, amount: 1_000_000, estimate: ftEstimate, signer: signer)
```

A watch-only wallet opens the kit with any account id and no signer.

Picking the account a restored phrase opens (the implicit one is always first):

```swift
let publicKey = try Signer.publicKey(seed: seed)
let accounts = try await Kit.findAccounts(publicKey: publicKey, network: .mainNet)
for accountId in accounts {
    let state = try await Kit.accountState(accountId: accountId, network: .mainNet)   // available, hasContract
    let keys = try await Kit.accessKeys(accountId: accountId, network: .mainNet)      // other keys on the account
}
let usable = try await Kit.hasFullAccess(accountId: "alice.near", publicKey: publicKey, network: .mainNet)
```

## Signing

The kit never needs a seed or a private key. Everything that signs takes an `ISigner`, which the app implements over wherever the key lives (keychain, hardware key):

```swift
public protocol ISigner: Sendable {
    var publicKey: Data { get }                           // raw 32-byte Ed25519 key
    func sign(message: Data) async throws -> Data         // 64-byte signature R ‖ S
}
```

`message` is always the 32 bytes NEAR signs: SHA-256 of the transaction's Borsh encoding (`NearTransaction.hash()`), or for NEP-413 SHA-256 of the tagged payload (`MessagePayload.hash()`). Sign it with pure Ed25519 as given, without hashing it again. The kit builds and hashes the transaction itself.

```swift
struct KeychainSigner: ISigner {
    let publicKey: Data

    func sign(message: Data) async throws -> Data {
        // read the key, sign, forget the key
        try Data(Curve25519.Signing.PrivateKey(rawRepresentation: readKey()).signature(for: message))
    }
}

let accountId = try Signer.address(publicKey: signer.publicKey)   // the implicit account of the key
let tx = try await kit.sendNear(receiverId: to, amount: amount, signer: signer)
```

`sendNear`, `sendFt`, `sendTransaction`, both `signTransaction` and `signMessage` take `any ISigner`.

The kit does not trust the signer. Before anything is broadcast or returned it checks that `publicKey` is 32 bytes, that the signature is 64 bytes and that it verifies for `publicKey` over the bytes it asked to sign; otherwise it throws `Kit.SignError` (`invalidPublicKey`, `invalidSignatureLength`, `invalidSignature`). An error the signer throws, `CancellationError` included, is rethrown unchanged, and nothing is broadcast or recorded as pending. The same holds when the calling task is cancelled while the signer works, even if the signer still returns a signature. Sends of one kit run one at a time, so a signer that waits for the user holds back the next send until it answers.

`Signer.instance(seed:)`, `instance(secretKey:)`, `instance(privateKey:)` and the `Kit` methods taking a `Signer` still work and take the same path, but are deprecated. `Signer.publicKey(seed:)` and `Signer.address(seed:)` stay for restoring a wallet.

## License

MIT, see [LICENSE](LICENSE).
