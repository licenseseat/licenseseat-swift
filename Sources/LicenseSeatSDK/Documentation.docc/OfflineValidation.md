# Offline Validation

Use a previously activated, device-bound license during a temporary network or server outage without weakening revocation handling.

## Overview

After online activation, the SDK requests a device-bound
<doc:OfflineValidation#Machine-Files> grant. If checkout fails without an
authoritative refusal, it can fall back to a signed legacy token when enabled.
It resolves the signing key and verifies the grant before storing it.
Apple platforms use Keychain for the protected cache.

The server requires an active seat for the same fingerprint before it issues an offline token. A suspended, revoked, expired, not-yet-active, or deactivated license cannot obtain a new grant.

## Configuration

```swift
LicenseSeatStore.shared.configure(
    apiKey: "pk_live_…",
    productSlug: "my-product"
) { config in
    config.offlineFallbackMode = .networkOnly
    config.offlineTokenRefreshInterval = 72 * 60 * 60
    config.maxOfflineDays = 7
    config.maxClockSkewMs = 5 * 60 * 1_000
}
```

`networkOnly` is the production default. It allows fallback for transport failures, timeouts, and 5xx responses. An ordinary 401/403/404 request or scope error does not trigger fallback and does not erase a valid cache. Authoritative license-state responses—revoked, suspended, expired, not active, license not found, or device not activated—always invalidate cached grants.

`always` requests fallback for other nonterminal failures. It does not override authoritative license invalidation.

Offline authority is enabled by default. `maxOfflineDays` applies an additional
application-side cap measured from the token's signed `iat` claim; the default
`0` applies no such cap. Values above 36,600, negative values, and
`offlineFallbackEnabled = false` fail closed and also disable launch-time
verification and background offline-token refresh. The signed token `exp` and
underlying `license_expires_at` are always enforced as upper bounds.

Intervals that are zero, negative, non-finite, or too large for the scheduler disable their corresponding timer safely.

## First Online Validation After Launch

Set ``LicenseSeatConfig/refreshOfflineGrantOnRestore`` to `true` to request
one early signed refresh after online validation succeeds for the restored
activation. It defaults to `false`. A local restoration alone does not
trigger the request. An in-flight checkout or an existing signed time sample
avoids the extra checkout. A zero refresh interval or disabled offline access
opts out.

The refresh runs in the background. Until a fresh grant has been verified
and stored, a cold session relies on the persisted clock watermark.
Cached issue dates and HTTP headers cannot establish a trusted time sample.

## Manual Synchronization and Verification

Pre-fetch a fresh offline artifact before an expected outage. The SDK checks
out a machine file first and, when the server cannot issue one for a
non-authoritative reason and `legacyOfflineTokensEnabled` is `true` (the
default), falls back to the legacy offline token:

```swift
await LicenseSeat.shared.syncOfflineAssets()
```

Verify the currently cached artifact (machine file first, then the legacy
token when enabled):

```swift
let result = await LicenseSeat.shared.verifyCachedOffline()
guard result.valid else {
    print(result.code ?? "offline_validation_failed")
    return
}
```

`verifyCachedOffline()` may fetch a missing public key while online. Launch-time quick verification uses the same claim-validation implementation but never performs a network request.

During automatic fallback, a successful result updates the cached validation and exposes `LicenseStatus.offlineValid`. A later successful online validation clears the offline state.

## Machine Files

A machine file is an AES-256-GCM encrypted, Ed25519 signed artifact bound to one
license and one device fingerprint. The symmetric key is derived on both sides as
`SHA256(license_key || fingerprint)`, so the artifact cannot be opened — let alone
used — on any other device, even if the file is copied.

The device must already be activated: `POST …/licenses/machine-file` issues an
artifact against an existing activation and never consumes a seat itself.

```swift
let machineFile = try await LicenseSeat.shared.checkoutMachineFile(
    licenseKey: "LS-…",
    ttlDays: 30
)

let result = try LicenseSeat.shared.verifyMachineFile(machineFile)
guard result.valid, let payload = result.payload else {
    print(result.code ?? "verification_failed")
    return
}
print(payload.effectiveExpiry, payload.hasEntitlement("pro"))
```

``LicenseSeat/currentMachineFile`` returns the cached artifact, and
``LicenseSeat/inspectMachineFile(_:publicKeyB64:licenseKey:fingerprint:)``
performs the identical verification without emitting lifecycle events.

Checkout verifies the artifact locally — signature, decryption, device binding,
product, lifetime, and the activation it was issued for — before it may replace
the cached copy, and fetches the certificate's signing key when that key id has
not been seen before.

Verification enforces, in order and failing closed at every step:

- The declared algorithm is `aes-256-gcm+ed25519` and the certificate is bounded.
- The artifact's own license and fingerprint relationships match the caller's.
- The armor, Base64 alphabet, JSON grammar, and exact envelope member set are well formed.
- The Ed25519 signature over `"machine/" + enc` is valid — checked *before* decryption.
- The AES-256-GCM tag authenticates under the key derived from this license and device.
- The inner `kid` matches the outer envelope `kid`, and the inner license key matches.
- `schema_version` is 2, and identifiers, metadata, and fingerprint components are within bounds.
- `iat <= nbf < exp`, `exp - iat == ttl`, and the ISO issue/expiry strings agree with the Unix claims.
- The signed product slug equals the configured product.
- `iat` and `nbf` are not in the future beyond `maxClockSkewMs`.
- The signed `grace_period` (0…30 days) extends `exp`, and that extended deadline has not passed.
- The underlying license expiry has not passed.
- The embedded fingerprint equals this device's fingerprint.
- The host `maxOfflineDays` cap measured from signed `iat` has not passed.
- The local clock has not moved backward beyond `maxClockSkewMs`.
- An included license object is active, on the right product, and inside its own window.
- The artifact describes the activation this installation currently holds.

The signed grace period extends an already valid artifact; it never relaxes any
other claim and can never turn a zero-width signed window into a grant.

## Security Invariants

Both quick and full verification enforce the same checks:

- `signature.algorithm` is Ed25519.
- `signature.key_id` equals the signed token `kid`.
- The decoded sibling `token` exactly matches the signed `canonical` JSON.
- The Ed25519 signature is valid for that canonical payload.
- `schema_version` is supported.
- The signed license key equals the protected cached activation.
- The signed product slug equals the configured product.
- A fingerprint is present and equals the activated fingerprint.
- `iat`, `nbf`, and `exp` form a valid time window.
- The token is not expired or not-yet-valid.
- The underlying license expiry has not passed.
- The optional maximum offline age from signed `iat` has not passed.
- The local clock has not moved backward beyond `maxClockSkewMs`.
- The token lifetime, text fields, entitlement count, metadata, signature, and
  public key remain within documented structural bounds.
- Each JSON object has unique decoded keys, including when two spellings differ
  only through JSON escapes.

The activation, validation, heartbeat, deactivation, and offline-token routes
carry the license key and fingerprint in the authenticated JSON body rather than
the URL. Signing-key IDs are the only dynamic licensing value in a GET path and
are encoded as one bounded path component.

The SDK verifies a newly downloaded token before it can replace the previous cache. A malformed or mismatched server response therefore cannot poison working offline recovery.

An online `valid: false` response removes the old offline token before persisting the invalid state. This prevents a relaunch from resurrecting a license that the server already rejected. Entitlement checks also require the top-level validation result to be valid, even if an inconsistent payload contains entitlement objects.

## Protected Storage

On platforms with Security.framework, LicenseSeat uses generic-password Keychain items with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` for:

- the activated license and validation state;
- the signed offline token;
- cached Ed25519 public keys;
- the last-seen clock timestamp.
- the default app-scoped installation identifier (stored separately from the grant cache).

The storage prefix scopes Keychain account names. Existing 0.4.x UserDefaults and Application Support license files are migrated lazily. Plaintext is deleted only after the Keychain write succeeds, so an interrupted migration does not lose an activation.

On platforms without Security.framework, the SDK retains its UserDefaults fallback because Keychain is unavailable.

## Events

Observe synchronization and fallback with the canonical event names:

```swift
let ready = LicenseSeat.shared.on("offlineToken:ready") { payload in
    print("Offline grant ready: \(payload)")
}

let offline = LicenseSeat.shared.on("validation:offline-success") { _ in
    showOfflineBanner()
}
```

Relevant events include:

- `offlineAssets:ready` (`artifact`: `machine_file` or `offline_token`), `offlineAssets:fetchError`
- `offlineToken:fetching`, `offlineToken:fetched`, `offlineToken:fetchError`
- `offlineToken:verified`, `offlineToken:verificationFailed`, `offlineToken:ready`
- `machineFile:fetching`, `machineFile:fetched`, `machineFile:fetchError`
- `machineFile:verified`, `machineFile:verificationFailed`, `machineFile:ready`
- `validation:offline-success`, `validation:offline-failed`
- `license:revoked`

Keep the returned cancellables alive for as long as the observation is needed.

## Failure Codes

Offline `ValidationResponse.code` values are stable machine-readable diagnostics:

- `no_offline_token`, `no_public_key`
- `signature_metadata_mismatch`, `signature_invalid`
- `token_payload_mismatch`, `unsupported_schema`
- `license_mismatch`, `product_mismatch`
- `fingerprint_missing`, `fingerprint_mismatch`
- `token_expired`, `token_not_yet_valid`, `invalid_time_window`
- `license_expired`, `grace_period_expired`
- `offline_disabled`
- `clock_tamper`, `cache_error`, `verification_error`

Treat any code other than a valid result as unlicensed. Do not add a permissive local bypass around these checks.

## Operational Guidance

- Activate and complete at least one successful offline-asset sync before testing an outage.
- Keep `.networkOnly` unless a deliberate compatibility requirement justifies `.always`.
- Set `maxOfflineDays` to the product's outage tolerance when it is shorter than
  the server token TTL; leaving it at `0` lets the signed token expiry govern.
  Set `offlineFallbackEnabled = false` to require an online decision instead.
- Rotate Ed25519 keys by issuing a new unique key ID. Do not reuse a key ID for different key material.
- On logout, account switching, or license removal, call `deactivate()` or `purgeCachedLicense()` so protected grants do not cross identities.
