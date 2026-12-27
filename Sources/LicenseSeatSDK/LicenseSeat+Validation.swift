//
//  LicenseSeat+Validation.swift
//  LicenseSeatSDK
//
//  Online validation and transport-failure recovery.
//

import Foundation

private struct ValidationRequestContext: Sendable {
    let id: UUID
    let productSlug: String
    let deviceId: String?
    let cachedIdentity: LicenseSeat.CachedLicenseIdentity?
}

public extension LicenseSeat {
    /// Validate a license.
    /// - Parameters:
    ///   - licenseKey: License key to validate.
    ///   - options: Validation options.
    /// - Returns: Validation result.
    /// - Throws: ``LicenseSeatError`` or ``APIError`` if validation cannot be completed.
    func validate(
        licenseKey: String,
        options: ValidationOptions = ValidationOptions()
    ) async throws -> ValidationResponse {
        let requestID = UUID()
        currentValidationRequestID = requestID
        defer {
            if currentValidationRequestID == requestID {
                currentValidationRequestID = nil
            }
        }

        let context = try await prepareValidationRequest(
            id: requestID,
            licenseKey: licenseKey,
            options: options
        )
        eventBus.emit(.validationStart, ["licenseKey": licenseKey])

        do {
            return try await performOnlineValidation(
                licenseKey: licenseKey,
                context: context
            )
        } catch {
            return try await recoverValidation(
                licenseKey: licenseKey,
                context: context,
                error: error
            )
        }
    }
}

private extension LicenseSeat {
    func prepareValidationRequest(
        id: UUID,
        licenseKey: String,
        options: ValidationOptions
    ) async throws -> ValidationRequestContext {
        await waitForInitialization()
        try ensureCurrentValidationRequest(
            id,
            reason: "A newer license-state operation superseded this validation request."
        )
        guard let productSlug = config.productSlug else {
            throw LicenseSeatError.productSlugRequired
        }
        try validateRequestIdentity(
            productSlug: productSlug,
            licenseKey: licenseKey
        )

        // The fingerprint and response identity must come from the same
        // read, even when protected storage unlocks during validation.
        let cached = try readCachedLicense()
        let deviceId = options.deviceId ?? cached?.deviceId
        if let deviceId {
            try validateFingerprint(deviceId, allowLegacyShortValue: true)
        }
        let cachedIdentity: CachedLicenseIdentity? = cached.flatMap { cachedLicense in
            guard cachedLicense.licenseKey == licenseKey,
                  deviceId == nil || cachedLicense.deviceId == deviceId else {
                return nil
            }
            return CachedLicenseIdentity(cachedLicense)
        }

        return ValidationRequestContext(
            id: id,
            productSlug: productSlug,
            deviceId: deviceId,
            cachedIdentity: cachedIdentity
        )
    }

    func performOnlineValidation(
        licenseKey: String,
        context: ValidationRequestContext
    ) async throws -> ValidationResponse {
        var body: [String: Any] = ["license_key": licenseKey]
        if let deviceId = context.deviceId {
            body["fingerprint"] = deviceId
        }

        let result: ValidationResponse = try await apiClient.post(
            pathComponents: ["products", context.productSlug, "licenses", "validate"],
            body: body
        )

        try verifyValidationResponse(
            result,
            licenseKey: licenseKey,
            productSlug: context.productSlug,
            requestedDeviceId: context.deviceId
        )
        try ensureCurrentValidationRequest(
            context.id,
            reason: "A newer validation request superseded this response."
        )
        try persistValidationResult(result, context: context)
        return result
    }

    func verifyValidationResponse(
        _ result: ValidationResponse,
        licenseKey: String,
        productSlug: String,
        requestedDeviceId: String?
    ) throws {
        guard result.object == "validation_result",
              result.license.object == "license",
              result.license.key == licenseKey,
              result.license.product.slug == productSlug else {
            throw LicenseSeatError.validationFailed(
                reason: "The validation response did not match the requested license or product."
            )
        }

        guard !result.valid ||
                result.license.status.caseInsensitiveCompare("active") == .orderedSame else {
            throw LicenseSeatError.validationFailed(
                reason: "The server marked a non-active license as valid."
            )
        }

        guard let activation = result.activation else { return }
        guard activation.licenseKey == licenseKey,
              requestedDeviceId == nil || activation.deviceId == requestedDeviceId else {
            throw LicenseSeatError.validationFailed(
                reason: "The validation response contained an activation for a different license or device."
            )
        }
    }

    func persistValidationResult(
        _ result: ValidationResponse,
        context: ValidationRequestContext
    ) throws {
        let validatesCachedLicense = context.cachedIdentity.map(cachedLicenseMatches) ?? false
        if validatesCachedLicense {
            // An online invalid result is authoritative. Remove the old signed
            // grant before persisting that state so relaunch cannot resurrect
            // a revoked, suspended, or expired activation offline.
            //
            // An authoritative denial of this version/product/feature is not
            // a revocation: the license (and its grant) may still be valid
            // for an older version the user rolls back to. It is kept, and
            // `authoritativeDenialApplies()` stops it from overruling the
            // denial offline. The decision is recorded (in memory first)
            // before any write, so a failed write can't leave the previous
            // authorization usable.
            var denialPersisted = true
            if !result.valid, Self.isAuthoritativeDenialCode(result.code),
               let cached = cache.getLicense() {
                let updates = result.license.activeEntitlements.first { $0.key == "updates" }
                denialPersisted = recordAuthoritativeDenial(
                    code: result.code ?? "not_entitled",
                    message: result.message,
                    ceiling: updates?.belowVersion,
                    minimum: updates?.minimumVersion,
                    for: cached
                )
            }
            if !result.valid, !Self.isAuthoritativeDenialCode(result.code) {
                // Invalidate any in-flight artifact refresh first, so a late
                // checkout cannot re-cache a grant after this decision.
                currentOfflineSyncRequestID = nil
                cache.clearOfflineToken()
                cache.clearMachineFile()
            }
            guard cache.updateValidation(result), denialPersisted else {
                // Publish the authoritative transition even though it could
                // not be fully saved: status and entitlement subscribers must
                // stop granting now. The failure still surfaces as cacheError.
                if !result.valid {
                    eventBus.emit(.validationFailed, result)
                }
                throw LicenseSeatError.cacheError
            }
            if result.valid, let cached = cache.getLicense() {
                recordOnlineAcceptance(for: cached)
            }
            recordRuntimeTrust(result.valid ? .onlineResponse : .failClosedDenial)
            lastOfflineValidation = nil
        }

        if result.valid {
            // The server just accepted an authenticated validation, so the
            // current local time is the best available trust anchor.
            // Re-anchoring (possibly lowering) recovers a watermark poisoned
            // by a transiently future-set clock. See
            // `LicenseCache.anchorLastSeenTimestamp(_:)`.
            guard anchorAuthoritativeTime(Date()) else {
                throw LicenseSeatError.cacheError
            }
            if validatesCachedLicense, let identity = context.cachedIdentity {
                refreshOfflineGrantAfterValidation(for: identity)
            }
            eventBus.emit(.validationSuccess, result)
            return
        }

        eventBus.emit(.validationFailed, result)
        guard validatesCachedLicense else { return }
        cancelBackgroundLicenseOperations()
        stopAutoValidation()
        stopHeartbeat()
        stopOfflineRefresh()
        currentAutoLicenseKey = nil
    }

    func recoverValidation(
        licenseKey: String,
        context: ValidationRequestContext,
        error: Error
    ) async throws -> ValidationResponse {
        try ensureCurrentValidationRequest(
            context.id,
            reason: "A newer validation request superseded this failure."
        )
        eventBus.emit(.validationError, ["licenseKey": licenseKey, "error": error])

        if let apiError = error as? APIError,
           apiError.invalidatesCachedLicense,
           let cachedIdentity = context.cachedIdentity {
            handleAuthoritativeInvalidation(apiError, expectedIdentity: cachedIdentity)
            throw error
        }

        if let apiError = error as? APIError,
           apiError.isAuthoritativeDenial,
           let cachedIdentity = context.cachedIdentity {
            recordThrownAuthoritativeDenial(apiError, expectedIdentity: cachedIdentity)
            throw error
        }

        guard shouldFallbackToOffline(error: error),
              !authoritativeDenialApplies(),
              let cachedIdentity = context.cachedIdentity,
              cachedLicenseMatches(cachedIdentity) else {
            throw error
        }

        let offlineResult = await verifyCachedOffline()
        try ensureCurrentValidationRequest(
            context.id,
            reason: "A newer validation request superseded the offline fallback."
        )
        guard cachedLicenseMatches(cachedIdentity) else {
            throw LicenseSeatError.validationFailed(
                reason: "The cached activation changed during offline validation."
            )
        }
        if offlineResult.reportsUnavailableStorage {
            recordUnavailableOfflineStorage(for: cachedIdentity.licenseKey)
            throw LicenseSeatError.cacheError
        }
        guard cache.updateValidation(
            offlineResult,
            markValidatedOnline: false
        ) else {
            recordOfflineWriteFailure(offlineResult)
            if !offlineResult.valid {
                eventBus.emit(.validationOfflineFailed, offlineResult)
            }
            throw LicenseSeatError.cacheError
        }

        recordOfflineRuntimeTrust(offlineResult)
        if offlineResult.valid {
            if lastOfflineValidation?.valid != true {
                eventBus.emit(.validationOfflineSuccess, offlineResult)
            }
            lastOfflineValidation = offlineResult
            return offlineResult
        }

        lastOfflineValidation = offlineResult
        eventBus.emit(.validationOfflineFailed, offlineResult)
        throw error
    }

    func ensureCurrentValidationRequest(_ id: UUID, reason: String) throws {
        guard currentValidationRequestID == id else {
            throw LicenseSeatError.validationFailed(reason: reason)
        }
    }
}
