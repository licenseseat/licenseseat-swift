//
//  LicenseSeat+State.swift
//  LicenseSeatSDK
//
//  Cached state, entitlement, health, reset, and event APIs.
//

import Foundation
#if canImport(Combine)
import Combine
#endif

public extension LicenseSeat {
    /// Check if a specific entitlement is active
    /// - Parameter entitlementKey: The entitlement key to check
    /// - Returns: Entitlement status including active state and expiration
    func checkEntitlement(_ entitlementKey: String) -> EntitlementStatus {
        guard let license = cache.getLicense() else {
            return EntitlementStatus(active: false, reason: .noLicense, expiresAt: nil, entitlement: nil)
        }
        // An authoritative denial outranks whatever the cache last recorded
        // (it may have failed to persist, or a rollback launch overwrote it).
        if authoritativeRefusal(for: license) != nil {
            return EntitlementStatus(active: false, reason: .noLicense, expiresAt: nil, entitlement: nil)
        }
        if lastOfflineValidation?.valid == false,
           lastOfflineValidation?.license.key == license.licenseKey {
            return EntitlementStatus(active: false, reason: .noLicense, expiresAt: nil, entitlement: nil)
        }
        guard
              let validation = license.validation,
              validation.valid, !decisionExpired(validation, for: license) else {
            return EntitlementStatus(active: false, reason: .noLicense, expiresAt: nil, entitlement: nil)
        }

        let entitlements = validation.license.activeEntitlements
        guard let entitlement = entitlements.first(where: { $0.key == entitlementKey }) else {
            return EntitlementStatus(active: false, reason: .notFound, expiresAt: nil, entitlement: nil)
        }

        if let expiresAt = entitlement.expiresAt {
            if expiresAt <= authorizationTime() {
                return EntitlementStatus(
                    active: false,
                    reason: .expired,
                    expiresAt: expiresAt,
                    entitlement: entitlement
                )
            }
        }

        return EntitlementStatus(active: true, reason: nil, expiresAt: entitlement.expiresAt, entitlement: entitlement)
    }

    /// Get current license status
    /// - Returns: Current status of the license
    func getStatus() -> LicenseStatus {
        licenseStatus(for: cache.getLicense())
    }

    /// Keep the decision, expiry and displayed details bound to one read.
    internal func licenseStatus(for license: License?) -> LicenseStatus {
        guard let license else {
            return isLicenseStorageUnavailable
                ? Self.storageUnavailableStatus
                : .inactive(message: "No license activated")
        }

        if let refusal = authoritativeRefusal(for: license) {
            return refusal.code == "license_storage_unavailable"
                ? Self.storageUnavailableStatus
                : .invalid(message: refusal.message ?? refusal.code)
        }

        let local = lastOfflineValidation?.license.key == license.licenseKey ? lastOfflineValidation : nil
        if local?.reportsUnavailableStorage == true { return Self.storageUnavailableStatus }

        guard let validation = license.validation else {
            return .pending(message: "License pending validation")
        }

        if let local, !local.valid {
            let message = local.message ?? local.code ?? "Offline license invalid"
            return .offlineInvalid(message: message)
        }

        if !validation.valid {
            // Older versions could persist a temporary local storage failure.
            if validation.reportsUnavailableStorage { return Self.storageUnavailableStatus }
            let message = validation.message ?? validation.code ?? "License invalid"
            return .invalid(message: message)
        }

        if decisionExpired(validation, for: license) {
            return local == nil
                ? .invalid(message: "License expired")
                : .offlineInvalid(message: "Offline authorization expired")
        }

        let details = LicenseStatusDetails(
            license: license.licenseKey,
            device: license.deviceId,
            activatedAt: license.activatedAt,
            lastValidated: license.lastValidated,
            entitlements: unexpiredEntitlements(of: validation)
        )

        if lastOfflineValidation?.valid == true,
           lastOfflineValidation?.license.key == validation.license.key {
            return .offlineValid(details: details)
        }

        return .active(details: details)
    }

    /// Get the current cached license
    func currentLicense() -> License? {
        cache.getLicense()
    }

    /// Whether the last attempt to read the cached activation failed because
    /// protected storage was unavailable (for example `errSecInteractionNotAllowed`
    /// while the Keychain is locked, or `errSecAuthFailed`), as opposed to there
    /// being no activation. While `true`, a `nil` ``currentLicense()`` means
    /// "unknown": nothing is purged, ``getStatus()`` reports `.pending`, and
    /// operations that need the activation throw ``LicenseSeatError/cacheError``
    /// instead of ``LicenseSeatError/noActiveLicense``. It clears on the next
    /// successful read.
    var isLicenseStorageUnavailable: Bool {
        cache.failedReadKeys.contains(LicenseCache.Key.license)
    }

    /// The protected clock watermark: the most recent moment the SDK accepted
    /// an authoritative online contact or a valid offline verification.
    ///
    /// Exposed for diagnostics and parity with the Rust SDK's
    /// `last_seen_timestamp()`. Offline enforcement always reads the protected
    /// cache directly, never this accessor.
    func lastSeenTimestamp() -> Date? {
        cache.getLastSeenTimestamp().map(Date.init(timeIntervalSince1970:))
    }

    /// Check API health
    func healthCheck() async throws -> HealthResponse {
        await waitForInitialization()
        do {
            // GET /health
            let response: HealthResponse = try await apiClient.get(path: "/health")
            lastHealthResponse = response
            lastHealthError = nil
            return response
        } catch {
            lastHealthError = error
            throw error
        }
    }

    /// Reset SDK state
    func reset() {
        currentActivationRequestID = nil
        currentValidationRequestID = nil
        currentHeartbeatRequestID = nil
        currentOfflineSyncRequestID = nil
        initializationTask?.cancel()
        initializationTask = nil
        cancelBackgroundLicenseOperations()
        stopAutoValidation()
        stopHeartbeat()
        stopOfflineRefresh()
        stopConnectivityPolling()
        cache.clear()
        currentAutoLicenseKey = nil
        lastOfflineValidation = nil
        runtimeTrust = nil
        authoritativeDenial = nil
        lastHeartbeatResponse = nil
        lastHeartbeatError = nil
        isOnline = true
        apiClient.resetNetworkStatus()
        setupNetworkMonitoring()
        eventBus.emit(.sdkReset, [:])
    }

    /// Purge any cached license and related offline assets.
    func purgeCachedLicense() {
        reset()
    }

    // MARK: - Event Handling

    /// Subscribe to SDK events
    /// - Parameters:
    ///   - event: Event name
    ///   - handler: Event handler
    /// - Returns: Cancellable subscription
    @discardableResult
    func on(_ event: String, handler: @escaping (Any) -> Void) -> AnyCancellable {
        eventBus.on(event, handler: handler)
    }

    /// Subscribe to one documented event. Equivalent to
    /// `on(kind.rawValue, handler:)`, but a misspelled kind does not compile.
    /// See ``EventKind`` for each event's payload.
    @discardableResult
    func on(_ kind: EventKind, handler: @escaping (Any) -> Void) -> AnyCancellable {
        eventBus.on(kind.rawValue, handler: handler)
    }
}
