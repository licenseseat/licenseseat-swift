//
//  LicenseSeat+StateAccess.swift
//  LicenseSeatSDK
//
//  Typed state accessors (#13): restoreLicense, stateSnapshot, and the
//  trusted-decision surface, at parity with the Rust SDK.
//

import Foundation

extension LicenseSeat {
    /// Bind the decision just committed to the activation it was made for.
    func recordRuntimeTrust(_ source: TrustedLicenseSource) {
        guard let license = cache.getLicense() else {
            runtimeTrust = nil
            return
        }
        // Hold the decision itself in memory: what this process established,
        // not whatever the shared persisted cache says later.
        runtimeTrust = (CachedLicenseIdentity(license), source, license.validation)
    }

    /// A verified artifact establishes access; a rejected one is a fail-closed
    /// denial. Having no artifact at all is the absence of a verdict, so it
    /// establishes nothing (parity with the Rust SDK's `NoOfflineArtifact`).
    func recordOfflineRuntimeTrust(_ result: ValidationResponse) {
        if result.valid {
            recordRuntimeTrust(.signedOfflineArtifact)
            runtimeTrust?.validation = result
        } else if result.code == "no_offline_token" {
            runtimeTrust = nil
        } else {
            recordRuntimeTrust(.failClosedDenial)
        }
    }

    /// A failed decision write can leave a broader, older validation in
    /// storage. Block its use until verification can be committed again.
    func recordOfflineWriteFailure(_ result: ValidationResponse) {
        runtimeTrust = nil
        lastOfflineValidation = result.valid ? makeOfflineValidationResponse(
            valid: false, code: "cache_error", expectedLicenseKey: result.license.key
        ) : result
    }

    /// The trust record, only while it still describes the cached activation.
    private var currentRuntimeTrust: TrustedLicenseSource? {
        guard runtimeTrust != nil, let license = cache.getLicense() else { return nil }
        return trustedSource(for: license)
    }

    private func trustedSource(for license: License) -> TrustedLicenseSource? {
        guard let runtimeTrust, CachedLicenseIdentity(license) == runtimeTrust.identity else { return nil }
        if let result = runtimeTrust.validation, decisionExpired(result, for: license) {
            return .failClosedDenial
        }
        return runtimeTrust.source
    }

    /// Check at use time, including immediately after sleep. The cached
    /// validation may be a decoded copy and intentionally has no local proof.
    func decisionExpired(_ validation: ValidationResponse, for license: License) -> Bool {
        guard validation.valid else { return false }
        let now = authorizationTime()
        if let expiry = validation.license.expiresAt, expiry <= now { return true }
        guard let trust = runtimeTrust, trust.source == .signedOfflineArtifact,
              trust.identity.licenseKey == validation.license.key,
              CachedLicenseIdentity(license) == trust.identity else { return false }
        guard let deadline = trust.validation?.verifiedOfflineDeadline else { return true }
        return now >= deadline
    }

    func unexpiredEntitlements(of validation: ValidationResponse) -> [Entitlement] {
        let now = authorizationTime()
        return validation.license.activeEntitlements.filter {
            $0.expiresAt.map { $0 > now } ?? true
        }
    }
}

public extension LicenseSeat {
    /// Whether this process has itself established the current license
    /// decision — from an authenticated online response, a locally verified
    /// signed offline artifact, or a fail-closed denial — for the activation
    /// that is cached right now.
    ///
    /// `false` means nothing is cached, or the cached state was persisted by
    /// an earlier process and has not been re-established yet (for example
    /// right after launch with no network and no offline artifact). ``getStatus()`` still reports that
    /// persisted state; use this to tell the two apart.
    var isLicenseStateTrusted: Bool {
        currentRuntimeTrust != nil
    }

    /// What established the decision this process trusts, or `nil` when
    /// ``isLicenseStateTrusted`` is `false`.
    var currentTrustedLicenseSource: TrustedLicenseSource? {
        currentRuntimeTrust
    }

    /// The license as last established by this process (online response or
    /// verified offline artifact), with expired entitlements removed. `nil`
    /// when nothing has been established in this process, or when the
    /// established decision is a denial.
    var currentTrustedLicense: LicenseResponse? {
        guard let source = currentRuntimeTrust,
              source != .failClosedDenial,
              let validation = runtimeTrust?.validation,
              validation.valid else {
            return nil
        }
        let license = validation.license
        return LicenseResponse(
            object: license.object,
            key: license.key,
            status: license.status,
            startsAt: license.startsAt,
            expiresAt: license.expiresAt,
            mode: license.mode,
            planKey: license.planKey,
            seatLimit: license.seatLimit,
            activeSeats: license.activeSeats,
            activeEntitlements: unexpiredEntitlements(of: validation),
            metadata: license.metadata,
            product: license.product
        )
    }

    /// A consistent, typed snapshot of the current license state. Replaces
    /// reading ``getStatus()``, ``currentLicense()``, ``isOnline`` and
    /// friends one by one (or the stringly `LicenseSeatStore.debugReport()`).
    func stateSnapshot() -> LicenseStateSnapshot {
        let license = cache.getLicense()
        let status = licenseStatus(for: license)
        let unavailable = status == Self.storageUnavailableStatus
        let entitlements: [Entitlement]
        switch status {
        case .active(let details), .offlineValid(let details):
            entitlements = details.entitlements
        default:
            entitlements = []
        }
        return LicenseStateSnapshot(
            status: status,
            isOnline: isOnline,
            license: license,
            validation: license?.validation,
            activeEntitlements: entitlements,
            trustedSource: unavailable ? nil : license.flatMap(trustedSource(for:)),
            lastSeenTimestamp: lastSeenTimestamp(),
            nextAutoValidationAt: nextAutoValidationAt,
            licenseStorageUnavailable: unavailable
        )
    }

    /// Re-establish the cached activation, if any, and report the outcome.
    ///
    /// If this process has already re-established access for the cached
    /// activation, that decision is returned without a network request.
    /// Otherwise (nothing established yet, or a denial) the
    /// cached license is validated online; the normal offline-fallback policy
    /// (``LicenseSeatConfig/offlineFallbackMode``) applies when the server is
    /// unreachable, and an authoritative refusal invalidates the cache exactly
    /// as ``validate(licenseKey:options:)`` does. Never throws: failures are
    /// reported in ``RestoreResult/error``.
    func restoreLicense() async -> RestoreResult {
        await waitForInitialization()
        guard let cachedLicense = cache.getLicense() else {
            // A second read may succeed. Keep the error and status tied
            // to the same observation that stopped this restore.
            let unavailable = isLicenseStorageUnavailable
            return RestoreResult(
                restored: false,
                status: unavailable ? Self.storageUnavailableStatus : .inactive(message: "No license activated"),
                license: nil,
                validation: nil,
                error: unavailable ? LicenseSeatError.cacheError : nil
            )
        }

        let license: License?
        var validation: ValidationResponse?
        var failure: (any Error)?
        if let source = trustedSource(for: cachedLicense), source != .failClosedDenial {
            // Already re-established by this process; no network request.
            license = cachedLicense
            validation = runtimeTrust?.validation
        } else {
            do {
                validation = try await validate(licenseKey: cachedLicense.licenseKey)
            } catch {
                failure = error
            }
            // Validation can suspend or replace the activation. Re-read it
            // once, then use that observation for every field we return.
            license = cache.getLicense()
        }

        // Restored means this process actually re-established access. A
        // non-authoritative failure (rate limit, auth, transport without
        // fallback) leaves the persisted status in place, which is reported
        // in `status` but is not a restoration.
        let status = licenseStatus(for: license)
        let restored: Bool
        switch status {
        case .active, .offlineValid:
            restored = failure == nil && license.flatMap(trustedSource(for:)) != nil
        default:
            restored = false
        }
        return RestoreResult(
            restored: restored,
            status: status,
            license: license,
            validation: license == nil && status == Self.storageUnavailableStatus ? nil : validation,
            error: failure ?? (status == Self.storageUnavailableStatus ? LicenseSeatError.cacheError : nil)
        )
    }
}

extension LicenseSeat {
    /// The cached activation, or why there is none: an unreadable store is a
    /// transient ``LicenseSeatError/cacheError``, never "not activated".
    func requireCachedLicense() throws -> License {
        guard let license = try readCachedLicense() else { throw LicenseSeatError.noActiveLicense }
        return license
    }

    /// Stateless requests may proceed only when the activation is known to be absent.
    func readCachedLicense() throws -> License? {
        let license = cache.getLicense()
        if license == nil && isLicenseStorageUnavailable { throw LicenseSeatError.cacheError }
        return license
    }

    static var storageUnavailableStatus: LicenseStatus {
        .pending(message: "License storage is temporarily unavailable")
    }

    /// Retain the saved decision, but do not grant from it while local
    /// verification is incomplete. A later successful validation clears this.
    func recordUnavailableOfflineStorage(for licenseKey: String) {
        runtimeTrust = nil
        lastOfflineValidation = makeOfflineValidationResponse(
            valid: false, code: "cache_error", expectedLicenseKey: licenseKey
        )
        // Report only a known item name, never its value or storage prefix.
        let items = LicenseCache.Key.clearedOnReset + [LicenseCache.Key.lastSeenTimestamp]
        if let key = items.first(where: cache.failedReadKeys.contains) {
            eventBus.emit(.licenseStorageUnavailable, ["key": key])
        }
        eventBus.emit(.validationOfflineFailed, ["code": "cache_error"])
    }
}

extension ValidationResponse {
    /// Both codes have been returned for unreadable local state. Neither
    /// constitutes a persisted decision about the customer's license.
    var reportsUnavailableStorage: Bool {
        !valid && (code == "cache_error" || code == "license_storage_unavailable")
    }
}
