//
//  StorageReadFailureTests.swift
//  LicenseSeatSDKTests
//
//  A failed protected read (locked Keychain: errSecInteractionNotAllowed,
//  errSecAuthFailed, …) is "unknown", never "not activated", and never purges.
//

import XCTest
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LicenseSeat

@MainActor
final class StorageReadFailureTests: LicenseSeatTestCase {
    private var sdk: LicenseSeat!
    private var storagePrefix = ""

    nonisolated private static func makeMockedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeSDK(interval: TimeInterval = 0) -> LicenseSeat {
        LicenseSeat(
            config: LicenseSeatConfig(
                apiBaseUrl: "https://api.test.com",
                apiKey: "pk_test_storage",
                productSlug: "storage-app",
                storagePrefix: storagePrefix,
                deviceIdentifier: "storage-device-0001",
                autoValidateInterval: interval,
                heartbeatInterval: interval,
                maxRetries: 0
            ),
            urlSession: Self.makeMockedSession()
        )
    }

    override func setUp() async throws {
        _ = URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        storagePrefix = "storage_read_failure_test_\(UUID().uuidString)_"
        sdk = makeSDK()
        await sdk.waitForInitialization()
        let validation = ValidationResponse(
            object: "validation_result", valid: true, code: nil, message: nil, warnings: nil,
            license: LicenseResponse(
                object: "license", key: "STORAGE-KEY-0001", status: "active", startsAt: nil,
                expiresAt: nil, mode: "hardware_locked", planKey: "pro", seatLimit: 1,
                activeSeats: 1, activeEntitlements: [Entitlement(key: "pro", expiresAt: nil)], metadata: nil,
                product: Product(slug: "storage-app", name: "Storage App")
            ),
            activation: nil
        )
        XCTAssertTrue(sdk.cache.setLicense(License(
            licenseKey: "STORAGE-KEY-0001",
            deviceId: "storage-device-0001",
            activationId: "act-storage-0001",
            activatedAt: Date(),
            lastValidated: Date(),
            validation: validation
        )))
    }

    override func tearDown() {
        MockURLProtocol.reset()
        URLProtocol.unregisterClass(MockURLProtocol.self)
        super.tearDown()
    }

    func testAnUnreadableStoreIsUnknownNotInactiveAndNothingIsPurged() async throws {
        sdk.cache.simulatedReadFailures = [LicenseCache.Key.license]

        XCTAssertNil(sdk.currentLicense())
        XCTAssertTrue(sdk.isLicenseStorageUnavailable)
        guard case .pending = sdk.getStatus() else {
            return XCTFail("an unreadable store must not look inactive, got \(sdk.getStatus())")
        }
        XCTAssertTrue(sdk.stateSnapshot().licenseStorageUnavailable)

        do {
            try await sdk.heartbeat()
            XCTFail("expected a storage error")
        } catch let error as LicenseSeatError {
            XCTAssertEqual(error, .cacheError)
            XCTAssertEqual(LicenseSeatFailure(error).category, .storage)
            XCTAssertFalse(LicenseSeatFailure(error).isTerminal)
        }
        do {
            try await sdk.deactivate()
            XCTFail("expected a storage error")
        } catch let error as LicenseSeatError {
            XCTAssertEqual(error, .cacheError)
        }
        let restore = await sdk.restoreLicense()
        XCTAssertFalse(restore.restored)
        XCTAssertEqual(restore.error as? LicenseSeatError, .cacheError)

        // The Keychain unlocks: the activation is still there.
        sdk.cache.simulatedReadFailures = []
        XCTAssertEqual(sdk.currentLicense()?.licenseKey, "STORAGE-KEY-0001")
        XCTAssertFalse(sdk.isLicenseStorageUnavailable)
        guard case .active = sdk.getStatus() else {
            return XCTFail("expected the activation back, got \(sdk.getStatus())")
        }
    }

    func testActivationOverAnUnreadableStoreSendsNothingAndKeepsTheActivation() async throws {
        var requests: [String] = []
        MockURLProtocol.requestHandler = { request in
            requests.append(request.url?.path ?? "")
            throw URLError(.notConnectedToInternet)
        }
        let before = try XCTUnwrap(sdk.cache.getLicense())
        var activationErrors = 0
        let subscription = sdk.on(.activationError) { _ in activationErrors += 1 }
        defer { subscription.cancel() }
        sdk.cache.simulatedReadFailures = [LicenseCache.Key.license]

        do {
            _ = try await sdk.activate(licenseKey: "STORAGE-KEY-0002")
            XCTFail("expected a storage error")
        } catch let error as LicenseSeatError {
            XCTAssertEqual(error, .cacheError)
        }

        let deadline = Date().addingTimeInterval(5)
        while activationErrors == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(activationErrors, 1)
        XCTAssertEqual(requests.filter { $0.hasSuffix("/activate") }, [], "no activation request")
        // GET /health is the parameterless connectivity probe. MockURLProtocol's
        // handler is process-global, so a probe from another test's still-
        // polling SDK instance can land here; it carries no license data.
        let licenseRequests = requests.filter { !$0.hasSuffix("/health") }
        XCTAssertTrue(licenseRequests.isEmpty, "no license request at all: \(requests)")
        sdk.cache.simulatedReadFailures = []
        let after = try XCTUnwrap(sdk.cache.getLicense())
        XCTAssertEqual(after.licenseKey, before.licenseKey)
        XCTAssertEqual(after.activationId, before.activationId)
        XCTAssertEqual(after.deviceId, before.deviceId)
    }

    func testLegacyStorageFailureStopsActivationBeforeSendingAndUnlockRecovers() async throws {
        let license = try XCTUnwrap(sdk.cache.getLicense())
        sdk.cache.clearLicense()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let key = try XCTUnwrap(sdk.cache.legacyPrefixed(LicenseCache.Key.license))
        sdk.cache.userDefaults.set(try encoder.encode(license), forKey: key)
        sdk.cache.simulatedLegacyReadFailures = [LicenseCache.Key.license]
        var activations = 0
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/activate") == true { activations += 1 }
            throw URLError(.notConnectedToInternet)
        }

        do {
            _ = try await sdk.activate(licenseKey: "STORAGE-KEY-0002")
            XCTFail("expected unavailable legacy storage")
        } catch let error as LicenseSeatError {
            XCTAssertEqual(error, .cacheError)
        }
        XCTAssertEqual(activations, 0)
        XCTAssertTrue(sdk.stateSnapshot().licenseStorageUnavailable)
        sdk.cache.simulatedLegacyReadFailures = []
        XCTAssertEqual(sdk.cache.getLicense()?.activationId, license.activationId)
        XCTAssertFalse(sdk.isLicenseStorageUnavailable)
    }

    func testSnapshotPreservesStorageFailureWhenTheNextReadUnlocks() {
        sdk.cache.simulatedReadFailureCounts = [LicenseCache.Key.license: 1]
        let snapshot = sdk.stateSnapshot()
        guard case .pending = snapshot.status else { return XCTFail("expected pending") }
        XCTAssertTrue(snapshot.licenseStorageUnavailable)
        XCTAssertTrue(snapshot.activeEntitlements.isEmpty)
        XCTAssertFalse(sdk.stateSnapshot().licenseStorageUnavailable)
    }

    func testAnUnreadableDecisionStoreIsNeverReadAsNoDenial() async throws {
        sdk.cache.simulatedReadFailures = [LicenseCache.Key.authoritativeDenial]
        XCTAssertTrue(sdk.authoritativeDenialApplies())
        guard case .pending = sdk.getStatus() else { return XCTFail("expected pending") }
        XCTAssertTrue(sdk.stateSnapshot().licenseStorageUnavailable)
        XCTAssertTrue(sdk.stateSnapshot().activeEntitlements.isEmpty)
        sdk.cache.simulatedReadFailures = []
        XCTAssertFalse(sdk.authoritativeDenialApplies())
    }

    func testAnUnreadableWatermarkIsNeverLowered() async throws {
        let high = Date().timeIntervalSince1970
        XCTAssertTrue(sdk.cache.setLastSeenTimestamp(high))

        sdk.cache.simulatedReadFailures = [LicenseCache.Key.lastSeenTimestamp]
        XCTAssertFalse(sdk.cache.setLastSeenTimestamp(high - 3_600))
        sdk.cache.simulatedReadFailures = []

        XCTAssertEqual(try XCTUnwrap(sdk.cache.getLastSeenTimestamp()), high, accuracy: 0.001)
    }

    func testLaunchWithAnUnreadableStoreReportsItAndKeepsTheActivation() async throws {
        sdk.shutdown()
        sdk = makeSDK()
        // Before the initialization task runs on the main actor.
        sdk.cache.simulatedReadFailures = [LicenseCache.Key.license]
        var events: [String] = []
        let subscription = sdk.on(.licenseStorageUnavailable) { _ in events.append("unavailable") }
        defer { subscription.cancel() }

        await sdk.waitForInitialization()
        let deadline = Date().addingTimeInterval(5)
        while events.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(events, ["unavailable"])
        sdk.cache.simulatedReadFailures = []
        XCTAssertEqual(sdk.currentLicense()?.licenseKey, "STORAGE-KEY-0001")
    }
}

extension StorageReadFailureTests {
    func testFailedKeyListReadNeverOverwritesEarlierEntries() {
        let first = Data(repeating: 1, count: 32).base64EncodedString()
        let second = Data(repeating: 2, count: 32).base64EncodedString()
        XCTAssertTrue(sdk.cache.setPublicKey("first", first))
        sdk.cache.simulatedReadFailureCounts = [LicenseCache.Key.publicKeys: 1]
        XCTAssertFalse(sdk.cache.setPublicKey("second", second))
        XCTAssertTrue(sdk.cache.getPublicKey("first") == first)
        XCTAssertTrue(sdk.cache.getPublicKey("second") == nil)
        XCTAssertTrue(sdk.cache.setPublicKey("second", second))
        XCTAssertTrue(sdk.cache.getPublicKey("first") == first)
        XCTAssertTrue(sdk.cache.getPublicKey("second") == second)
    }

    func testOfflineVerificationDistinguishesUnavailableAndMissingStorage() async {
        for key in [LicenseCache.Key.machineFile, LicenseCache.Key.offlineToken] {
            sdk.cache.simulatedReadFailureCounts = [key: 1]
            let result = await sdk.verifyCachedOffline()
            XCTAssertFalse(result.valid)
            XCTAssertEqual(result.code, "cache_error", key)
            let unlocked = await sdk.verifyCachedOffline()
            XCTAssertEqual(unlocked.code, "no_offline_token", key)
        }
    }

    func testColdStartDoesNotPersistAReadFailureAsAnInvalidLicense() async throws {
        let saved = try XCTUnwrap(sdk.currentLicense())
        for key in [LicenseCache.Key.machineFile, LicenseCache.Key.offlineToken] {
            sdk.shutdown()
            sdk = makeSDK()
            sdk.cache.simulatedReadFailures = [key]
            let unreadable = expectation(description: "Reports the protected item, without its value")
            let subscription = sdk.on(.licenseStorageUnavailable) { data in
                XCTAssertTrue(data as? [String: String] == ["key": key])
                unreadable.fulfill()
            }
            defer { subscription.cancel() }
            await sdk.waitForInitialization()
            await assertFulfillment(of: [unreadable], timeout: 2)
            let snapshot = sdk.stateSnapshot()
            if case .pending = snapshot.status {} else { XCTFail("Expected pending for \(key)") }
            XCTAssertTrue(snapshot.licenseStorageUnavailable, key)
            XCTAssertTrue(snapshot.activeEntitlements.isEmpty, key)
            XCTAssertNil(sdk.currentTrustedLicense, key)
            XCTAssertEqual(sdk.currentLicense()?.validation?.valid, true, key)
            sdk.cache.simulatedReadFailures = []
            XCTAssertEqual(sdk.currentLicense()?.activationId, saved.activationId, key)
            // Confirm another launch reads the saved decision without a phantom denial.
            sdk.shutdown()
            sdk = makeSDK()
            await sdk.waitForInitialization()
            guard case .active = sdk.getStatus() else { return XCTFail("Expected recovery after unlock for \(key)") }
        }
    }
}

// The mock sees other SDKs' connectivity probes on Linux. Count only
// operations for this test product, without retaining any request payloads.
private final class StorageRequests {
    private let lock = NSLock()
    private var operations = 0

    func record(_ request: URLRequest) {
        guard let path = request.url?.path, path.contains("/products/storage-app/") else { return }
        lock.lock()
        defer { lock.unlock() }
        operations += 1
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return operations
    }
}

extension StorageReadFailureTests {
    private enum Entry: CaseIterable {
        case activate, validate, checkout, heartbeat, deactivate, sync, verify, status, snapshot, entitlement, restore
    }

    private func refuseRequests() -> StorageRequests {
        let requests = StorageRequests()
        MockURLProtocol.requestHandler = { request in
            requests.record(request)
            throw URLError(.notConnectedToInternet)
        }
        return requests
    }

    func testEveryProtectedItemPreservesItsBytesAcrossReadWriteAndLegacyFailures() throws {
        let cache = LicenseCache(prefix: "isolated_\(UUID().uuidString)_")
        let current = Data("current".utf8)
        let previous = Data("previous".utf8)
        let keys = LicenseCache.Key.clearedOnReset + [LicenseCache.Key.lastSeenTimestamp]
        XCTAssertEqual(Set(keys).count, 6)
        for key in keys {
            let legacy = try XCTUnwrap(cache.legacyPrefixed(key))
            defer {
                cache.deleteProtectedData(forKey: key)
                cache.removeLegacyData(forKey: key)
            }
            XCTAssertTrue(cache.storeProtectedData(current, forKey: key), key)
            cache.userDefaults.set(previous, forKey: legacy)
            cache.simulatedReadFailures = [key]
            XCTAssertNil(cache.protectedData(forKey: key), key)
            XCTAssertEqual(cache.failedReadKeys, [key], key)
            cache.simulatedReadFailures = []
            cache.simulatedReadFailureCounts = [key: 1]
            XCTAssertNil(cache.protectedData(forKey: key), key)
            XCTAssertEqual(cache.protectedData(forKey: key), current, key)
            XCTAssertTrue(cache.failedReadKeys.isEmpty, key)
            cache.simulatedWriteFailures = [key]
            XCTAssertFalse(cache.storeProtectedData(previous, forKey: key), key)
            XCTAssertEqual(cache.protectedData(forKey: key), current, key)

            cache.deleteProtectedData(forKey: key)
            cache.simulatedLegacyReadFailures = [key]
            XCTAssertNil(cache.protectedData(forKey: key), key)
            XCTAssertEqual(cache.failedReadKeys, [key], key)
            XCTAssertEqual(cache.userDefaults.data(forKey: legacy), previous, key)
            cache.simulatedLegacyReadFailures = []
            // A failed migration must leave the readable fallback intact.
            XCTAssertEqual(cache.protectedData(forKey: key), previous, key)
            XCTAssertTrue(cache.failedReadKeys.isEmpty, key)
            XCTAssertEqual(cache.userDefaults.data(forKey: legacy), previous, key)
            cache.simulatedWriteFailures = []
            XCTAssertEqual(cache.protectedData(forKey: key), previous, key)
            XCTAssertNil(cache.userDefaults.object(forKey: legacy), key)
            XCTAssertEqual(cache.readProtectedData(forKey: key), previous, key)
        }
    }

    func testActivationReadMatrixForCurrentLegacyAndMidOperationUnlock() async throws {
        let key = LicenseCache.Key.license
        let expected = try XCTUnwrap(sdk.currentLicense()?.activationId)
        let oldKey = try XCTUnwrap(sdk.cache.legacyPrefixed(key))
        let requests = refuseRequests()
        for entry in Entry.allCases {
            for mode in ["locked", "unlock", "legacy"] {
                let label = "\(entry): \(mode)"
                if mode == "legacy" {
                    let bytes = try XCTUnwrap(sdk.cache.readProtectedData(forKey: key))
                    sdk.cache.deleteProtectedData(forKey: key)
                    sdk.cache.userDefaults.set(bytes, forKey: oldKey)
                    sdk.cache.simulatedLegacyReadFailures = [key]
                } else if mode == "unlock" {
                    sdk.cache.simulatedReadFailureCounts = [key: 1]
                } else {
                    sdk.cache.simulatedReadFailures = [key]
                }
                await checkLocked(entry, label: label)
                XCTAssertEqual(requests.count, 0, label)
                sdk.cache.simulatedReadFailures = []
                sdk.cache.simulatedLegacyReadFailures = []
                XCTAssertTrue(sdk.currentLicense()?.activationId == expected, label)
                XCTAssertFalse(sdk.isLicenseStorageUnavailable, label)
                XCTAssertNil(sdk.cache.userDefaults.object(forKey: oldKey), label)
                guard case .active = sdk.getStatus() else { return XCTFail("Did not recover \(label)") }
            }
        }
    }

    private func checkLocked(_ entry: Entry, label: String) async {
        let license = "STORAGE-KEY-0001"
        do {
            switch entry {
            case .activate: _ = try await sdk.activate(licenseKey: license)
            case .validate: _ = try await sdk.validate(licenseKey: license)
            case .checkout: _ = try await sdk.checkoutMachineFile(licenseKey: license)
            case .heartbeat: try await sdk.heartbeat()
            case .deactivate: try await sdk.deactivate()
            case .sync:
                await sdk.syncOfflineAssets()
                XCTAssertTrue(sdk.isLicenseStorageUnavailable, label)
                return
            case .verify:
                let result = await sdk.verifyCachedOffline()
                XCTAssertFalse(result.valid, label)
                XCTAssertEqual(result.code, "cache_error", label)
                XCTAssertTrue(result.license.key.isEmpty, label)
                return
            case .status:
                guard case .pending = sdk.getStatus() else { return XCTFail(label) }
                return
            case .snapshot:
                let snapshot = sdk.stateSnapshot()
                XCTAssertTrue(snapshot.licenseStorageUnavailable, label)
                XCTAssertNil(snapshot.license, label)
                XCTAssertNil(snapshot.validation, label)
                XCTAssertNil(snapshot.trustedSource, label)
                XCTAssertTrue(snapshot.activeEntitlements.isEmpty, label)
                guard case .pending = snapshot.status else { return XCTFail(label) }
                return
            case .entitlement:
                XCTAssertFalse(sdk.checkEntitlement("pro").active, label)
                XCTAssertTrue(sdk.isLicenseStorageUnavailable, label)
                return
            case .restore:
                let result = await sdk.restoreLicense()
                XCTAssertFalse(result.restored, label)
                XCTAssertNil(result.license, label)
                XCTAssertEqual(result.error as? LicenseSeatError, .cacheError, label)
                guard case .pending = result.status else { return XCTFail(label) }
                return
            }
            XCTFail("Expected storage error \(label)")
        } catch {
            XCTAssertEqual(error as? LicenseSeatError, .cacheError, label)
        }
    }

    func testScheduledChecksWaitForStorageAndResumeAfterUnlock() async throws {
        let saved = try XCTUnwrap(sdk.currentLicense())
        sdk.shutdown()
        sdk.cache.clearLicense()
        sdk = makeSDK(interval: 0.02)
        await sdk.waitForInitialization()
        defer { sdk.shutdown() }
        XCTAssertTrue(sdk.cache.setLicense(saved))
        let requests = refuseRequests()
        let key = LicenseCache.Key.license
        for operation in ["automatic", "heartbeat", "offline"] {
            sdk.cache.simulatedReadFailureCounts = [key: Int.max]
            switch operation {
            case "automatic": sdk.startAutoValidation(licenseKey: saved.licenseKey)
            case "heartbeat": sdk.startHeartbeat()
            default:
                sdk.scheduleOfflineRefresh()
                let timer = try XCTUnwrap(sdk.offlineRefreshTimer)
                timer.fire()
            }
            let deadline = Date().addingTimeInterval(5)
            while sdk.cache.simulatedReadFailureCounts[key] == Int.max, Date() < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            sdk.stopAutoValidation()
            sdk.stopHeartbeat()
            sdk.stopOfflineRefresh()
            XCTAssertLessThan(sdk.cache.simulatedReadFailureCounts[key] ?? Int.max, Int.max, operation)
            XCTAssertEqual(requests.count, 0, operation)
            sdk.cache.simulatedReadFailureCounts = [:]
            XCTAssertEqual(sdk.currentLicense()?.activationId, saved.activationId, operation)
        }
        do { try await sdk.heartbeat() } catch { XCTAssertNotEqual(error as? LicenseSeatError, .cacheError) }
        XCTAssertEqual(requests.count, 1)
    }
}

extension StorageReadFailureTests {
    private func acceptValidation() throws -> StorageRequests {
        let response = try sdk.cache.licenseEncoder.encode(XCTUnwrap(sdk.currentLicense()?.validation))
        let requests = StorageRequests()
        MockURLProtocol.requestHandler = { request in
            requests.record(request)
            guard let url = request.url, url.path.hasSuffix("/validate"),
                  let status = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"]) else {
                throw URLError(.notConnectedToInternet)
            }
            return (status, response)
        }
        return requests
    }

    func testStatelessValidationStillWorksWhenTheActivationIsActuallyAbsent() async throws {
        let requests = try acceptValidation()
        sdk.cache.clearLicense()
        let result = try await sdk.validate(licenseKey: "STORAGE-KEY-0001")
        XCTAssertTrue(result.valid)
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(sdk.currentLicense())
        XCTAssertFalse(sdk.isLicenseStorageUnavailable)
    }

    func testAnUnlockedRestoreCanRecoverAgainAfterAnotherLock() async throws {
        let requests = try acceptValidation()
        let key = LicenseCache.Key.license
        for _ in 0..<2 {
            sdk.cache.simulatedReadFailureCounts = [key: 1]
            let failed = await sdk.restoreLicense()
            XCTAssertFalse(failed.restored)
            XCTAssertNil(failed.license)
            XCTAssertEqual(failed.error as? LicenseSeatError, .cacheError)
            guard case .pending = failed.status else { return XCTFail("Expected pending") }

            let restored = await sdk.restoreLicense()
            XCTAssertTrue(restored.restored)
            XCTAssertNil(restored.error)
            XCTAssertTrue(sdk.checkEntitlement("pro").active)
        }
        // The second successful restore reuses this process's established state.
        XCTAssertEqual(requests.count, 1)
    }

    #if canImport(Combine)
    func testStorageEventReachesStatusEntitlementAndObservableStoreThenRecovers() async throws {
        let requests = try acceptValidation()
        sdk.shutdown()
        let store = LicenseSeatStore(config: sdk.config, urlSession: Self.makeMockedSession())
        sdk = try XCTUnwrap(store.seat)
        sdk.cache.simulatedReadFailures = [LicenseCache.Key.license]
        let event = expectation(description: "typed storage event")
        let pending = expectation(description: "pending license")
        let blocked = expectation(description: "entitlement removed")
        let mirror = expectation(description: "store mirrors pending")
        let active = expectation(description: "license active again")
        let granted = expectation(description: "entitlement restored")
        var sinks = Set<AnyCancellable>()
        sdk.eventPublisher(for: .licenseStorageUnavailable).first()
            .sink { _ in event.fulfill() }.store(in: &sinks)
        sdk.statusPublisher.sink { status in
            switch status {
            case .pending: pending.fulfill()
            case .active: active.fulfill()
            default: XCTFail("Unexpected license state")
            }
        }.store(in: &sinks)
        sdk.entitlementPublisher(for: "pro").sink { state in
            if state.active { granted.fulfill() } else { blocked.fulfill() }
        }.store(in: &sinks)
        store.$status.dropFirst().first { if case .pending = $0 { return true }; return false }
            .sink { _ in mirror.fulfill() }.store(in: &sinks)
        defer { sinks.removeAll() }
        await sdk.waitForInitialization()
        await assertFulfillment(of: [event, pending, blocked, mirror], timeout: 5)
        XCTAssertEqual(requests.count, 0)
        sdk.cache.simulatedReadFailures = []
        try await store.validate(licenseKey: "STORAGE-KEY-0001")
        await assertFulfillment(of: [active, granted], timeout: 5)
        guard case .active = store.status else { return XCTFail("Expected active after unlock") }
        XCTAssertEqual(requests.count, 1)
    }
    #endif
}

extension StorageReadFailureTests {
    func testPreviousTransientFailureOnDiskDoesNotLookLikeARefusal() throws {
        for code in ["cache_error", "license_storage_unavailable"] {
            let previous = sdk.makeOfflineValidationResponse(valid: false, code: code)
            XCTAssertTrue(sdk.cache.updateValidation(previous, markValidatedOnline: false))
            let snapshot = sdk.stateSnapshot()
            guard case .pending = snapshot.status else { return XCTFail("Expected pending for \(code)") }
            XCTAssertTrue(snapshot.licenseStorageUnavailable)
            XCTAssertTrue(snapshot.activeEntitlements.isEmpty)
        }
    }

    func testOnlineValidationDoesNotDiscardOtherVersionsDuringAnUnavailableDecisionRead() async throws {
        let saved = try XCTUnwrap(sdk.currentLicense())
        let requests = try acceptValidation()
        var previous = AuthoritativeDecisionRecord(for: saved)
        previous.deniedVersions = ["9000.0.0"]
        XCTAssertTrue(sdk.cache.setAuthoritativeDenial(previous))
        sdk.cache.simulatedReadFailureCounts = [LicenseCache.Key.authoritativeDenial: 1]
        let result = try await sdk.validate(licenseKey: saved.licenseKey)
        XCTAssertTrue(result.valid)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(sdk.cache.getAuthoritativeDenial() == previous)
    }

    func testUnavailableDecisionReadPreservesOtherVersions() throws {
        let saved = try XCTUnwrap(sdk.currentLicense())
        var previous = AuthoritativeDecisionRecord(for: saved)
        previous.deniedVersions = ["9000.0.0"]
        let key = LicenseCache.Key.authoritativeDenial
        XCTAssertTrue(sdk.cache.setAuthoritativeDenial(previous))
        sdk.cache.simulatedReadFailureCounts = [key: 1]
        XCTAssertFalse(sdk.recordOnlineAcceptance(for: saved))
        XCTAssertTrue(sdk.cache.getAuthoritativeDenial() == previous)
        XCTAssertTrue(sdk.recordOnlineAcceptance(for: saved))
        XCTAssertEqual(sdk.cache.getAuthoritativeDenial()?.deniedVersions, previous.deniedVersions)

        sdk.authoritativeDenial = nil
        sdk.cache.simulatedReadFailureCounts = [key: 1]
        XCTAssertFalse(sdk.recordAuthoritativeDenial(
            code: "not_entitled", message: nil, ceiling: nil, for: saved
        ))
        XCTAssertEqual(sdk.authoritativeRefusal()?.code, "not_entitled")
        XCTAssertEqual(sdk.cache.getAuthoritativeDenial()?.deniedVersions, previous.deniedVersions)
        // The next successful write still has to preserve the earlier record.
        XCTAssertTrue(sdk.recordOnlineAcceptance(for: saved))
        XCTAssertEqual(sdk.cache.getAuthoritativeDenial()?.deniedVersions, previous.deniedVersions)
    }
}

extension StorageReadFailureTests {
    private func lockAfter(_ successfulReads: Int) {
        sdk.cache.simulatedReadFailureDelays = [LicenseCache.Key.license: successfulReads]
        sdk.cache.simulatedReadFailureCounts = [LicenseCache.Key.license: 1]
    }

    func testASecondActivationReadCannotHideASavedRefusal() throws {
        let saved = try XCTUnwrap(sdk.currentLicense())
        var previous = AuthoritativeDecisionRecord(for: saved)
        previous.denial = .init(code: "not_entitled", message: nil)
        XCTAssertTrue(sdk.cache.setAuthoritativeDenial(previous))
        lockAfter(1)
        if case .invalid = sdk.getStatus() {} else { XCTFail("Expected saved refusal") }
        if case .pending = sdk.getStatus() {} else { XCTFail("Expected subsequent lock") }
        guard case .invalid = sdk.getStatus() else { return XCTFail("Expected refusal on unlock") }

        lockAfter(1)
        XCTAssertFalse(sdk.checkEntitlement("pro").active)
        XCTAssertFalse(sdk.checkEntitlement("pro").active)
        XCTAssertTrue(sdk.isLicenseStorageUnavailable)
        XCTAssertFalse(sdk.checkEntitlement("pro").active)
        XCTAssertFalse(sdk.isLicenseStorageUnavailable)
    }

    func testSnapshotCannotMixActiveAndUnavailableObservations() async throws {
        let requests = try acceptValidation()
        let established = await sdk.restoreLicense()
        XCTAssertTrue(established.restored)
        // Before the fix a lock on the third read returned an active
        // snapshot with a missing license. Restore did the same on read six.
        for delay in [2, 1, 3] {
            lockAfter(delay)
            for _ in 0..<delay {
                let snapshot = sdk.stateSnapshot()
                guard case .active = snapshot.status else { return XCTFail("Unexpected locked snapshot") }
                XCTAssertFalse(snapshot.licenseStorageUnavailable)
                XCTAssertNotNil(snapshot.license)
                XCTAssertEqual(snapshot.validation?.valid, true)
                XCTAssertEqual(snapshot.trustedSource, .onlineResponse)
            }
            let locked = sdk.stateSnapshot()
            guard case .pending = locked.status else { return XCTFail("Expected lock after \(delay) snapshots") }
            XCTAssertTrue(locked.licenseStorageUnavailable)
            XCTAssertTrue(locked.license == nil && locked.validation == nil && locked.trustedSource == nil)
            XCTAssertTrue(locked.activeEntitlements.isEmpty)
            guard case .active = sdk.stateSnapshot().status else { return XCTFail("Expected unlocked snapshot") }
        }
        XCTAssertEqual(requests.count, 1)
    }

    func testPostValidationRelockReturnsPendingThenRecovers() async throws {
        let requests = try acceptValidation()
        let key = LicenseCache.Key.license
        // Measure the real operation rather than tying this to an internal
        // number of validation reads. Then lock on its last observation.
        sdk.cache.simulatedReadFailureDelays = [key: Int.max]
        let first = await sdk.restoreLicense()
        XCTAssertTrue(first.restored)
        let reads = Int.max - (sdk.cache.simulatedReadFailureDelays[key] ?? Int.max)
        guard reads > 1 else { return XCTFail("Expected a fresh read after validation") }
        sdk.shutdown()
        sdk = makeSDK()
        await sdk.waitForInitialization()
        lockAfter(reads - 1)
        let locked = await sdk.restoreLicense()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(sdk.cache.simulatedReadFailureCounts[key], 0)
        XCTAssertFalse(locked.restored)
        XCTAssertTrue(locked.license == nil && locked.validation == nil)
        XCTAssertEqual(locked.error as? LicenseSeatError, .cacheError)
        guard case .pending = locked.status else { return XCTFail("Expected pending after validation") }
        let unlocked = await sdk.restoreLicense()
        XCTAssertTrue(unlocked.restored)
        XCTAssertEqual(requests.count, 2)
    }

    func testSettledRestoreUsesOneActivationReadAndRecoversAfterRelock() async throws {
        let requests = try acceptValidation()
        let established = await sdk.restoreLicense()
        XCTAssertTrue(established.restored)
        for delay in [5, 1, 2, 3, 4, 6] {
            lockAfter(delay)
            for _ in 0..<delay {
                let active = await sdk.restoreLicense()
                guard case .active = active.status else { return XCTFail("Unexpected locked restore") }
                XCTAssertTrue(active.restored)
                XCTAssertNotNil(active.license)
                XCTAssertEqual(active.validation?.valid, true)
                XCTAssertNil(active.error)
            }
            let locked = await sdk.restoreLicense()
            guard case .pending = locked.status else { return XCTFail("Expected lock after \(delay) restores") }
            XCTAssertFalse(locked.restored)
            XCTAssertTrue(locked.license == nil && locked.validation == nil)
            XCTAssertEqual(locked.error as? LicenseSeatError, .cacheError)
            let unlocked = await sdk.restoreLicense()
            XCTAssertTrue(unlocked.restored)
        }
        XCTAssertEqual(requests.count, 1)
    }
}
