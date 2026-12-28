# LicenseSeat Swift SDK

[![Swift 5.10+](https://img.shields.io/badge/Swift-5.10+-F05138.svg?style=flat)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2012+%20|%20iOS%2013+%20|%20tvOS%2013+%20|%20watchOS%208+-blue.svg)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE.txt)
[![CI](https://github.com/licenseseat/licenseseat-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/licenseseat/licenseseat-swift/actions/workflows/ci.yml)
[![Documentation](https://img.shields.io/badge/Docs-DocC-blue.svg)](https://licenseseat.github.io/licenseseat-swift/documentation/licenseseat/)

The official Swift SDK for [LicenseSeat](https://licenseseat.com) — the simple, secure licensing platform for apps, games, and plugins.

## Features

- **License Lifecycle** — Activate, validate, and deactivate licenses with async/await APIs
- **Product-Scoped Operations** — All operations are scoped to your product via `productSlug`
- **Offline Validation** — Ed25519 cryptographic verification for offline use with configurable grace periods
- **Automatic Re-validation** — Background validation with configurable intervals
- **Heartbeat** — Periodic health-check pings with auto-heartbeat alongside auto-validation
- **Device Telemetry** — Auto-collected device and environment metadata for dashboard analytics
- **Entitlement Management** — Fine-grained feature access control with expiration tracking
- **Network Resilience** — Automatic retry with exponential backoff and offline fallback
- **Reactive UI Support** — SwiftUI property wrappers and Combine publishers for reactive updates
- **Security Features** — Clock tamper detection, secure caching, and constant-time comparisons
- **Cross-Platform** — Full support for Apple platforms (macOS, iOS, tvOS, watchOS)

## Table of Contents

- [LicenseSeat Swift SDK](#licenseseat-swift-sdk)
  - [Features](#features)
  - [Table of Contents](#table-of-contents)
  - [Installation](#installation)
    - [Swift Package Manager](#swift-package-manager)
    - [Xcode](#xcode)
  - [Quick Start](#quick-start)
    - [1. Configure the SDK](#1-configure-the-sdk)
    - [2. Activate a License](#2-activate-a-license)
    - [3. Check License Status](#3-check-license-status)
    - [4. Deactivate](#4-deactivate)
  - [SwiftUI Integration](#swiftui-integration)
  - [UIKit / AppKit Integration](#uikit--appkit-integration)
  - [Advanced Usage](#advanced-usage)
    - [Custom Configuration](#custom-configuration)
    - [Manual Validation](#manual-validation)
  - [Configuration Options](#configuration-options)
    - [Environment-Based Configuration](#environment-based-configuration)
  - [Entitlements](#entitlements)
    - [Reactive Entitlement Monitoring](#reactive-entitlement-monitoring)
  - [Offline Validation](#offline-validation)
    - [Offline Fallback Modes](#offline-fallback-modes)
    - [Offline Token Structure](#offline-token-structure)
  - [Heartbeat](#heartbeat)
  - [License-gated Sparkle updates](#license-gated-sparkle-updates)
    - [Point Sparkle at the feed](#point-sparkle-at-the-feed)
    - [Gating the feed on a license](#gating-the-feed-on-a-license)
    - [Advanced: the releases API](#advanced-the-releases-api)
  - [Event System](#event-system)
    - [Available Events](#available-events)
  - [API Response Format](#api-response-format)
    - [Success Responses](#success-responses)
    - [Error Responses](#error-responses)
  - [Telemetry \& Privacy](#telemetry--privacy)
  - [Platform Support](#platform-support)
  - [Example App](#example-app)
  - [Publishing \& Distribution](#publishing--distribution)
    - [For SDK Users](#for-sdk-users)
    - [For SDK Maintainers: Publishing a New Version](#for-sdk-maintainers-publishing-a-new-version)
    - [Version Requirements for Users](#version-requirements-for-users)
    - [CI/CD](#cicd)
  - [API Documentation](#api-documentation)
    - [Generate Documentation Locally](#generate-documentation-locally)
  - [Testing](#testing)
  - [Integration Tests (StressTest)](#integration-tests-stresstest)
  - [Migration to v0.4.2](#migration-to-v042)
  - [License](#license)
  - [Support](#support)

---

## Installation

LicenseSeat requires Swift 5.10 or newer.

### Swift Package Manager

Add LicenseSeat to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/licenseseat/licenseseat-swift.git", from: "0.7.2")
]
```

Then add the dependency to your target:

```swift
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "LicenseSeat", package: "licenseseat-swift")
    ]
)
```

LicenseSeat accepts Swift Crypto `3.15.1..<6.0.0`. SwiftPM can keep a compatible
3.x pin on older toolchains. The [MCP Swift SDK 1.0.0](https://github.com/modelcontextprotocol/swift-sdk/blob/1.0.0/Package.swift)
requires Swift tools 6.2.3 and Swift Crypto `4.0.0..<6.0.0`. When adding MCP to an
app pinned to 3.x, let SwiftPM resolve the app's dependencies again and review
the updated `Package.resolved`.

### Xcode

1. Open your project in Xcode
2. Go to **File → Add Package Dependencies**
3. Enter the repository URL: `https://github.com/licenseseat/licenseseat-swift.git`
4. Select your version requirements and add to your target

---

## Quick Start

### 1. Configure the SDK

Configure the shared store once on the main actor. Use the product's
publishable key and slug. At launch, try to restore the saved activation
before prompting for a key.

```swift
import LicenseSeat

@MainActor
func restoreAtLaunch(publishableKey: String, productSlug: String) async -> Bool {
    let store = LicenseSeatStore.shared
    store.configure(apiKey: publishableKey, productSlug: productSlug)
    guard let sdk = store.seat else { return false }
    let result = await sdk.restoreLicense()
    return result.restored && sdk.currentTrustedLicense != nil
}
```

A failed restore can mean protected storage is unavailable or validation
needs a connection. Check `result.error` and `result.status` before asking
for a new key. Keep the saved activation available for retry.

Offline authorization is enabled by default. A valid cached grant can cover
a network outage while its time limits and the license terms allow. Use
`maxOfflineDays` for an additional age cap or `offlineFallbackEnabled = false`
to require online validation.

### 2. Activate a License

Activate once when the user enters their license key. Keep keys, device
identifiers and raw error responses out of logs.

```swift
@MainActor
func activate(_ licenseKey: String) async -> Bool {
    let store = LicenseSeatStore.shared
    do {
        try await store.activate(licenseKey)
        return store.seat?.currentTrustedLicense != nil
    } catch {
        let failure = LicenseSeatFailure(error)
        print(failure.userMessage)
        if failure.isRetryable { print("Try again later.") }
        return false
    }
}
```

`LicenseSeatFailure` is additive: the SDK still throws its original error
types, so existing `catch let error as APIError` ladders keep working.
`userMessage` is safe to show (it never echoes keys, URLs, or server text);
`isRetryable` and `isTerminal` tell you whether to retry or stop.

### 3. Check License Status

Status can reflect a previous launch. Use `currentTrustedLicense` for
access at the point of use. `isLicenseStateTrusted` can also be true for
a verified denial.

```swift
@MainActor
func statusLabel() -> String {
    let store = LicenseSeatStore.shared
    switch store.status {
    case .active, .offlineValid:
        return store.seat?.currentTrustedLicense == nil ? "Needs verification" : "Verified"
    case .inactive: return "No active license"
    case .invalid: return "License invalid"
    case .pending: return "Waiting for verification"
    case .offlineInvalid: return "Offline verification failed"
    }
}
```

### 4. Deactivate

```swift
@MainActor
func releaseSeat() async throws {
    try await LicenseSeatStore.shared.deactivate()
}
```

If the seat was already released, HTTP 404 with `activation_not_found` completes
deactivation. Older servers may use the generic code `not_found`. The SDK accepts
that code only with the exact message “Activation not found.” An unrelated 404
or a response with conflicting errors leaves the local activation intact.
A delayed response cannot remove a newer activation.

---

## SwiftUI Integration

Use the wrappers to drive the UI and check access again when a feature
runs. This example uses SwiftUI's `task` modifier (iOS 15 or macOS 12).

```swift
import SwiftUI
import LicenseSeat

@main
@MainActor
struct MyApp: App {
    init() {
        LicenseSeatStore.shared.configure(
            apiKey: "YOUR_PUBLISHABLE_KEY",
            productSlug: "my-app"
        )
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
struct ContentView: View {
    @LicenseState private var status
    @EntitlementState("pro") private var hasPro
    @State private var restoring = true

    var body: some View {
        Group {
            if restoring {
                ProgressView("Checking license…")
            } else {
                switch status {
                case .active, .offlineValid:
                    if let license = LicenseSeatStore.shared.seat?.currentTrustedLicense {
                        let pro = hasPro && license.activeEntitlements.contains { $0.key == "pro" }
                        Text(pro ? "Pro" : "Standard")
                    } else {
                        Text("License needs verification.")
                    }
                case .inactive:
                    ActivationView()
                case .invalid:
                    Text("This license is unavailable.")
                case .pending, .offlineInvalid:
                    Text("Check your connection and unlock storage, then retry.")
                }
            }
        }
        .task {
            _ = await LicenseSeatStore.shared.seat?.restoreLicense()
            restoring = false
        }
    }
}

@MainActor
struct ActivationView: View {
    @State private var licenseKey = ""
    @State private var isLoading = false
    @State private var error: String?

    var body: some View {
        Form {
            SecureField("License Key", text: $licenseKey)

            Button("Activate") {
                Task {
                    isLoading = true
                    defer { isLoading = false }
                    do {
                        try await LicenseSeatStore.shared.activate(licenseKey)
                        licenseKey = ""
                    } catch {
                        self.error = LicenseSeatFailure(error).userMessage
                    }
                }
            }
            .disabled(licenseKey.isEmpty || isLoading)

            if let error {
                Text(error).foregroundColor(.red)
            }
        }
    }
}
```

---

## UIKit / AppKit Integration

Use Combine publishers for reactive updates in traditional UI frameworks:

```swift
import LicenseSeat
import Combine

@MainActor
final class LicenseManager: ObservableObject {
    @Published private(set) var isLicensed = false
    @Published private(set) var hasProFeatures = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        let store = LicenseSeatStore.shared
        store.configure(apiKey: "YOUR_PUBLISHABLE_KEY", productSlug: "your-product")

        store.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshUI() }
            .store(in: &cancellables)

        Task { [weak self] in
            _ = await store.seat?.restoreLicense()
            self?.refreshUI()
        }
    }

    private func refreshUI() {
        let store = LicenseSeatStore.shared
        let current = store.seat?.currentTrustedLicense
        isLicensed = current != nil
        hasProFeatures = store.entitlement("pro").active
            && current?.activeEntitlements.contains { $0.key == "pro" } == true
    }

    func activate(_ key: String) async throws {
        try await LicenseSeatStore.shared.activate(key)
    }

    func deactivate() async throws {
        try await LicenseSeatStore.shared.deactivate()
    }
}
```

---

## Advanced Usage

### Custom Configuration

For direct access, create one client and use it throughout your app.
This is an alternative to configuring the shared store. If you already
configured the store, use `LicenseSeatStore.shared.seat`.

```swift
@MainActor
func makeClient(publishableKey: String, appVersion: String) -> LicenseSeat {
    let config = LicenseSeatConfig(
        apiKey: publishableKey,
        productSlug: "your-product",
        storagePrefix: "myapp_",
        autoValidateInterval: 3600,
        maxRetries: 3,
        retryDelay: 1,
        telemetryEnabled: false,
        softwareVersion: appVersion,
        offlineFallbackMode: .networkOnly,
        maxOfflineDays: 7,
        maxClockSkewMs: 300000
    )
    return LicenseSeat(config: config)
}
```

### Manual Validation

Use the saved key for the current activation. A completed request can
still carry a denial. Check `valid` before using the response.

```swift
@MainActor
func validateCurrentLicense(using sdk: LicenseSeat) async throws -> Bool {
    guard let license = sdk.currentLicense() else { return false }
    let result = try await sdk.validate(licenseKey: license.licenseKey)
    return result.valid && sdk.currentTrustedLicense != nil
}
```

### Restoring and Inspecting State

```swift
@MainActor
func restore(using sdk: LicenseSeat) async -> Bool {
    let result = await sdk.restoreLicense()
    let snapshot = sdk.stateSnapshot()
    guard !snapshot.licenseStorageUnavailable else { return false }
    return result.restored && sdk.currentTrustedLicense != nil
}
```

A verified local grant can complete restoration before online validation.
`stateSnapshot()` includes the display status, persisted activation and the
source of the decision (`onlineResponse`, `signedOfflineArtifact`,
`failClosedDenial` or `nil`). For diagnostics use `lastHeartbeatResponse`,
`lastHeartbeatError`, `lastHealthResponse` and `lastHealthError` without
logging their raw contents.

---

## Configuration Options

| Option                      | Type                  | Default                            | Description                              |
| --------------------------- | --------------------- | ---------------------------------- | ---------------------------------------- |
| `apiBaseUrl`                | `String`              | `https://licenseseat.com/api/v1`   | v1 API endpoint                          |
| `apiKey`                    | `String?`             | `nil`                              | Your API key                             |
| `productSlug`               | `String?`             | `nil`                              | Product identifier (required)            |
| `storagePrefix`             | `String`              | `licenseseat_`                     | Prefix for cache keys                    |
| `deviceIdentifier`          | `String?`             | Auto-generated                     | Custom device ID                         |
| `autoValidateInterval`      | `TimeInterval`        | `3600` (1 hour)                    | Launch and periodic online validation interval (`≤ 0` disables both; local signed-cache verification remains enabled) |
| `heartbeatInterval`         | `TimeInterval`        | `300` (5 min)                      | Standalone heartbeat ping interval       |
| `networkRecheckInterval`    | `TimeInterval`        | `30`                               | Offline connectivity check interval      |
| `requestTimeout`            | `TimeInterval`        | `30`                               | Per-request timeout for SDK-owned sessions (resource timeout is 2x; injected sessions keep their own policy) |
| `maxRetries`                | `Int`                 | `3`                                | API retry attempts                       |
| `retryDelay`                | `TimeInterval`        | `1`                                | Base retry delay (exponential backoff)   |
| `offlineFallbackMode`       | `OfflineFallbackMode` | `.networkOnly`                     | Offline fallback strategy                |
| `offlineTokenRefreshInterval` | `TimeInterval`      | `259200` (72 hours)                | Offline artifact refresh interval (machine file first, then legacy token) |
| `refreshOfflineGrantOnRestore` | `Bool`             | `false`                           | Attempt a signed refresh on the first successful online validation of the startup activation |
| `legacyOfflineTokensEnabled` | `Bool`               | `true`                             | Keep the legacy offline token as a fallback when no machine file can be issued or verified (`false` = machine files only, the Rust default) |
| `offlineFallbackEnabled`    | `Bool`                | `true`                             | Whether a cached signed grant may authorize the app while offline |
| `maxOfflineDays`            | `Int`                 | `0`                                | Additional host-side signed-grant age cap; `0` adds no cap (the grant's own expiry governs), enabled values are `1...36,600` |
| `maxClockSkewMs`            | `TimeInterval`        | `300000` (5 min)                   | Clock tamper tolerance                   |
| `telemetryEnabled`          | `Bool`                | `true`                             | Send device telemetry with supported licensing POST requests |
| `softwareVersion`           | `String?`             | `nil`                              | Explicit version for plan checks, independent of telemetry |
| `appVersion`                | `String?`             | `nil`                              | Telemetry app version; `nil` reads `CFBundleShortVersionString` |
| `appBuild`                  | `String?`             | `nil`                              | Telemetry app build; `nil` reads `CFBundleVersion`       |
| `debug`                     | `Bool`                | `false`                            | Enable debug logging                     |

### Environment-Based Configuration

```swift
import Foundation

@MainActor
struct AppConfiguration {
    static func configureLicenseSeat() {
        let apiKey = ProcessInfo.processInfo.environment["LICENSESEAT_API_KEY"] ?? ""
        let productSlug = ProcessInfo.processInfo.environment["LICENSESEAT_PRODUCT_SLUG"] ?? "my-app"

        #if DEBUG
        LicenseSeatStore.shared.configure(
            apiKey: apiKey,
            productSlug: productSlug
        ) { config in
            config.autoValidateInterval = 60 // Frequent validation in debug
        }
        #else
        LicenseSeatStore.shared.configure(
            apiKey: apiKey,
            productSlug: productSlug
        ) { config in
            config.autoValidateInterval = 3600
            config.offlineFallbackMode = .networkOnly
            config.maxOfflineDays = 14
        }
        #endif
    }
}
```

---

## Entitlements

Check the current decision and the entitlement at the point of use.
A saved entitlement alone can describe a previous launch.

```swift
@MainActor
func canUse(_ key: String) -> Bool {
    let store = LicenseSeatStore.shared
    guard let license = store.seat?.currentTrustedLicense else { return false }
    return store.entitlement(key).active
        && license.activeEntitlements.contains { $0.key == key }
}
```

### Reactive Entitlement Monitoring

Keep the returned subscription alive. Use the `canUse` helper above to
recheck access when the UI refreshes.

```swift
import Combine

@MainActor
func observeAccess(_ update: @escaping (Bool) -> Void) -> AnyCancellable {
    LicenseSeatStore.shared.entitlementPublisher(for: "api-access")
        .receive(on: DispatchQueue.main)
        .sink { _ in update(canUse("api-access")) }
}
```

---

## Offline Validation

The SDK provides seamless offline support with Ed25519 cryptographic verification:

```swift
LicenseSeatStore.shared.configure(
    apiKey: "YOUR_API_KEY",
    productSlug: "your-product"
) { config in
    config.offlineFallbackMode = .networkOnly     // Network-first fallback mode
    config.maxOfflineDays = 7                     // Cap grants at 7 days
    config.offlineTokenRefreshInterval = 259200   // Refresh every 72 hours
}
```

Offline authority is enabled by default, matching the Rust SDK. `maxOfflineDays`
is an *additional* host-side age cap measured from the signed `iat` claim: the
default `0` applies no extra cap, so the grant's signed window, the license
expiry and the clock-rollback watermark govern how long a cached grant lasts.
Set it to an explicit value in `1...36,600` to expire grants sooner than the
server does.

Negative values and values above 36,600 fail closed, as does
`offlineFallbackEnabled = false`: cached grants cannot authorize features,
launch-time offline verification is skipped, and background offline-token
refresh is disabled.

### Offline Fallback Modes

| Mode          | Description                                                                                         |
| ------------- | --------------------------------------------------------------------------------------------------- |
| `networkOnly` | Falls back only for transport failures, timeouts, and 5xx responses. Ordinary auth/scope/request 4xx errors neither use fallback nor erase a valid cache; authoritative license-state errors do invalidate it. |
| `always`      | Attempts offline validation for nonterminal failures as an explicit compatibility policy. Authoritative revoked/expired/suspended/not-active responses still invalidate cached grants. |

### Offline Artifacts: Machine Files First

`syncOfflineAssets()` (run after activation, on reconnect, and every
`offlineTokenRefreshInterval`) checks out a **machine file** first. If the
server cannot issue one for a non-authoritative reason (an older server
without the endpoint, an API key without the `licenses:machine_file` scope,
a transient failure) and `legacyOfflineTokensEnabled` is `true` (the
default), it falls back to the legacy **offline token**. An authoritative
license decision from either endpoint (revoked, expired, suspended, device
not activated, …) invalidates the cached license instead of falling back.

`verifyCachedOffline()` and launch-time verification normally try the cached
machine file first, then the legacy token when enabled. The file must match
the cached activation ID, license key, product and fingerprint. The token
binds the same license, product and fingerprint.

An upgrade from 0.5.x can leave both artifacts on the device. When both can
be verified locally, the SDK keeps the grant with the later signed issue
time. A tie favors the machine file. Each grant keeps its own deadline and
features. A newer valid token can replace a file whose **artifact lifetime**
alone has elapsed. The expired file still fails `verifyMachineFile()`.
License refusals, clock checks, `maxOfflineDays` and the offline opt-outs
still apply. If the device cannot save the decision, restore access to
local storage and retry validation.

Activation schedules the first grant in the background. Listen for
`offlineAssets:ready` or `offlineAssets:fetchError` before activation if you
need refresh notifications. The ready payload names the artifact as
`machine_file` or `offline_token`. Awaiting `syncOfflineAssets()` returns no
result. A failed refresh can leave an older grant in place.

For a specific machine-file lifetime, use the same local activation and
await checkout. An explicit checkout emits `machineFile:ready` on success
and takes precedence over an earlier queued refresh. A verified file can
be returned without being cached when the requested license or device does
not match a local activation.

```swift
import LicenseSeat

@MainActor
func prepareOfflineAccess(using sdk: LicenseSeat) async throws -> Bool {
    guard let license = sdk.currentLicense() else { return false }
    try await sdk.checkoutMachineFile(
        licenseKey: license.licenseKey,
        options: MachineFileCheckoutOptions(ttlDays: 5, gracePeriodDays: 2)
    )
    let result = await sdk.verifyCachedOffline()
    return result.valid
}
```

**Check restart separately.** A ready event describes the current refresh.
On a storage error, handle the failed checkout or refresh and check the
cached grant again. To test a disconnected launch, quit, disconnect, then
reopen with the same app, storage prefix and device identity. Once storage
is accessible, call `await sdk.verifyCachedOffline()` and check `result.valid`.
On failure, inspect `result.code`. A successful result exposes
`result.license.activeEntitlements`. The license expiry can be absent while
the offline grant still has a deadline. While connected, this method can
fetch a signing key, which can hide a missing key after restart.

The server can shorten the requested lifetime. Signed grace can extend the
machine-file window only. License expiry and the local age cap still apply.
A perpetual license also needs a fresh grant once its signed offline window
ends. Machine files and legacy tokens carry entitlement keys and expiries.
Version bounds are evaluated by the server when the client supplies
`softwareVersion`.

### Offline Token Structure

The legacy `OfflineTokenResponse` contains a token, signature and canonical
payload. Its nested types expose fields including these:

```swift
import LicenseSeat

// Selected OfflineTokenResponse.TokenPayload fields
struct TokenPayload {
    let schemaVersion: Int      // Token schema version
    let licenseKey: String      // Associated license key
    let productSlug: String     // Product identifier
    let planKey: String         // License plan
    let mode: String            // License mode (e.g., "hardware_locked")
    let seatLimit: Int?         // Maximum seats
    let deviceId: String?       // Bound device fingerprint (`fingerprint` on the wire)
    let iat: Int                // Issued at (Unix timestamp)
    let exp: Int                // Expires at (Unix timestamp)
    let nbf: Int                // Not before (Unix timestamp)
    let licenseExpiresAt: Int?  // License expiration (if applicable)
    let kid: String             // Signing key ID
    let entitlements: [OfflineTokenResponse.TokenEntitlement]
    let metadata: [String: AnyCodable]?
}

// Signature block for Ed25519 verification
struct Signature {
    let algorithm: String       // "Ed25519"
    let keyId: String           // Key ID for lookup
    let value: String           // Rails returns canonical padded Base64
}
```

The SDK verifies offline tokens by:
1. Requiring the Ed25519 algorithm and matching signature/token key IDs
2. Reconstructing the token and requiring it to match the signed canonical payload
3. Verifying the Ed25519 signature with the matching signing key
4. Binding the signed license, product, and fingerprint to the protected cached activation
5. Checking schema, `iat`, `exp`, `nbf`, underlying license expiry, and the optional `maxOfflineDays` cap against signed `iat`
6. Detecting local clock rollback with `maxClockSkewMs` tolerance

License keys and fingerprints are carried in authenticated JSON request bodies,
not URL paths or query strings, for activation, validation, heartbeat,
deactivation, and offline-token issuance. This avoids copying credentials into
ordinary URL telemetry, proxy access logs, browser history, or intermediary
cache keys. Signing-key IDs remain encoded as a single bounded path component.

Before decoding, the SDK applies a bounded strict-JSON pass that rejects
duplicate object keys (including escape-equivalent keys), excessive nesting or
container sizes, oversized strings/numbers/documents, non-finite numeric values,
and trailing data. SDK-owned sessions cancel response streams once they exceed
2 MiB, and request bodies are capped at 1 MiB. Applications that inject a
caller-owned `URLSession` retain responsibility for incremental transfer limits
and pre-redirect policy; final response acceptance is still size- and URL-bound.

If the Keychain is locked, keep the installation ID and any cached activation.
A `.pending` status and `stateSnapshot().licenseStorageUnavailable` can indicate
a temporarily unreadable activation, saved decision or offline grant. A
restore can return `LicenseSeatError.cacheError`. Keep access pending until
a successful check. Wait for storage to unlock, then call `restoreLicense()`
again. Avoid resetting the installation or requesting a new seat. A failed
legacy Keychain read blocks migration from older plaintext data and cannot
authorize a replacement activation.

On Apple platforms the activation, machine file, offline token, signing keys, rollback timestamp, and default app-scoped installation identifier are stored in Keychain with `AfterFirstUnlockThisDeviceOnly`. Existing 0.4.x UserDefaults/Application Support data is migrated on first access and removed only after the protected write succeeds. Resetting a license removes grant state but intentionally retains the installation identifier so a future activation uses the same seat identity.

Linux tests use Foundation UserDefaults. That store needs a writable,
stable user profile and lacks Apple Keychain protection. The SDK flushes
updates before reporting a cached grant or new installation ID.

---

### Offline Security Model and Known Limits

What the SDK defends against offline, and what it deliberately does not:

- **Clock rollback.** A persisted watermark refuses verification when the
  clock is more than `maxClockSkewMs` behind the last accepted verification.
  Once this process has fetched and verified a fresh offline artifact, its
  *signed issuance time* plus a monotonic clock (which cannot be set and
  counts through sleep) also floors authorization time, so winding the clock
  back mid-session cannot revive an expired grant.
- **Limit: cold offline sessions.** Before any artifact refresh in this
  process, only the watermark applies. The local clock is never treated as
  trusted: a clock corrected by NTP and a deliberate rollback look identical,
  and trusting either would lock legitimate users out early. To request an
  early signed sample when online, see [Refresh after restart](#refresh-after-restart).
- **Limit: tolerance window.** A rollback smaller than `maxClockSkewMs` below
  the floor or the watermark is accepted, by design.
- **Limit: server time.** Signed issuance times come from the licensing
  server's clock; HTTP `Date` headers (which proxies can rewrite) are never
  used.
- **Out of scope: a local attacker who controls the device.** Someone who can
  rewrite the app's Keychain items, run the app under a debugger, or patch the
  binary can defeat any client-side licensing check; offline grants are
  bounded by their signed expiry and `maxOfflineDays`.

## Heartbeat

The SDK includes a heartbeat mechanism that sends periodic health-check pings to the LicenseSeat API. This lets the dashboard track active devices in real time and powers online/offline seat visibility.

### Manual Heartbeat

Send a one-off heartbeat at any time:

```swift
try await LicenseSeatStore.shared.heartbeat()
```

### Auto-Heartbeat

When a license is activated (or loaded from cache at launch), the SDK automatically starts a standalone heartbeat timer **alongside** auto-validation. By default it fires every 5 minutes:

```swift
LicenseSeatStore.shared.configure(
    apiKey: "YOUR_API_KEY",
    productSlug: "your-product"
) { config in
    config.heartbeatInterval = 300  // every 5 minutes (default)
}
```

Set `heartbeatInterval` to `0` to disable auto-heartbeat while keeping auto-validation active.

Auto-validation and heartbeat use independent schedules. Disabling heartbeat
does not disable validation, and disabling validation does not create extra
heartbeat traffic.

---

## License-gated Sparkle updates

LicenseSeat generates the appcast from the releases you publish and serves it
at a stable URL. For Sparkle, the entire integration is one `Info.plist` key —
**this rail needs no SDK code at all**, and works the same whether or not your
app links LicenseSeat.

### Point Sparkle at the feed

```xml
<key>SUFeedURL</key>
<string>https://licenseseat.com/p/your-product/appcast.xml</string>
```

`appcast.xml` is the stable channel. Pre-release channels have their own URL:

| Channel | Feed URL |
|---------|----------|
| stable  | `https://licenseseat.com/p/your-product/appcast.xml` |
| beta    | `https://licenseseat.com/p/your-product/appcast/beta.xml` |
| alpha   | `https://licenseseat.com/p/your-product/appcast/alpha.xml` |

Each feed is cumulative — beta carries stable and beta, alpha carries all three —
so a pre-release user never falls behind a stable build. Items are emitted with
`sparkle:version`,
`sparkle:shortVersionString`, `sparkle:channel`, `sparkle:minimumSystemVersion`,
`sparkle:minimumAutoupdateVersion`, `sparkle:criticalUpdate`,
`sparkle:phasedRolloutInterval`, release notes (inline and as a link), delta
enclosures, and Ed25519 enclosure signatures under both the `sparkle:edSignature`
and `sparkle:signature` spellings — so WinSparkle and NetSparkle read the same
feed. Signed feeds (`SURequireSignedFeed`) are a per-product server setting and
require an active Sparkle signing key.

### Gating the feed on a license

A product's update feed is open by default: anyone can read it and download the
artifacts. Switching the product to the `licensed` update-feed policy makes both
the feed and the artifact downloads license-aware:

- An unidentified request receives an **empty feed**, never a 4xx — update
  frameworks surface an HTTP error as a failed update check rather than as
  "no update available".
- A license whose `updates` entitlement carries an expiry only sees releases
  published before it, so a lapsed customer keeps their last entitled build
  instead of hitting an error state.
- Artifact downloads require the same identity as the feed.

Identity travels either as an `Authorization: Bearer <license key>` header or as
a `license_key` query parameter, and is needed on both the feed request and the
artifact request. Two `SPUUpdaterDelegate` hooks cover both:

```swift
import Sparkle
import LicenseSeat

final class UpdateGate: NSObject, SPUUpdaterDelegate {
    private var licenseKey: String? {
        LicenseSeatStore.shared.seat?.currentLicense()?.licenseKey
    }

    /// Feed request: appended to SUFeedURL as `?license_key=…`.
    func feedParameters(
        for updater: SPUUpdater,
        sendingSystemProfile sendingProfile: Bool
    ) -> [[String: String]] {
        guard let licenseKey else { return [] }
        return [["key": "license_key", "value": licenseKey]]
    }

    /// Artifact request: Sparkle downloads the enclosure URL directly, so the
    /// credential has to be attached to that request too.
    func updater(
        _ updater: SPUUpdater,
        willDownloadUpdate item: SUAppcastItem,
        with request: NSMutableURLRequest
    ) {
        guard let licenseKey else { return }
        request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
    }
}
```

An unlicensed user simply sees no updates, which is the intended behavior. If
your product's feed policy is open, skip the delegate entirely.

### Advanced: the releases API

The SDK can also query the releases API directly, for the flows an appcast does
not cover: an in-app "what's new" list, a custom update check on a platform
Sparkle does not serve, or an artifact your app downloads itself.

```swift
let seat = LicenseSeatStore.shared.seat

// The newest published build for this product, channel, and platform.
let latest = try await seat?.getLatestRelease(channel: "stable", platform: "macos")

// Recent history, newest first. `limit` is 1...100; the server default is 20.
let recent = try await seat?.listReleases(channel: "stable", limit: 10) ?? []

// A short-lived, signed authorization for one gated artifact.
let token = try await seat?.generateDownloadToken(
    version: "2.1.0",
    licenseKey: licenseKey,
    platform: "macos"
)
```

`getLatestRelease` and `listReleases` read public endpoints and need only a
configured product slug. `generateDownloadToken` needs an API key.

A few things worth knowing:

- A release published for platform `any` is returned for every platform filter,
  so `Release.platform` is not always the platform you asked for.
- The download token is a bearer credential bound to one license and one
  release, and expires in minutes (5 by default). Pass it to the artifact URL as
  `?token=…`, mint a fresh one per download, and do not persist it.
- Responses are checked before they are returned: a release that does not
  describe the configured product and the requested filters, or a token that is
  already expired, is rejected rather than handed to your update logic.

---

## Event System

Subscribe to SDK events for analytics, UI updates, or custom logic:

```swift
// Subscribe with closure (returns AnyCancellable)
let cancellable = licenseSeat.on("activation:success") { data in
    print("License activated!")
    Analytics.track("license_activated")
}

// Unsubscribe by cancelling
cancellable.cancel()

// Or use Combine publishers
licenseSeat.eventPublisher
    .receive(on: DispatchQueue.main)
    .sink { event in
        switch event.name {
        case "validation:success":
            updateUI()
        case "validation:offline-success":
            showOfflineBanner()
        case "license:revoked":
            lockFeatures()
        default:
            break
        }
    }
    .store(in: &cancellables)
```

### Available Events

Every event has a typed `EventKind` case (`seat.on(.licenseRevoked) { … }`,
`seat.eventPublisher(for: .heartbeatError)`); the raw value is the wire name
the string API accepts. The full list with payloads is in the DocC
*Event Reference*.

| Area | Events |
| ---- | ------ |
| Cached state | `license:loaded`, `license:storage-unavailable`, `sdk:reset`, `sdk:error` |
| Activation | `activation:start`, `activation:success`, `activation:error` |
| Validation | `validation:start`, `validation:success`, `validation:failed`, `validation:error` |
| Offline validation | `validation:offline-success`, `validation:offline-failed` |
| Background work | `validation:auto-failed`, `validation:auth-failed`, `autovalidation:cycle`, `autovalidation:stopped` |
| Invalidation | `license:revoked` |
| Deactivation | `deactivation:start`, `deactivation:success`, `deactivation:error` |
| Connectivity | `network:online`, `network:offline` |
| Offline refresh | `offlineAssets:ready`, `offlineAssets:fetchError` |
| Legacy offline tokens | `offlineToken:fetching`, `offlineToken:fetched`, `offlineToken:fetchError`, `offlineToken:ready`, `offlineToken:verified`, `offlineToken:verificationFailed` |
| Machine files | `machineFile:fetching`, `machineFile:fetched`, `machineFile:fetchError`, `machineFile:ready`, `machineFile:verified`, `machineFile:verificationFailed` |
| Heartbeat | `heartbeat:success`, `heartbeat:error` |

---

## API Response Format

The v1 API uses Stripe-style conventions with `object` fields identifying response types.

### Success Responses

**Activation Response:**
```json
{
  "object": "activation",
  "id": 12345,
  "fingerprint": "mac_abc123",
  "device_name": "User's MacBook",
  "license_key": "LICENSE-KEY",
  "activated_at": "2025-01-15T10:30:00Z",
  "deactivated_at": null,
  "ip_address": "192.168.1.1",
  "metadata": null,
  "license": {
    "object": "license",
    "key": "LICENSE-KEY",
    "status": "active",
    "starts_at": null,
    "expires_at": null,
    "mode": "hardware_locked",
    "plan_key": "pro",
    "seat_limit": 5,
    "active_seats": 1,
    "active_entitlements": [
      {"key": "premium", "expires_at": null, "metadata": null}
    ],
    "metadata": null,
    "product": {"slug": "my-app", "name": "My App"}
  }
}
```

**Validation Response:**
```json
{
  "object": "validation_result",
  "valid": true,
  "code": null,
  "message": null,
  "warnings": null,
  "license": { ... },
  "activation": { ... }
}
```

**Deactivation Response:**
```json
{
  "object": "deactivation",
  "activation_id": 12345,
  "deactivated_at": "2025-01-15T12:00:00Z"
}
```

### Error Responses

All errors use a nested format:

```json
{
  "error": {
    "code": "license_not_found",
    "message": "The specified license key was not found",
    "details": {
      "license_key": "INVALID-KEY"
    }
  }
}
```

Common error codes:
- `license_not_found` — License key doesn't exist
- `expired` — License has expired
- `revoked` — License has been revoked
- `suspended` — License has been suspended
- `not_active` — License is not active (for example pending or canceled)
- `seat_limit_exceeded` — No available seats
- `device_not_activated` — Fingerprint does not have an active seat
- `product_mismatch` — License not valid for this product

---

## Telemetry & Privacy

LicenseSeat transmits the identifiers needed to activate and validate a license. It also sends optional device and application telemetry by default to power per-product analytics such as DAU/MAU, version adoption, and platform distribution. These values are not advertising data, but persistent identifiers, request activity, coarse location, and diagnostic attributes can still be personal data or data linked to a user under platform policy and privacy law.

The package bundles `PrivacyInfo.xcprivacy`. It declares User ID, Device ID, Coarse Location, Product Interaction, and Other Diagnostic Data as linked to the user, used for app functionality and/or analytics, and not used for tracking. It also declares the SDK's app-local UserDefaults compatibility access with Apple's `CA92.1` required reason. Applications must still describe their complete practices—including LicenseSeat and any developer-supplied metadata—in App Store Connect and their privacy policy.

### Licensing and Service Data

The following data is required for the licensing service and is not disabled by `telemetryEnabled`:

- The customer license key, sent as an account-level licensing identifier.
- A random app-scoped installation identifier, sent under the canonical wire name `fingerprint` for seat binding. The default identifier is not derived from hardware characteristics and is not IDFA or IDFV.
- Licensing API interactions and heartbeat timing needed to maintain the activation and calculate service activity.
- The request's source IP address, which is visible to the LicenseSeat service, retained with licensing activity, and used to derive coarse country/city analytics. The SDK does not separately read the device's IP address or place it in the JSON body.

License keys and installation identifiers are sent together and are therefore treated as linked data. LicenseSeat does not use this data for cross-company advertising tracking.

### Refresh after restart

A successful online validation of the cached activation also checks the age of
the signed grant. When it reaches one day, a third of its effective lifetime,
or the configured refresh interval, whichever comes first, the SDK schedules a
background refresh. A zero refresh interval disables this additional check.
A failed attempt is throttled. Neither cached dates nor a retry grant access.

To establish a signed time sample earlier, set this option before creating
the SDK instance. It is off by default.

```swift
config.refreshOfflineGrantOnRestore = true
```

The first successful online validation of the activation loaded at startup
can now schedule a background checkout even if the cached grant is young.
An existing signed time sample or an in-flight checkout avoids the extra
request. Only the signed issue time of a freshly fetched, verified and
stored grant can establish the clock floor.

`restoreLicense()` can finish locally. It does not wait for this refresh.
Setting `autoValidateInterval` to zero still disables automatic validation.
In that case a successful online validation you request can trigger the
opt-in. A zero `offlineTokenRefreshInterval` or `offlineFallbackEnabled = false`
disables the extra checkout. Listen for `offlineAssets:ready` and
`offlineAssets:fetchError` to distinguish refresh success from failure.

Read updated license metadata from `result.license.metadata` after a successful
online validation. The matching cached license exposes the same snapshot at
`currentLicense()?.metadata`. Stored values do not update until another
validation. Offline metadata reflects the signed grant.

### Optional software version

Set `config.softwareVersion` to a release version before configuring the client
on every launch. The SDK only sends this top-level `software_version` field
when you set it. It applies to activation, validation, heartbeats, machine-file
checkout and offline-token requests, including when telemetry is disabled. Supply 1–64
visible ASCII characters. A plan may specify an inclusive `minimumVersion`
and an exclusive `belowVersion` on its `updates` entitlement. A validation
can return HTTP 200 with `valid == false` and `code == "version_not_entitled"`.
Check `valid` before using the response.

### Optional Telemetry (Enabled by Default)

| Field | Example | Purpose |
|-------|---------|---------|
| `sdk_name` | `swift` | Identifies the SDK platform |
| `sdk_version` | `0.7.2` | SDK adoption tracking |
| `os_name` | `macOS` | Platform distribution |
| `os_version` | `15.2.0` | OS breakdown |
| `platform` | `native` | Runtime platform |
| `device_model` | `MacBookPro18,1` | Hardware model identifier |
| `device_type` | `desktop` | Device category (`desktop`, `phone`, `tablet`, `tv`, `watch`, `headset`) |
| `architecture` | `aarch64` | CPU architecture (`aarch64` or `x86_64`) |
| `cpu_cores` | `10` | Processor count |
| `memory_gb` | `16` | Physical RAM (rounded GB) |
| `locale` | `en_US` | Full locale identifier |
| `language` | `en` | Language code extracted from locale |
| `timezone` | `America/New_York` | IANA timezone |
| `app_version` | `2.1.0` | Host app version (`appVersion`, else `CFBundleShortVersionString`) |
| `app_build` | `42` | Host app build number (`appBuild`, else `CFBundleVersion`) |
| `screen_resolution` | `3024x1964` | Native screen resolution in pixels |
| `display_scale` | `2.0` | Display scale factor (Retina = 2.0) |

By default, the SDK creates the app-scoped installation identifier, protects it in Keychain on Apple platforms, and migrates older UserDefaults identifiers without changing the active seat. Applications can provide their own stable identifier through `deviceIdentifier` or `ActivationOptions.deviceId`. The SDK still decodes legacy `device_id` and `device_fingerprint` response aliases.

`app_version` and `app_build` are read automatically from the host app's `Info.plist` when present.
Command-line tools and SPM-embedded hosts without an `Info.plist` can set `appVersion` and `appBuild`
in `LicenseSeatConfig` instead. Values that are empty, longer than 255 bytes, or contain control
characters are omitted rather than sent.

### What the SDK Does Not Automatically Collect

- No names, emails, contacts, or host-app account records
- No file paths, browsing history, message content, or detailed in-app interaction events
- No advertising identifiers (IDFA/IDFV)
- No cross-app tracking

`ActivationOptions.metadata` is developer-controlled and is transmitted exactly as supplied. Do not place names, emails, secrets, or other data there unless the application intentionally collects, secures, retains, and discloses it.

### Disabling Telemetry

Applications that do not need LicenseSeat analytics can disable the optional telemetry object:

```swift
LicenseSeatStore.shared.configure(
    apiKey: "YOUR_API_KEY",
    productSlug: "your-product"
) { config in
    config.telemetryEnabled = false
}
```

When disabled, API requests still work normally and omit the `telemetry` object. The license key, installation identifier, licensing interactions, and server-visible source IP remain necessary for activation, validation, deactivation, heartbeat, and offline grants. Disabling telemetry alone does not determine GDPR, App Store, or other legal compliance; applications must provide the disclosures and controls appropriate to their own data flow.

See Apple's [privacy manifest guidance](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files) and [App privacy details](https://developer.apple.com/app-store/app-privacy-details/) when preparing an App Store submission.

---

## Platform Support

| Platform | Minimum Version | Notes                                |
| -------- | --------------- | ------------------------------------ |
| macOS    | 12.0+           | Full support with Keychain-backed installation ID |
| iOS      | 13.0+           | Full support                         |
| tvOS     | 13.0+           | Full support                         |
| watchOS  | 8.0+            | Core features (no Network.framework) |
| Linux    | Swift 6.2.4     | Strict-concurrency build and SDK test support |

---

## Example App

Set `LICENSESEAT_API_KEY` to a test product's publishable key and
`LICENSESEAT_PRODUCT_SLUG` to its slug. Set `LICENSESEAT_API_URL` to
override the production v1 endpoint before running the example.

```bash
# From the repository root
swift run --package-path Examples/LicenseSeatExample
```

The CLI awaits restoration before displaying its menu. Use the menu for
subsequent manual validation. Heartbeats are separate. Use test data
only, as terminal input can be visible.

---

## Publishing & Distribution

### For SDK Users

To use LicenseSeat in your project, add the Swift Package Manager dependency as shown in [Installation](#installation). SPM handles fetching and building; the host application must still provide its complete privacy disclosures as described in [Telemetry & Privacy](#telemetry--privacy).

### For SDK Maintainers: Publishing a New Version

1. **Ensure all tests pass:**
   ```bash
   swift test --parallel -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
   swift test --enable-code-coverage
   Scripts/check-coverage.sh 85
   Scripts/test-linux.sh  # inside the pinned Swift 6.2.4 Linux environment
   ```

2. **Update version references** (if any hardcoded versions exist in documentation)

3. **Create and push a git tag:**
   ```bash
   # Semantic versioning: MAJOR.MINOR.PATCH
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

4. **Create a GitHub Release** (optional but recommended):
   - Go to **Releases** in the GitHub repository
   - Click **Draft a new release**
   - Select your tag, add release notes
   - Publish

That's it! Swift Package Manager uses git tags for versioning. Once a tag is pushed, users can immediately use the new version:

```swift
// Users can now specify the new version
.package(url: "https://github.com/licenseseat/licenseseat-swift.git", from: "0.7.2")
```

### Version Requirements for Users

| Requirement      | Example                         | Description                          |
| ---------------- | ------------------------------- | ------------------------------------ |
| `from:`          | `from: "0.7.2"`                 | 0.7.2 up to 1.0.0 (exclusive)        |
| `exact:`         | `exact: "0.7.2"`                | Exactly version 0.7.2                |
| `upToNextMajor:` | `.upToNextMajor(from: "0.7.2")` | 0.7.2 up to 1.0.0 (exclusive)        |
| `upToNextMinor:` | `.upToNextMinor(from: "0.7.2")` | 0.7.2 up to 0.8.0 (exclusive)                  |
| `branch:`        | `branch: "master"`              | Latest from branch (for development) |

### CI/CD

The repository includes GitHub Actions CI that runs on every push and PR:
- Tests on macOS (Xcode 15.4, 16.2)
- Strict-concurrency build and every test on Linux (Swift 6.2.4)
- SwiftLint for code style
- Public API compatibility against the latest release tag
- Apple privacy-manifest validation
- DocC documentation generation

---

## API Documentation

Full API documentation is available at:
**[https://licenseseat.github.io/licenseseat-swift](https://licenseseat.github.io/licenseseat-swift/documentation/licenseseat/)**

### Generate Documentation Locally

```bash
# Generate and preview
swift package --allow-writing-to-directory ./docs \
    generate-documentation --target LicenseSeat \
    --output-path ./docs

# Open in browser
open ./docs/documentation/licenseseat/index.html
```

---

## Testing

```bash
# Run all tests
swift test

# Run with verbose output
swift test -v

# Run specific test
swift test --filter EntitlementTests

# Generate code coverage
swift test --enable-code-coverage

# Build a separate app with MCP Swift SDK 1.0.0 using Swift 6.2.3 or later
Scripts/test-mcp-compatibility.sh
```

The SDK includes 170+ tests covering:
- License activation, validation, and deactivation
- Product-scoped API endpoints
- Entitlement checking and parsing
- Offline cryptographic token validation
- Event bus subscriptions
- Device identifier generation
- API client retry logic
- v1 API response format compliance
- Nested error handling with error codes

---

## Integration Tests (StressTest)

The `StressTest` directory contains a comprehensive end-to-end integration test that simulates real-world customer usage against the live LicenseSeat API. This test exercises the complete license lifecycle.

### What It Tests

The integration test exercises the behavior that requires a real API and database:

1. **Activation and validation** with default telemetry
2. **Single, rapid, and spaced heartbeats**
3. **All enriched telemetry operations**, with no partial-success allowance
4. **Activation, validation, and heartbeat with telemetry disabled**
5. **Standalone heartbeat scheduling** when auto-validation is disabled
6. **Independent auto-validation and heartbeat schedules**
7. **Concurrent validation and heartbeat requests**, including intentional latest-request-wins supersession
8. **Offline-token and signing-key download plus local Ed25519 verification**
9. **Full activation → validation → heartbeat → deactivation lifecycle**
10. **Lifecycle event delivery and seat cleanup between scenarios**

Malformed signatures, identity substitution, cache races, rollback detection, persistence migration, and SwiftUI/Combine state are covered deterministically by the package test suite rather than mutating a live account.

### Running Integration Tests

```bash
# Navigate to the StressTest directory
cd StressTest

# Set required environment variables
export LICENSESEAT_API_KEY="your-api-key"
export LICENSESEAT_LICENSE_KEY="your-test-license-key"
export LICENSESEAT_PRODUCT_SLUG="your-product-slug"
export LICENSESEAT_API_URL="https://licenseseat.com/api/v1" # optional; localhost is the default

# The checked-in StressTest package already resolves the repository-local SDK.

# Build and run
swift run
```

The harness exits nonzero when credentials are missing or any scenario fails, so it can be used as a real release gate rather than a log-only demo.
It activates and deactivates the supplied license repeatedly; use a dedicated test license and confirm the final deactivation before reusing that seat if the process is interrupted.

### Environment Variables

| Variable | Description |
|----------|-------------|
| `LICENSESEAT_API_KEY` | Your LicenseSeat API key |
| `LICENSESEAT_LICENSE_KEY` | A valid license key for testing |
| `LICENSESEAT_PRODUCT_SLUG` | The product slug matching your license |
| `LICENSESEAT_API_URL` | Optional API base URL; defaults to `http://localhost:3000/api/v1` |

### Sample Output

```
======================================================================
  SCENARIO 1: Activation WITH Telemetry (default)
======================================================================

-> Testing: Activate license (telemetry enabled)
   PASS: Activation successful with telemetry
   Device ID: mac-...
   Activation ID: ...

...

======================================================================
  RESULTS
======================================================================
  Passed: ...
  Failed: 0
  Total:  ...
======================================================================

ALL TESTS PASSED!
```

---

## Migration to v0.4.2

If you're upgrading from an earlier version of the SDK, here are the key changes:

### Configuration Changes

```swift
// Before (v0.x)
LicenseSeat.configure(
    apiKey: "YOUR_API_KEY",
    productSlug: "your-product"
)

// Current
LicenseSeatStore.shared.configure(
    apiKey: "YOUR_API_KEY",
    productSlug: "your-product"  // Now required
)
```

### API URL Change

The base URL has changed from `/api` to `/api/v1`:
- Old: `https://licenseseat.com/api`
- New: `https://licenseseat.com/api/v1`

### Field Name Changes

| Old Field           | New Field    |
| ------------------- | ------------ |
| `device_identifier` | `fingerprint` (wire format) / `deviceId` (Swift) |
| `license_key`       | `key`        |
| `reason_code`       | `error.code` |

### Offline Configuration

```swift
// Before (v0.x)
config.offlineFallbackEnabled = true
config.offlineLicenseRefreshInterval = 259200

// Current
config.offlineFallbackEnabled = true       // Whether cached grants may authorize (default true)
config.offlineFallbackMode = .networkOnly  // When fallback applies: .networkOnly or .always
config.offlineTokenRefreshInterval = 259200
```

### Error Handling

Use `APIError.code` in place of the old `reasonCode`. Use
`LicenseSeatFailure` to display a message without exposing the server
response.

```swift
func activationMessage(for error: Error) -> String {
    if let apiError = error as? APIError, apiError.code == "seat_limit_exceeded" {
        return "Release a seat on another device first."
    }
    return LicenseSeatFailure(error).userMessage
}
```

---

## License

MIT License. See [LICENSE.txt](LICENSE.txt) for details.

---

## Support

- **Documentation:** [https://docs.licenseseat.com](https://docs.licenseseat.com)
- **Issues:** [GitHub Issues](https://github.com/licenseseat/licenseseat-swift/issues)
