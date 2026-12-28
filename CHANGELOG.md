# Changelog

All notable changes to LicenseSeat will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.7.2] - 2026-12-28

### Fixed

- A network change queued before reconfiguration could restart work on the old instance. Apple network callbacks now use the same shutdown check as HTTP callbacks. Replacing an instance clears its next validation deadline and prevents queued validation, heartbeat and connectivity work from starting after shutdown.

## [0.7.1] - 2026-12-27

### Fixed

- A temporary storage read failure during restoration or offline verification now keeps access pending. Retry after protected storage becomes available. The SDK preserves saved signing keys and earlier version decisions when it cannot read them.
- Validation and machine-file checkout use a single activation lookup for the request identity. A failed read stops the request before it can use a fallback device ID.
- The isolated Linux test runner captures a bounded backtrace when a test stalls before cleanup completes. It still fails that case without retrying it.

## [0.7.0] - 2026-12-27

### Added

- Set `softwareVersion` to send the app version on activation, validation, heartbeats and offline-grant requests even with telemetry off. The updates entitlement can expose an inclusive minimum and an exclusive upper version.
- Read refreshed metadata from `currentLicense()?.metadata` after online validation.
- Set `refreshOfflineGrantOnRestore` to request an early signed time sample after online validation of a restored activation. The default keeps the existing refresh schedule.

### Changed

- Recheck the license deadline, the verified offline deadline and entitlement expiry when reading access. Machine files honor their signed grace period within the configured maximum offline age. Empty validity windows are rejected.
- Keychain access errors now surface a pending state and block stale migration until access returns.

### Fixed

- Allow SwiftPM to share Swift Crypto 4.x or 5.x with the MCP Swift SDK while keeping compatible 3.x pins starting at 3.15.1.
- Restore Swift 5.10 Linux builds by using the existing locale identifier fallback where Foundation lacks `Locale.language`.
- Reconcile matching machine files and legacy tokens left by 0.5.x using their verified signed issue times. A newer valid token can replace an expired file on offline launch. Failed decision writes no longer expose older features.
- Retain the original `LicenseSeatConfig` and `Entitlement` initializer signatures for apps that pass them as functions.
- An explicit machine-file checkout immediately after activation now takes precedence over the earlier queued refresh. Linux clients persist validated grants and installation IDs before a short-lived process exits.
- Refresh aging offline grants after successful online checks. Preserve a server denial of the current seat or a refusal from a background machine-file or legacy token refresh across an outage and relaunch.
- Complete `deactivate()` when HTTP 404 reports `activation_not_found`. Older servers can return `not_found` with the exact message “Activation not found.” Unrelated 404s and conflicting responses preserve the local grant. A delayed response cannot clear a replacement activation.
- On Linux, cancelling a request through a caller-provided session no longer blocks on a protocol callback. Requests cancelled before dispatch never reach the injected transport.
- Document the server’s common license errors as `expired`, `revoked`, `suspended` and `not_active`.

## [0.6.0] - 2026-11-06

### Changed

- **Offline refresh and verification now prefer machine files** (#14).
  `syncOfflineAssets()` checks out a machine file first and falls back to the
  legacy offline token only when that fails for a non-authoritative reason
  (older server, API key without the `licenses:machine_file` scope, transient
  failure). An authoritative license decision from the machine-file endpoint
  invalidates the cached license exactly as validation does and is never
  papered over by the fallback. `verifyCachedOffline()` and launch-time
  verification try the cached machine file (bound to the cached activation's
  license key, fingerprint, and activation id) before the legacy token.
  Caches written by 0.5.x (token only) keep verifying unchanged. A committed
  machine file discards the older legacy token, and a definitive machine-file
  verdict (expired, license expired, clock tamper, …) is never overridden by
  a token; the token is consulted only when the machine file cannot vouch
  either way (unknown or rotated key, malformed or foreign artifact). A
  generic `license_invalid`/`license_invalid_general` from the machine-file
  endpoint is not treated as a revocation (license_seat#34).

### Added

- `EventKind` (#10): a typed enum over every event the SDK emits, with each
  payload documented. `on(_: EventKind)`, `eventPublisher(for: EventKind)`,
  and `LicenseSeat.Event.kind` sit beside the string API (raw values are the
  wire names, so both observe the same events). The nine previously
  undocumented events (`validation:auth-failed`, `validation:auto-failed`,
  `offlineToken:fetching/fetched/fetchError/ready`, `deactivation:start`,
  `sdk:error`, `autovalidation:stopped`) are now documented. SDK code emits
  only typed kinds, and a test keeps the enum, the docs, and the emit sites
  in sync.
- `LicenseSeatFailure` (#11): one umbrella over every error a throwing call
  can surface (`APIError`, `LicenseSeatError`, `URLError`,
  `CancellationError`, decoding errors, `LicenseSeatStoreError`). Wrap any
  caught error with `LicenseSeatFailure(error)` for an exhaustive `category`
  (invalid key, seat limit, license not usable, network, server, rate
  limited, unauthorized, configuration, device identity, storage, …),
  `isRetryable`, `isTerminal`, a display-safe `userMessage`, and a
  `recoverySuggestion`. Purely additive: thrown types are unchanged.
- Typed state accessors at parity with the Rust SDK (#13):
  `restoreLicense()` (never throws; returns a `RestoreResult`),
  `stateSnapshot()` (`LicenseStateSnapshot`: status, online flag, license,
  validation, unexpired entitlements, trusted source, watermark, next
  auto-validation), `isLicenseStateTrusted`, `currentTrustedLicense`,
  `currentTrustedLicenseSource` (`TrustedLicenseSource`), and the retained
  `lastHeartbeatResponse` / `lastHeartbeatError` / `lastHealthResponse` /
  `lastHealthError`. `HeartbeatResponse` is now public. Persisted state from
  an earlier process is still reported by `getStatus()` but is not *trusted*
  until this process re-establishes it; an absent offline artifact is not a
  verdict and establishes nothing.
- `LicenseSeatConfig.legacyOfflineTokensEnabled` (default `true`). Set it to
  `false` for machine-file-only behaviour, the Rust SDK's default.
- `offlineAssets:ready` (`artifact`: `machine_file` | `offline_token`) and
  `offlineAssets:fetchError` events for the refresh outcome, whichever
  artifact produced it. The `offlineToken:*` events still describe the legacy
  path only.

### Security

- **An unreadable Keychain is no longer "not activated"** (#28). Protected
  reads now distinguish `errSecItemNotFound` from failures such as
  `errSecInteractionNotAllowed` (locked) or `errSecAuthFailed`. While the
  activation cannot be read: `getStatus()` reports `.pending` (not
  `.inactive`), `isLicenseStorageUnavailable` is `true`,
  `stateSnapshot().licenseStorageUnavailable` is set, operations that need the
  activation throw `LicenseSeatError.cacheError` (transient; `.storage`)
  instead of `.noActiveLicense`, launch emits `license:storage-unavailable`,
  nothing is purged, legacy plaintext is never migrated over an unreadable
  item, and the rollback watermark is never rewritten (or lowered) over an
  unreadable value. `activate()` over an unreadable activation emits
  `activation:error` and throws `.cacheError` before choosing a fingerprint or
  sending anything, and offline verification with an unreadable watermark is
  refused (`cache_error`) rather than skipping the rollback check.

- **Authoritative entitlement denials never fall back to the offline grant**
  (#25). `APIError.isAuthoritativeDenial` covers `version_not_entitled`,
  `not_entitled`, `product_mismatch`, `seat_limit_exceeded`,
  `floating_not_implemented`, and `named_user_not_implemented`. A denial from
  validate (`valid: false` or thrown) or from re-activating the cached
  activation is recorded as a separate authoritative decision (in memory
  first, then protected storage) that no offline result can overwrite. While
  it applies, offline fallback (both modes), launch-time offline
  verification, `verifyCachedOffline()` (checked again after any key fetch),
  `getStatus()`, and `checkEntitlement()` all refuse, even if persisting it
  failed (and, after a partial write, on relaunch from the saved
  validation). Any in-flight artifact refresh is fenced, and status
  subscribers are notified even when saving fails. The activation and its
  offline grant are **kept** (behaviour change for the `valid: false` shape,
  which used to purge). Version decisions are kept per version: an online
  acceptance only covers the version the server actually checked (the one
  submitted with telemetry — nothing when telemetry is off), a later denial
  of a version always outranks an earlier acceptance, and a fresh restrictive
  ceiling discards accepted versions it no longer covers. Other versions are
  exempt only via the denial's own ceiling, compared with a strict,
  server-compatible parser. A delayed failure of a superseded re-activation
  never mutates state. 401/403 auth errors and 429 stay eligible for `.always` fallback;
  revocation still purges. `LicenseSeatFailure` gains `.notEntitled`.

- Offline authorization time is now paired with a monotonic process clock
  (#12), anchored on a **trusted** time sample: the signed issuance time
  (`iat`) of an offline artifact this process has just fetched and verified
  (never an HTTP `Date` header, never the local clock; samples more than 24 h
  ahead of the local clock are ignored; the floor only rises). From then on,
  offline tokens, machine files, and entitlement expiry are evaluated at
  `max(wall clock, iat + monotonic elapsed − maxClockSkewMs)`, so winding the
  clock back in-process can no longer revive an expired grant. A clock that
  was wrong at launch can never expire a grant early; a cold offline session
  relies on the persisted watermark alone, as before. Only the wall-clock
  reading sampled with each accepted verification is persisted. Floors are
  shared per storage prefix (exact bytes). The persisted watermark's cross-SDK
  contract is unchanged: anchor on online success, `max` ratchet offline,
  preserved by `reset()`/`clear()`. See README "Offline Security Model and
  Known Limits".

## [0.5.2] - 2026-08-19

### Added

- `Entitlement.covers(version:)` and `Entitlement.versionCovered(_:byCeiling:)`:
  the client-side half of the server's version gate, so apps enforcing the
  ceiling locally (belt-and-suspenders for requests that never declared a
  version) share one tested comparison instead of hand-rolling it. Matches
  the server's rule exactly — exclusive, core versions, lenient parsing
  (`"3.0"` counts as `3.0.0`), fail-open on unparseable strings.

## [0.5.1] - 2026-08-19

### Added

- `Entitlement.belowVersion`: the server's exclusive core-semver version
  ceiling on the `updates` entitlement (LicenseSeat API 2026-08-19). `nil`
  from older servers; offline artifacts do not carry it yet by design.
- Version-gating compatibility tests: `below_version` decodes (and legacy
  payloads stay `nil`), and a `version_not_entitled` validation refusal
  decodes like any other invalid result — code, message, and bounded
  entitlement intact. The server's gate reads `telemetry.app_version`,
  which this SDK already sends on every licensing POST when telemetry is
  enabled (existing behavior, already covered by `TelemetryTests`).

## [0.5.0] - 2026-08-16

The distribution + offline parity release: the Swift SDK now covers the
release-discovery/download-token surface and the modern machine-file
offline artifact, with offline authority on by default — feature parity
with (and in places beyond) the Rust SDK.

### Added

- Release discovery and gated downloads: `getLatestRelease(channel:platform:)`, `listReleases(channel:platform:limit:)`, `generateDownloadToken(version:licenseKey:platform:)` with `Release`/`DownloadToken` models decoded against the server serializers, plus hardened query-parameter support (allowlisted keys, single occurrence, bounded control-free values, fail-closed)
- Machine files, the modern offline artifact: `checkoutMachineFile`, `verifyMachineFile`, `inspectMachineFile`, `currentMachineFile` — AES-256-GCM + Ed25519 (signature verified over the ciphertext before any decryption), Keychain-backed cache slot, `machineFile:*` lifecycle events, signed `grace_period` honoring, and the clock-rollback watermark shared with offline tokens. Test fixtures are generated by the server engine's own service and round-trip its verifier
- README: License-gated Sparkle updates section (appcast rail, per-channel feeds, `SPUUpdaterDelegate` token injection)

### Changed

- **Behavior change:** Offline authority is now enabled by default, matching the Rust SDK. `maxOfflineDays == 0` no longer disables offline validation; it means "no additional host-side age cap", leaving the signed grant's own `exp`, the underlying license expiry, and the clock-rollback watermark as the governing deadlines. Applications that relied on the 0.4.2 default to require an online decision must now set `offlineFallbackEnabled = false`
- Report `architecture` telemetry with Rust's `env::consts::ARCH` vocabulary (`aarch64`/`x86_64` instead of `arm64`/`x64`) so dashboard buckets do not split between SDKs

### Added

- `offlineFallbackEnabled` configuration flag to disable offline authority outright; negative `maxOfflineDays` and values above 36,600 continue to fail closed
- Settable `appVersion` and `appBuild` telemetry configuration for hosts without an `Info.plist`, falling back to `CFBundleShortVersionString`/`CFBundleVersion` when unset
- `requestTimeout` configuration for SDK-owned sessions (default 30 seconds, resource timeout 2x); non-finite, non-positive, and above-300-second values fall back to the default
- Public `startAutoValidation(licenseKey:)`, `stopAutoValidation()`, `startHeartbeat()`, `stopHeartbeat()`, `isAutoValidating`, and `nextAutoValidationAt` on `LicenseSeat` for hosts that own their background cadence
- Public `lastSeenTimestamp` accessor for the protected clock watermark

### Fixed

- Return `@discardableResult Bool` from `LicenseSeatStore.configure` and `LicenseSeat.configure` and log a warning instead of silently ignoring a second configuration call without `force`

## [0.4.2] - 2026-07-13

### Security

- Verify the Ed25519 algorithm, key ID, canonical sibling payload, schema, license key, product slug, device fingerprint, `iat`, `nbf`, token expiry, underlying license expiry, maximum offline age, and clock rollback on every offline path
- Store activations, validation state, offline tokens, public keys, and rollback timestamps in Keychain on Apple platforms; migrate legacy plaintext only after a successful protected write
- Generate new default installation fingerprints as random app-scoped identifiers protected by Keychain instead of deriving them from hardware or mutable system characteristics; migrate existing identifiers without consuming a new seat
- Preserve the separately owned installation fingerprint when resetting license cache state, including on Linux and during Apple plaintext-to-Keychain migration
- Require HTTPS for non-loopback API endpoints and scope authoritative cache invalidation to the affected license
- Reject mismatched activation, validation, signing-key, and offline-token identities before they can replace trusted state
- Accept only canonical padded Base64 from the Rails API or canonical unpadded Base64URL when decoding Ed25519 material
- Encode every dynamic API identifier as one opaque URL path segment so license keys and signing-key IDs cannot alter route structure
- Move license keys and fingerprints out of URL paths and into authenticated JSON request bodies for activation, validation, heartbeat, deactivation, and offline-token issuance
- Reject cross-origin redirects and require the final response URL to match the intended URL; disable cookies and URL caching in SDK-owned sessions
- Enforce 1 MiB request and 2 MiB response limits, bounded route/configuration values, protected-header invariants, and finite retry/scheduling limits
- Validate untrusted JSON with duplicate decoded-key detection and depth, node, collection, string, number, and document bounds before decoding; independently bound canonical JSON generation
- Treat `maxOfflineDays == 0`, negative values, and values above 36,600 as an explicit fail-closed offline policy shared by startup, fallback, refresh, and manual verification
- Namespace cache identifiers through SHA-256 instead of interpolating caller-controlled storage prefixes into Keychain accounts, UserDefaults keys, or legacy filesystem paths
- Bound cached artifacts and Ed25519 key material before persistence or verification, and reject symlinked or oversized legacy cache files during migration

### Fixed

- Decode integer Rails identifiers and the canonical `fingerprint` field returned by the production API
- Make successful activation immediately active and deny entitlements whenever top-level validation is invalid
- Remove stale offline grants after an authoritative invalid response and apply terminal invalidation consistently to validation, heartbeat, and token refresh
- Prevent background offline verification from racing and overwriting a newer online decision
- Cancel initialization, validation, heartbeat, connectivity, and offline-sync work when resetting or force-reconfiguring, and prevent late work for one license from purging its replacement
- Correlate cache mutations with the exact license, fingerprint, and activation ID so late same-key responses cannot overwrite replacement activations or consume their offline grants
- Clear stale offline decisions and grants when an authoritative activation succeeds, and deny cached entitlements whenever the latest offline decision is invalid
- Preserve automatic recovery after an outage with no valid offline grant
- Decode real heartbeat responses and emit success only after decoding succeeds
- Make retry and timer configuration fail safely for negative or non-finite values
- Retry HTTP 500 (but not 501), and never retry or report caller cancellation as a connectivity outage
- Keep the protected clock watermark monotonic so a rolled-back system clock cannot move the offline-security baseline backwards
- Treat only activation/license-specific 404 codes as idempotent deactivation success
- Preserve explicit `expires_at: null` claims while reconstructing Ruby-signed canonical entitlement payloads
- Surface an unexpectedly empty typed HTTP success as a decoding error instead of trapping in a generic force cast
- Advance the protected rollback watermark after successful heartbeats, including deployments that disable periodic validation
- Honor disabled automatic validation for both launch-time and periodic online requests, while retaining local signed-cache verification and independently configured heartbeat/offline refresh
- Recover malformed or isolated valid-length signing-key cache corruption by fetching and verifying the authoritative key exactly once before replacing it
- Preserve the 0.4.1 `LicenseSeatStore.configure` signature as a compatibility overload while adding the explicit-product form, avoiding a source break in this patch release
- Keep invalid base-URL/path configuration errors from masquerading as connectivity loss while consistently treating HTTP 408 as a transport-offline signal
- Adopt a cached activation's existing fingerprint into protected installation-identity storage when the host removes a legacy custom identifier, preventing a later deactivation/reactivation from consuming a new seat
- Reject structurally valid but ambiguous signed payloads with duplicate or escape-equivalent keys before either the sibling token or canonical payload can become authoritative
- Filter individually expired signed entitlements from an otherwise valid offline grant
- Keep license and fingerprint credentials out of errors and support diagnostics, including the previously exposed license-key prefix and fingerprint digest

### Changed

- Consolidate the static API and `LicenseSeatStore.shared` onto one canonical SDK instance
- Replace the Combine all-events allowlist with a true all-event subscription
- Serialize event delivery so lifecycle notifications retain emission order on every supported platform
- Add `productSlug` configuration and `heartbeat()` convenience APIs to `LicenseSeatStore`
- Protect diagnostic device identifiers with a stable truncated SHA-256 digest
- Add a deterministic Ruby-generated Ed25519 contract fixture proving standard-Base64 and canonical-JSON interoperability
- Split activation, validation, state, networking, offline-token, and compatibility-decoding responsibilities into focused source files
- Add a digest-pinned Swift 6.2.4 Linux strict-concurrency build and isolated all-test runner alongside the Apple test matrix
- Give CI read-only default permissions and pin current official GitHub Actions releases to immutable commit SHAs
- Enforce an 85% first-party line-coverage floor in the current-Xcode lane, alongside strict parallel and Thread Sanitizer evidence
- Set the declared minimum to Swift 5.10, matching the `nonisolated(unsafe)` lifecycle storage used for Swift 6-safe timer cleanup and the Xcode 15.4 minimum CI lane
- Upgrade the Linux Ed25519 fallback from Swift Crypto 2.6.0 to the maintained Swift-5.10-compatible 3.15.x line, and use the current `swiftlang/swift-docc-plugin` 1.5.x package endpoint
- Make the live StressTest consume the checked-out SDK, compile under strict concurrency, distinguish intentional latest-request-wins supersession from transport failures, and exit nonzero on missing credentials or failed scenarios
- Repair the interactive example against the current product-scoped API, use the production v1 URL and publishable-key guidance, avoid logging identifiers, keep the main actor responsive while awaiting stdin, and compile both integration harnesses in CI
- Bundle an Apple privacy manifest for collected licensing/telemetry data and app-local UserDefaults access, and correct the integration disclosures for linked identifiers, source-IP geolocation, optional telemetry, and developer metadata
- Refresh README and DocC documentation against the actual 0.4.2 API and security behavior
- Correct the initial changelog entry to the release tag that actually exists (`v0.1.0`)

[Unreleased]: https://github.com/licenseseat/licenseseat-swift/compare/v0.7.2...master
[0.7.2]: https://github.com/licenseseat/licenseseat-swift/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/licenseseat/licenseseat-swift/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/licenseseat/licenseseat-swift/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/licenseseat/licenseseat-swift/compare/v0.5.2...v0.6.0
[0.4.2]: https://github.com/licenseseat/licenseseat-swift/compare/v0.4.1...v0.4.2

## [0.4.1] - 2026-02-09

### Fixed
- Offline token URL path (`/offline-token` → `/offline_token`) to match Rails API routes
- Signing key URL path (`/signing-keys/` → `/signing_keys/`) to match Rails API routes

### Changed
- `syncOfflineAssets()` and `verifyCachedOffline()` are now public APIs
- Added offline token download & verification to stress test suite

## [0.4.0] - 2026-02-09

### Added
- Auto-collected device telemetry sent with supported licensing POST requests (17 fields: sdk_name, sdk_version, os_name, os_version, platform, device_model, device_type, architecture, cpu_cores, memory_gb, locale, language, timezone, app_version, app_build, screen_resolution, display_scale)
- Heartbeat endpoint (`heartbeat()`) for periodic health-check pings
- Auto-heartbeat timer that runs alongside auto-validation (default: every 5 minutes)
- `heartbeatInterval` configuration option (default 300 seconds, set to 0 to disable)
- `telemetryEnabled` configuration option to opt out of telemetry (default `true`)
- `heartbeat:success` event emitted on successful heartbeat pings

## [0.1.0] - 2025-06-30

### Added
- Complete Swift SDK with 100% feature parity with JavaScript SDK
- License activation, validation, and deactivation
- Online and offline validation with Ed25519 cryptographic signatures
- Automatic re-validation with configurable intervals
- Entitlement management with expiration support
- Network resilience with exponential backoff retry logic
- Event-driven architecture with traditional callbacks and Combine publishers
- Device fingerprinting with hardware UUID support on macOS
- Clock tamper detection and grace period enforcement
- Secure caching with UserDefaults and file backup
- Comprehensive test suite covering all major features
- Full DocC documentation with getting started guide
- Example command-line application
- GitHub Actions CI/CD pipeline
- SwiftLint integration for code quality

### Platform Support
- macOS 12+
- iOS 13+
- tvOS 13+
- watchOS 8+ (limited features)
- Linux core code was present, but the release did not have a passing Linux CI lane

### Security
- Ed25519 signature verification for offline licenses
- Constant-time string comparison to prevent timing attacks
- Clock skew detection (±5 minutes default)
- Secure storage with platform-appropriate mechanisms

[0.4.0]: https://github.com/licenseseat/licenseseat-swift/releases/tag/v0.4.0
[0.1.0]: https://github.com/licenseseat/licenseseat-swift/releases/tag/v0.1.0
