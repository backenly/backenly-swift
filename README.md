# Backenly Swift

Official zero-dependency Swift SDK for [Backenly](https://backenly.com) — database, auth, storage, realtime SSE, presence, broadcast, and RPC for iOS, macOS, tvOS, watchOS, and visionOS.

- **Zero external dependencies:** built on `URLSession`, `Codable`, `async/await`, `actor` isolation, and `AsyncStream` over `URLSession.bytes(for:)`.
- **Built-in Keychain persistence:** stores end-user JWTs securely via `KeychainTokenStorage` (`Security` framework) by default.
- **Apple lifecycle presence cleanup:** automatically calls `presence.leave()` on app background/termination (`UIApplication` / `NSApplication`).

## Installation (Swift Package Manager)

Add `backenly-swift` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/backenly/backenly-swift.git", branch: "main"),
]
```

Or in Xcode: **File → Add Package Dependencies… →** `https://github.com/backenly/backenly-swift`.

## Quickstart

```swift
import Backenly

let backend = createClient(
    projectId: "YOUR_PROJECT_ID",
    apiKey: "YOUR_CLIENT_KEY"
)

// Dynamic table access + Codable models
struct Post: Codable, Sendable {
    let id: String
    let title: String
    let published: Bool
}

let posts = try await backend.posts.list(as: Post.self, where: ["published": true])

// Fluent QueryBuilder
let res = try await backend
    .from("posts")
    .select("id, title")
    .eq("published", true)
    .gte("views", 100)
    .order("createdAt", ascending: false)
    .limit(10)
    .execute()
```

## Auth

```swift
let session = try await backend.auth.signIn(email: "ada@example.com", password: "secret")
let me = await backend.auth.getUser()

// Email OTP
try await backend.auth.requestEmailCode(email: "ada@example.com")
let verified = try await backend.auth.verifyEmailCode(email: "ada@example.com", code: "123456")

// Logout
try await backend.auth.logout()
```

## Storage

```swift
let uploaded = try await backend.storage.upload(
    data: Data("hello".utf8),
    filename: "hello.txt",
    bucket: "default"
)
let signed = try await backend.storage.createSignedURL(uploaded.id, expiresIn: 60)
try await backend.storage.delete(uploaded.id)
```

## Realtime, Presence & Broadcast

```swift
Task {
    for await event in backend.realtime.tableStream("messages") {
        if case .dbChange(let change) = event {
            print(change.type, change.data ?? [:])
        }
    }
}

try await backend.presence.join("u1", metadata: ["name": "Ada"])
try await backend.broadcast("typing", payload: ["userId": "u1"])
```

## RPC

```swift
let slot = try await backend.rpc("reserve_slot", args: ["p_slot_id": "slot_1"])
```

## Contributing

Fork this repository, make your change on a branch, and open a pull request against `main`.

## License

[MIT](./LICENSE)
