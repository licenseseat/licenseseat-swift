//
//  LicenseSeat+AutoValidation.swift
//  LicenseSeatSDK
//
//  Created by LicenseSeat on 2025.
//  Copyright © 2025 LicenseSeat. All rights reserved.
//

// These files hold the security-critical state machine and stay whole for
// review; splitting them would widen private members to fileprivate/internal.
// swiftlint:disable file_length

import Foundation

extension LicenseSeat {

    /// Whether a periodic auto-validation loop is currently scheduled.
    ///
    /// This reflects the SDK-owned task, not an in-flight request: it becomes
    /// `true` on ``startAutoValidation(licenseKey:)`` and `false` after
    /// ``stopAutoValidation()``, ``reset()``, deactivation, or an authoritative
    /// invalidation.
    public var isAutoValidating: Bool {
        validationTask != nil
    }

    /// Start automatic license validation.
    ///
    /// The SDK calls this after a successful activation and when a cached
    /// license is loaded at launch. Call it directly only when the host owns
    /// the validation lifecycle. Any previously scheduled loop is cancelled
    /// first, and nothing is scheduled when `autoValidateInterval` is zero,
    /// negative, non-finite, or larger than the scheduler bound.
    /// - Parameter licenseKey: License key to validate periodically.
    public func startAutoValidation(licenseKey: String) {
        guard !isShutDown else { return }
        // Cancel any existing timer/task
        stopAutoValidation()

        currentAutoLicenseKey = licenseKey
        let interval = config.autoValidateInterval

        // Don't start auto-validation if interval is 0 or negative
        guard config.automaticValidationEnabled else {
            log("Auto-validation disabled (interval: \(interval))")
            return
        }

        // Publish the first cycle before the task starts so `nextAutoValidationAt`
        // and the emitted event always describe the same deadline.
        let firstRunAt = Date().addingTimeInterval(interval)
        nextAutoValidationAt = firstRunAt

        // A Task is run-loop independent and inherits this type's MainActor.
        validationTask = Task { @MainActor [weak self] in
            guard let self, !self.isShutDown, !Task.isCancelled else { return }
            // Emit first cycle information immediately so the UI can show when the next run will be.
            self.eventBus.emit(.autoValidationCycle, [
                "nextRunAt": firstRunAt
            ])

            // Continuous loop until cancelled.
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    // Task was likely cancelled – exit loop
                    break
                }

                let operation = Task { @MainActor [weak self] in
                    await self?.performAutoValidation(licenseKey: licenseKey)
                }
                await operation.value
            }
        }
    }

    /// Stop automatic validation.
    ///
    /// Clears ``nextAutoValidationAt`` and emits `autovalidation:stopped`.
    /// Cached license state, heartbeat, and offline-token refresh are
    /// unaffected.
    public func stopAutoValidation() {
        // Invalidate legacy timer (if any)
        validationTimer?.invalidate()
        validationTimer = nil
        // Cancel concurrency task
        validationTask?.cancel()
        validationTask = nil
        nextAutoValidationAt = nil
        eventBus.emit(.autoValidationStopped, [:])
    }

    // MARK: - Standalone Heartbeat

    /// Start a standalone heartbeat timer, independent from auto-validation.
    ///
    /// Any previously scheduled heartbeat is cancelled first, and nothing is
    /// scheduled when `heartbeatInterval` is zero, negative, non-finite, or
    /// larger than the scheduler bound.
    public func startHeartbeat() {
        guard !isShutDown else { return }
        stopHeartbeat()

        let interval = config.heartbeatInterval
        guard interval.isFinite, interval > 0,
              interval <= LicenseSeatConfig.maximumScheduledInterval else {
            log("Standalone heartbeat disabled (interval: \(interval))")
            return
        }

        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    break
                }

                let operation = Task { @MainActor [weak self] in
                    guard let self, !self.isShutDown else { return }
                    do {
                        try await self.heartbeat()
                    } catch {
                        self.log("Standalone heartbeat failed:", LogRedaction.describe(error))
                    }
                }
                await operation.value
            }
        }
    }

    /// Stop the standalone heartbeat timer.
    ///
    /// Automatic validation and offline-token refresh keep running.
    public func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Perform auto-validation
    private func performAutoValidation(licenseKey: String) async {
        guard !isShutDown else { return }
        do {
            _ = try await validate(licenseKey: licenseKey)
        } catch {
            guard !isShutDown else { return }
            log("Auto-validation failed:", LogRedaction.describe(error))
            eventBus.emit(.validationAutoFailed, [
                "licenseKey": licenseKey,
                "error": error
            ])
        }

        // Announce next scheduled run
        if validationTask != nil {
            let nextRunAt = Date().addingTimeInterval(config.autoValidateInterval)
            nextAutoValidationAt = nextRunAt
            eventBus.emit(.autoValidationCycle, ["nextRunAt": nextRunAt])
        }
    }
}

// MARK: - Connectivity Polling

extension LicenseSeat {

    /// Start connectivity polling (fallback when Network framework unavailable)
    func startConnectivityPolling() {
        guard !isShutDown, connectivityTimer == nil else { return }

        let interval = config.networkRecheckInterval
        guard interval.isFinite,
              interval >= 0.1,
              interval <= 86_400 else {
            log("Connectivity polling disabled (interval: \(interval))")
            return
        }

        connectivityTimer = Timer.scheduledTimer(
            withTimeInterval: interval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.checkConnectivity()
            }
        }
    }

    /// Stop connectivity polling
    func stopConnectivityPolling() {
        connectivityTimer?.invalidate()
        connectivityTimer = nil
    }

    /// Check connectivity by hitting health endpoint
    private func checkConnectivity() async {
        guard !isShutDown else { return }
        do {
            // GET /health
            let _: HealthResponse = try await apiClient.get(path: "/health")

            // Success - we're back online
            if !isOnline {
                handleNetworkStatusChange(isOnline: true)
            }
            stopConnectivityPolling()
        } catch {
            // Still offline
        }
    }
}

// MARK: - Offline Assets Sync

extension LicenseSeat {

    /// Start a single tracked offline synchronization. Repeated triggers
    /// replace older work so a stale response cannot win a cache race.
    func startOfflineAssetSync() {
        guard !isShutDown else { return }
        offlineSyncTask?.cancel()
        // Reserve the generation when scheduled. A caller can request a
        // custom checkout immediately after activate() and before this
        // task runs. That later request must win, including its TTL/grace.
        let requestID = UUID()
        currentOfflineSyncRequestID = requestID
        offlineSyncTask = Task { @MainActor [weak self] in
            await self?.syncOfflineAssets(requestID: requestID)
        }
    }

    /// Refresh the cached offline artifact and its signing key.
    ///
    /// Machine files are preferred: the SDK first checks one out for the
    /// cached activation (emitting the `machineFile:*` events). Only when that
    /// fails for a reason other than an authoritative license decision, and
    /// ``LicenseSeatConfig/legacyOfflineTokensEnabled`` is `true` (the
    /// default), does it fall back to the legacy offline token (emitting the
    /// `offlineToken:*` events). An authoritative decision (revoked, expired,
    /// suspended, device not activated, …) from either endpoint invalidates
    /// the cached license exactly as validation would, and is never papered
    /// over by the fallback.
    ///
    /// Emits `offlineAssets:ready` (`artifact`: `"machine_file"` or
    /// `"offline_token"`) when either artifact was refreshed, and
    /// `offlineAssets:fetchError` when none was.
    public func syncOfflineAssets() async {
        guard !isShutDown, !Task.isCancelled else { return }
        guard config.offlineAuthorityEnabled else {
            stopOfflineRefresh()
            return
        }
        let requestID = UUID()
        currentOfflineSyncRequestID = requestID
        await syncOfflineAssets(requestID: requestID)
    }

    private func syncOfflineAssets(requestID: UUID) async { // swiftlint:disable:this cyclomatic_complexity
        defer {
            if currentOfflineSyncRequestID == requestID {
                currentOfflineSyncRequestID = nil
            }
        }

        guard !isShutDown, !Task.isCancelled, config.offlineAuthorityEnabled,
              currentOfflineSyncRequestID == requestID else { return }
        await waitForInitialization()
        guard !isShutDown, !Task.isCancelled, currentOfflineSyncRequestID == requestID else { return }

        // Keep the identity associated with this request stable. A late
        // response from one activation must never overwrite or revoke its
        // replacement, even when the key and fingerprint are unchanged.
        guard let requestedLicense = cache.getLicense() else {
            let error: LicenseSeatError = isLicenseStorageUnavailable ? .cacheError : .noActiveLicense
            eventBus.emit(.sdkError, ["message": error.localizedDescription])
            eventBus.emit(.offlineTokenFetchError, ["error": error])
            eventBus.emit(.offlineAssetsFetchError, ["error": error])
            return
        }
        let requestedIdentity = CachedLicenseIdentity(requestedLicense)

        var machineFileError: Error?
        switch await syncMachineFile(
            for: requestedLicense,
            identity: requestedIdentity,
            requestID: requestID
        ) {
        case .refreshed, .stop:
            return
        case .failed(let failure):
            machineFileError = failure
            guard config.legacyOfflineTokensEnabled else {
                eventBus.emit(.offlineAssetsFetchError, [
                    "licenseKey": requestedLicense.licenseKey,
                    "error": failure,
                    "machineFileError": failure
                ])
                return
            }
            log("Machine-file refresh failed; falling back to the legacy offline token")
        }

        do {
            try ensureCurrentOfflineSync(requestID, identity: requestedIdentity)
            let offlineToken = try await getOfflineToken(for: requestedLicense)
            try ensureCurrentOfflineSync(requestID, identity: requestedIdentity)
            let kid = offlineToken.token.kid
            let verification = try await verifyOfflineTokenWithSigningKeyRecovery(offlineToken)
            try ensureCurrentOfflineSync(requestID, identity: requestedIdentity)
            try verifyDownloadedOfflineToken(verification.result)
            try ensureCurrentOfflineSync(requestID, identity: requestedIdentity)
            try persistOfflineAssets(offlineToken, publicKey: verification.publicKey)
            eventBus.emit(.offlineTokenReady, [
                "kid": kid,
                "exp": offlineToken.token.exp
            ])
            eventBus.emit(.offlineAssetsReady, [
                "artifact": "offline_token",
                "kid": kid,
                "exp": offlineToken.token.exp
            ])

        } catch {
            guard !isShutDown, !Task.isCancelled, !(error is CancellationError),
                  currentOfflineSyncRequestID == requestID, cachedLicenseMatches(requestedIdentity) else { return }
            if let apiError = error as? APIError {
                if apiError.invalidatesCachedLicense {
                    handleAuthoritativeInvalidation(apiError, expectedIdentity: requestedIdentity)
                } else if apiError.isAuthoritativeDenial {
                    recordThrownAuthoritativeDenial(apiError, expectedIdentity: requestedIdentity)
                }
            }
            log("Failed to sync offline assets:", LogRedaction.describe(error))
            eventBus.emit(.offlineTokenFetchError, [
                "licenseKey": requestedLicense.licenseKey,
                "error": error
            ])
            var payload: [String: Any] = [
                "licenseKey": requestedLicense.licenseKey,
                "error": error
            ]
            if let machineFileError {
                payload["machineFileError"] = machineFileError
            }
            eventBus.emit(.offlineAssetsFetchError, payload)
        }
    }

    /// The machine-file endpoint reports every validator refusal, and
    /// unexpected server errors, as a generic invalid-license code
    /// (license_seat#34). Those are not specific enough to revoke a cached
    /// license from a background refresh; the legacy token endpoint and
    /// online validation decide instead.
    private static let genericMachineFileRefusalCodes: Set<String> = [
        "license_invalid", "license_invalid_general"
    ]

    private enum MachineFileSyncOutcome {
        /// A verified machine file is now cached for the requested activation.
        case refreshed
        /// Superseded, cancelled, or an authoritative license decision was
        /// applied: nothing else may run for this request.
        case stop
        /// A non-authoritative failure; the legacy token may be tried.
        case failed(Error)
    }

    private func syncMachineFile(
        for license: License,
        identity: CachedLicenseIdentity,
        requestID: UUID
    ) async -> MachineFileSyncOutcome {
        do {
            // No explicit fingerprint: checkout resolves the cached
            // activation's device id, which keeps pre-floor (short) legacy
            // fingerprints usable, and commits only while that exact
            // activation is still cached.
            let machineFile = try await performMachineFileCheckout(
                licenseKey: license.licenseKey,
                options: MachineFileCheckoutOptions(),
                requestID: requestID
            )
            try ensureCurrentOfflineSync(requestID, identity: identity)
            let kid = machineFileKeyId(machineFile) ?? ""
            eventBus.emit(.machineFileFetched, ["licenseKey": license.licenseKey])
            eventBus.emit(.machineFileReady, [
                "kid": kid,
                "expiresAt": machineFile.expiresAt as Any
            ])
            eventBus.emit(.offlineAssetsReady, [
                "artifact": "machine_file",
                "kid": kid,
                "expiresAt": machineFile.expiresAt as Any
            ])
            return .refreshed
        } catch {
            guard !isShutDown, currentOfflineSyncRequestID == requestID,
                  cachedLicenseMatches(identity), !(error is CancellationError),
                  !Task.isCancelled else {
                return .stop
            }
            log("Machine-file refresh failed:", LogRedaction.describe(error))
            eventBus.emit(.machineFileFetchError, [
                "licenseKey": license.licenseKey,
                "error": error
            ])
            if let apiError = error as? APIError,
               apiError.isAuthoritativeDenial || (apiError.invalidatesCachedLicense &&
                   !Self.genericMachineFileRefusalCodes.contains(apiError.code?.lowercased() ?? "")) {
                if apiError.isAuthoritativeDenial {
                    recordThrownAuthoritativeDenial(apiError, expectedIdentity: identity)
                } else {
                    handleAuthoritativeInvalidation(apiError, expectedIdentity: identity)
                }
                eventBus.emit(.offlineAssetsFetchError, [
                    "licenseKey": license.licenseKey,
                    "error": error
                ])
                return .stop
            }
            return .failed(error)
        }
    }

    private func ensureCurrentOfflineSync(
        _ requestID: UUID,
        identity: CachedLicenseIdentity
    ) throws {
        try Task.checkCancellation()
        guard !isShutDown, currentOfflineSyncRequestID == requestID,
              cachedLicenseMatches(identity) else {
            throw CancellationError()
        }
    }

    private func verifyDownloadedOfflineToken(_ result: ValidationResponse) throws {
        // Verify a downloaded grant before it can replace the previous cache.
        // Malformed or mismatched responses therefore cannot poison working
        // offline recovery.
        guard result.valid else {
            throw LicenseSeatError.validationFailed(
                reason: result.code ?? "Offline token verification failed."
            )
        }
    }

    private func persistOfflineAssets(
        _ offlineToken: OfflineTokenResponse,
        publicKey: String
    ) throws {
        guard cache.setPublicKey(offlineToken.token.kid, publicKey),
              cache.setOfflineToken(offlineToken) else {
            throw LicenseSeatError.cacheError
        }
        // The freshly verified token is the newest signed statement for this
        // activation; an older cached machine file must not outrank it (for
        // example after the license end date moved earlier, or when that
        // machine file has expired). Newest artifact wins, in both directions.
        cache.clearMachineFile()
        guard cache.getMachineFile() == nil else {
            throw LicenseSeatError.cacheError
        }
        anchorSignedIssuance(offlineToken.token.iat)
    }

    /// Called only after online acceptance of the cached activation. A host
    /// can request one signed clock sample without changing validation cadence.
    func refreshOfflineGrantAfterValidation(for identity: CachedLicenseIdentity, now: Date = Date()) {
        let interval = config.offlineTokenRefreshInterval
        guard !isShutDown, !Task.isCancelled, config.offlineAuthorityEnabled,
              interval.isFinite, interval >= 1, interval <= LicenseSeatConfig.maximumScheduledInterval,
              cachedLicenseMatches(identity), !authoritativeDenialApplies() else { return }

        // Consume once, even if an explicit checkout is already running. A
        // signed grant fetched earlier in this process already set the floor.
        let needsSample = pendingRestoreSample == identity && !authorizationClock.hasTrustedBaseline
        pendingRestoreSample = nil
        guard currentOfflineSyncRequestID == nil else { return }
        if let prior = lastStaleRefresh, prior.identity == identity,
           now.timeIntervalSince(prior.at) < min(900, interval) { return }
        guard needsSample || cachedGrantNeedsRefresh(at: now, interval: interval) else { return }
        lastStaleRefresh = (identity, now)
        startOfflineAssetSync()
    }

    /// Cached dates only schedule ordinary renewals. They never anchor time.
    private func cachedGrantNeedsRefresh(at now: Date, interval: TimeInterval) -> Bool {
        let issued: Date
        let expires: Date
        if let file = cache.getMachineFile() {
            issued = file.issuedAt ?? .distantPast
            expires = file.expiresAt ?? issued.addingTimeInterval(TimeInterval(file.ttl))
        } else if config.legacyOfflineTokensEnabled, let token = cache.getOfflineToken()?.token {
            issued = Date(timeIntervalSince1970: TimeInterval(token.iat))
            expires = Date(timeIntervalSince1970: TimeInterval(token.exp))
        } else {
            // Initial acquisition belongs to the activation's own sync.
            return false
        }

        let localLimit = config.maxOfflineDays > 0 ? TimeInterval(config.maxOfflineDays) * 86_400 : .infinity
        let lifetime = min(expires.timeIntervalSince(issued), localLimit)
        let threshold = min(interval, 86_400, max(1, lifetime / 3))
        return issued > now || now.timeIntervalSince(issued) >= threshold
    }

    /// Schedule periodic offline refresh
    func scheduleOfflineRefresh() {
        stopOfflineRefresh()

        let interval = config.offlineTokenRefreshInterval
        guard !isShutDown, config.offlineAuthorityEnabled,
              interval.isFinite,
              interval >= 1,
              interval <= LicenseSeatConfig.maximumScheduledInterval else {
            log("Offline token refresh disabled (interval: \(interval))")
            return
        }

        offlineRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: interval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.startOfflineAssetSync()
            }
        }
    }

    /// Stop offline refresh timer
    func stopOfflineRefresh() {
        offlineRefreshTimer?.invalidate()
        offlineRefreshTimer = nil
    }

    /// Get offline token from server
    private func getOfflineToken(for license: License) async throws -> OfflineTokenResponse {
        guard let productSlug = config.productSlug else {
            throw LicenseSeatError.productSlugRequired
        }
        try validateRequestIdentity(
            productSlug: productSlug,
            licenseKey: license.licenseKey
        )
        try validateFingerprint(
            license.deviceId,
            allowLegacyShortValue: true
        )

        eventBus.emit(.offlineTokenFetching, ["licenseKey": license.licenseKey])
        let response: OfflineTokenResponse = try await apiClient.post(
            pathComponents: ["products", productSlug, "licenses", "offline-token"],
            body: [
                "license_key": license.licenseKey,
                "fingerprint": license.deviceId
            ]
        )
        eventBus.emit(.offlineTokenFetched, ["licenseKey": license.licenseKey])
        return response
    }

    /// Get signing key (public key) from server
    internal func getSigningKey(keyId: String) async throws -> String {
        guard keyId.utf8.count <= 255,
              keyId.range(
                  of: "^[A-Za-z0-9][A-Za-z0-9._:-]*$",
                  options: .regularExpression
              ) != nil else {
            throw LicenseSeatError.invalidKeyId
        }

        log("Fetching signing key for kid: \(keyId)")

        // GET /signing_keys/{key_id}
        let response: SigningKeyResponse = try await apiClient.get(
            pathComponents: ["signing_keys", keyId]
        )

        guard response.object == "signing_key",
              response.keyId == keyId,
              response.algorithm.caseInsensitiveCompare("Ed25519") == .orderedSame,
              response.status.caseInsensitiveCompare("active") == .orderedSame,
              isValidEd25519PublicKey(response.publicKey) else {
            throw LicenseSeatError.invalidPublicKey
        }

        log("Successfully fetched signing key for kid: \(keyId)")
        return response.publicKey
    }

    internal func isValidEd25519PublicKey(_ publicKey: String) -> Bool {
        guard let bytes = try? Base64URL.decode(publicKey) else { return false }
        return bytes.count == 32
    }
}
