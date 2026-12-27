//
//  AuthoritativeDenialTests.swift
//  LicenseSeatSDKTests
//
//  An explicit refusal of this app version / product / feature must never be
//  overruled by a signed offline grant (under either fallback mode), and must
//  never purge the license or its grant. Rate limits and auth errors stay
//  eligible for `.always` fallback; revocation still purges.
//

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif
@testable import LicenseSeat

@MainActor
final class AuthoritativeDenialTests: LicenseSeatTestCase {
    private static let productSlug = "denial-app"
    private static let licenseKey = "DENIAL-KEY-0001"
    private static let deviceId = "denial-device-0001"
    private static let kid = "denial-kid"

    private var sdk: LicenseSeat!
    private var storagePrefix = ""
    private let signingKey = Curve25519.Signing.PrivateKey()

    nonisolated private static func makeMockedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeSDK(
        mode: LicenseSeatConfig.OfflineFallbackMode = .always,
        appVersion: String = "3.0.1",
        telemetryEnabled: Bool = true,
        softwareVersion: String? = nil
    ) -> LicenseSeat {
        LicenseSeat(
            config: LicenseSeatConfig(
                apiBaseUrl: "https://api.test.com",
                apiKey: "pk_test_denial",
                productSlug: Self.productSlug,
                storagePrefix: storagePrefix,
                deviceIdentifier: Self.deviceId,
                autoValidateInterval: 0,
                heartbeatInterval: 0,
                maxRetries: 0,
                telemetryEnabled: telemetryEnabled,
                softwareVersion: softwareVersion,
                appVersion: appVersion,
                offlineFallbackMode: mode
            ),
            urlSession: Self.makeMockedSession()
        )
    }

    override func setUp() async throws {
        _ = URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        storagePrefix = "authoritative_denial_test_\(UUID().uuidString)_"
        sdk = makeSDK()
        sdk.cache.clear()
        try cacheActivationWithValidGrant()
    }

    override func tearDown() {
        MockURLProtocol.reset()
        URLProtocol.unregisterClass(MockURLProtocol.self)
        super.tearDown()
    }

    // MARK: - Fixtures

    private func cacheActivationWithValidGrant(ageSeconds: Int = 60) throws {
        XCTAssertTrue(sdk.cache.setLicense(License(
            licenseKey: Self.licenseKey,
            deviceId: Self.deviceId,
            activationId: "act-denial-0001",
            activatedAt: Date(),
            lastValidated: Date()
        )))
        let now = Int(Date().timeIntervalSince1970)
        let payload = OfflineTokenResponse.TokenPayload(
            schemaVersion: 1, licenseKey: Self.licenseKey, productSlug: Self.productSlug,
            planKey: "personal", mode: "hardware_locked", seatLimit: 1, deviceId: Self.deviceId,
            iat: now - ageSeconds, exp: now + 30 * 86_400, nbf: now - ageSeconds, licenseExpiresAt: nil,
            kid: Self.kid, entitlements: [], metadata: nil
        )
        let canonical = try CanonicalJSON.stringify(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(payload))
        )
        XCTAssertTrue(sdk.cache.setOfflineToken(OfflineTokenResponse(
            object: "offline_token",
            token: payload,
            signature: .init(
                algorithm: "Ed25519",
                keyId: Self.kid,
                value: Base64URL.encode(try signingKey.signature(for: Data(canonical.utf8)))
            ),
            canonical: canonical
        )))
        XCTAssertTrue(sdk.cache.setPublicKey(
            Self.kid,
            Base64URL.encode(signingKey.publicKey.rawRepresentation)
        ))
    }

    private static func validation(
        valid: Bool,
        code: String?,
        ceiling: String? = "3.0.0"
    ) -> [String: Any] {
        [
            "object": "validation_result",
            "valid": valid,
            "code": code as Any? ?? NSNull(),
            "message": code.map { "Refused: \($0)" } as Any? ?? NSNull(),
            "warnings": NSNull(),
            "license": [
                "object": "license",
                "key": licenseKey,
                "status": "active",
                "starts_at": NSNull(),
                "expires_at": NSNull(),
                "mode": "hardware_locked",
                "plan_key": "personal",
                "seat_limit": 1,
                "active_seats": 1,
                "active_entitlements": ceiling.map { ceiling -> [[String: Any]] in [[
                    "key": "updates", "expires_at": NSNull(),
                    "below_version": ceiling, "metadata": NSNull()
                ]] } ?? [],
                "metadata": NSNull(),
                "product": ["slug": productSlug, "name": "Denial App"]
            ],
            "activation": NSNull()
        ]
    }

    private static func respond(
        _ status: Int,
        _ body: Any
    ) -> (URLRequest) throws -> (HTTPURLResponse, Data) {
        { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                headerFields: ["Content-Type": "application/json"])!,
                try JSONSerialization.data(withJSONObject: body)
            )
        }
    }

    private func assertGrantKept(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(sdk.currentLicense(), "license must be kept", file: file, line: line)
        XCTAssertNotNil(sdk.cache.getOfflineToken(), "offline grant must be kept", file: file, line: line)
    }

    private func assertInvalid(file: StaticString = #filePath, line: UInt = #line) {
        guard case .invalid = sdk.getStatus() else {
            return XCTFail("expected .invalid, got \(sdk.getStatus())", file: file, line: line)
        }
    }

    private func relaunch(
        appVersion: String,
        mode: LicenseSeatConfig.OfflineFallbackMode = .always,
        telemetryEnabled: Bool = true,
        softwareVersion: String? = nil
    ) async {
        sdk.shutdown()
        sdk = makeSDK(mode: mode, appVersion: appVersion, telemetryEnabled: telemetryEnabled,
                      softwareVersion: softwareVersion)
        await sdk.waitForInitialization()
    }

    private func validateOnline(_ body: [String: Any], status: Int = 200) async {
        MockURLProtocol.requestHandler = Self.respond(status, body)
        do { _ = try await sdk.validate(licenseKey: Self.licenseKey) } catch {}
    }

    private func assertNotOfflineValid(_ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        if case .offlineValid = sdk.getStatus() {
            XCTFail("\(label): status is offlineValid", file: file, line: line)
        }
        let explicit = await sdk.verifyCachedOffline()
        XCTAssertFalse(explicit.valid, "\(label): verifyCachedOffline granted", file: file, line: line)
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("\(label): an outage fell back to the grant", file: file, line: line)
        } catch {}
    }

    func testMachineFileRefreshDenialStopsLegacyFallbackAndSurvivesRelaunch() async throws {
        await sdk.waitForInitialization()
        let denied = Self.respond(403, ["error": ["code": "version_not_entitled", "message": "Not covered"]])
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/offline-token") == true {
                XCTFail("An entitlement refusal must stop the legacy fallback")
            }
            guard request.url?.path.hasSuffix("/machine-file") == true else {
                throw URLError(.notConnectedToInternet)
            }
            return try denied(request)
        }
        await sdk.syncOfflineAssets()
        assertGrantKept()
        assertInvalid()
        await assertNotOfflineValid("machine-file refusal")
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("machine-file refusal on relaunch")
    }

    func testLegacyRefreshDenialSurvivesOutageAndRelaunch() async throws {
        await sdk.waitForInitialization()
        let unavailable = Self.respond(503, ["error": ["code": "temporary", "message": "Try later"]])
        let denied = Self.respond(403, ["error": ["code": "not_entitled", "message": "Not covered"]])
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/machine-file") == true {
                return try unavailable(request)
            }
            guard request.url?.path.hasSuffix("/offline-token") == true else {
                throw URLError(.notConnectedToInternet)
            }
            return try denied(request)
        }
        await sdk.syncOfflineAssets()
        assertGrantKept()
        assertInvalid()
        await assertNotOfflineValid("legacy refusal")
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("legacy refusal on relaunch")
    }

    func testShutdownFencesQueuedRefreshAndNetworkChanges() async {
        await sdk.waitForInitialization()
        sdk.shutdown()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.contains("/licenses/") == true {
                XCTFail("A replaced instance may not refresh the shared cache")
            }
            throw URLError(.notConnectedToInternet)
        }
        sdk.handleNetworkStatusChange(isOnline: false)
        sdk.handleNetworkStatusChange(isOnline: true)
        sdk.startOfflineAssetSync()
        await sdk.syncOfflineAssets()
        await sdk.offlineSyncTask?.value
        XCTAssertNil(sdk.offlineSyncTask)
        XCTAssertNil(sdk.currentOfflineSyncRequestID)
    }

    func testExplicitVersionSendsOnlyToGatedEndpointsWithTelemetryOff() throws {
        let config = LicenseSeatConfig(
            telemetryEnabled: false, softwareVersion: "3.2.1", appVersion: "4.1"
        )
        let client = APIClient(config: config, session: Self.makeMockedSession())
        let gated = ["activate", "validate", "heartbeat", "machine-file", "offline-token"]
        for action in gated + ["deactivate"] {
            let url = try XCTUnwrap(URL(string: "https://api.test.com/products/app/licenses/\(action)"))
            let request = try client.makeRequest(
                url: url, method: "POST", body: ["license_key": Self.licenseKey], headers: [:]
            )
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            XCTAssertEqual(body?["software_version"] as? String, gated.contains(action) ? "3.2.1" : nil)
            XCTAssertNil(body?["telemetry"])
        }
    }

    func testInvalidSoftwareVersionFailsBeforeSending() throws {
        let url = try XCTUnwrap(URL(string: "https://api.test.com/products/app/licenses/validate"))
        for version in ["", "a b", "3\n2", "été", String(repeating: "1", count: 65)] {
            let client = APIClient(config: LicenseSeatConfig(softwareVersion: version),
                                   session: Self.makeMockedSession())
            XCTAssertThrowsError(try client.makeRequest(
                url: url, method: "POST", body: ["license_key": Self.licenseKey], headers: [:]
            ))
        }
    }

    func testExplicitVersionAllowsCheckedRecoveryWithTelemetryOff() async throws {
        await relaunch(appVersion: "2.0", telemetryEnabled: false, softwareVersion: "3.0.1")
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled"))
        await assertNotOfflineValid("explicit version above ceiling")
        await relaunch(appVersion: "2.0", telemetryEnabled: false, softwareVersion: "3.0.1")
        await assertNotOfflineValid("explicit version above ceiling after restart")
        await validateOnline(Self.validation(valid: true, code: nil, ceiling: "4.0.0"))
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "2.0", telemetryEnabled: false, softwareVersion: "3.0.1")
        let verified = await sdk.verifyCachedOffline()
        XCTAssertTrue(verified.valid)
    }

    func testNewMinimumDeniesPreviouslyAcceptedVersionDuringOutage() async throws {
        await relaunch(appVersion: "1.0")
        await validateOnline(Self.validation(valid: true, code: nil))
        await relaunch(appVersion: "1.1")
        var refusal = Self.validation(valid: false, code: "version_not_entitled", ceiling: "3.0")
        var license = try XCTUnwrap(refusal["license"] as? [String: Any])
        license["active_entitlements"] = [["key": "updates", "minimum_version": "2", "below_version": "3"]]
        refusal["license"] = license
        await validateOnline(refusal)
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "1.0")
        await assertNotOfflineValid("version below new minimum")
        await relaunch(appVersion: "2.0")
        let verified = await sdk.verifyCachedOffline()
        XCTAssertTrue(verified.valid)
    }

    func testSuccessfulValidationReplacesLicenseMetadataIncludingRemovedKeys() async throws {
        await sdk.waitForInitialization()
        for metadata in [["color": "blue"], ["color": "green"], [:]] {
            var response = Self.validation(valid: true, code: nil)
            var license = try XCTUnwrap(response["license"] as? [String: Any])
            license["metadata"] = metadata
            response["license"] = license
            MockURLProtocol.requestHandler = Self.respond(200, response)
            let result = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTAssertTrue(result.valid)
            XCTAssertEqual(result.license.metadata?["color"]?.value as? String, metadata["color"])
            XCTAssertEqual(sdk.currentLicense()?.metadata?["color"]?.value as? String, metadata["color"])
        }
    }

    func testFrequentRelaunchRefreshesStaleGrantOnlyAfterOnlineValidation() async throws {
        await sdk.waitForInitialization()
        try cacheActivationWithValidGrant(ageSeconds: 48 * 3600)
        await relaunch(appVersion: "3.0.1")
        XCTAssertNil(sdk.lastStaleRefresh)
        let validation = Self.respond(200, Self.validation(valid: true, code: nil, ceiling: nil))
        let refused = Self.respond(403, ["error": ["code": "not_entitled", "message": "No offline grant"]])
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/validate") == true { return try validation(request) }
            if request.url?.path.hasSuffix("/machine-file") == true { return try refused(request) }
            throw URLError(.notConnectedToInternet)
        }
        let online = try await sdk.validate(licenseKey: Self.licenseKey)
        XCTAssertTrue(online.valid)
        let refresh = try XCTUnwrap(sdk.offlineSyncTask)
        await refresh.value
        XCTAssertNotNil(sdk.lastStaleRefresh)
        assertInvalid()
        await assertNotOfflineValid("the stale refresh refusal must be honored")
    }

    func testFreshGrantDoesNotTriggerAnExtraCheckout() async throws {
        await sdk.waitForInitialization()
        await validateOnline(Self.validation(valid: true, code: nil))
        XCTAssertNil(sdk.lastStaleRefresh)
        XCTAssertNil(sdk.offlineSyncTask)
    }

    // MARK: - Round 3 (Astra on #26, de86c5b)

    func testAnOnlineAcceptanceOfAnOlderVersionKeepsTheNewerVersionsDenial() async throws {
        // R2-1: deny 3.0.1, accept 2.9.0 online, relaunch 3.0.1 offline.
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled"))
        await relaunch(appVersion: "2.9.0")
        await validateOnline(Self.validation(valid: true, code: nil))
        XCTAssertTrue(sdk.checkEntitlement("updates").active)

        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("3.0.1 after an online acceptance of 2.9.0")
    }

    func testALaterDenialOutranksAnEarlierAcceptance() async throws {
        // R2-2: accept 3.0.1, deny 3.0.1, deny 4.0.0 -> 3.0.1 stays denied.
        await validateOnline(Self.validation(valid: true, code: nil, ceiling: nil))
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled"))
        await relaunch(appVersion: "4.0.0")
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled"))
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("3.0.1 after successive denials")

        // And a fresh restrictive ceiling outranks an older acceptance of a
        // version it no longer covers.
        sdk.shutdown()
        storagePrefix = "authoritative_denial_test_\(UUID().uuidString)_"
        sdk = makeSDK(appVersion: "3.5.0")
        try cacheActivationWithValidGrant()
        await validateOnline(Self.validation(valid: true, code: nil, ceiling: "4.0.0"))
        await relaunch(appVersion: "3.6.0")
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled", ceiling: "3.0.0"))
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "3.5.0")
        await assertNotOfflineValid("3.5.0 above the fresh 3.0.0 ceiling")
    }

    func testAnUncheckedVersionIsNeverAccepted() async throws {
        // R2-3: with telemetry off no version is submitted, so an online
        // success says nothing about 3.0.1.
        await validateOnline(Self.validation(valid: false, code: "version_not_entitled"))
        await relaunch(appVersion: "3.0.1", telemetryEnabled: false)
        await validateOnline(Self.validation(valid: true, code: nil))
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("3.0.1 after a telemetry-off success")
    }

    func testAFailedDecisionWriteStillRefusesAfterRelaunch() async throws {
        // R2-4: only the decision record write fails; the validation is saved.
        sdk.cache.simulatedWriteFailures = [LicenseCache.Key.authoritativeDenial]
        await validateOnline(Self.validation(valid: false, code: "not_entitled"))
        sdk.cache.simulatedWriteFailures = []

        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("relaunch after a partial write")
        assertGrantKept()
    }

    #if canImport(Combine)
    func testStatusSubscribersSeeADenialEvenWhenSavingItFails() async throws {
        // R2-5: background validation, writes failing, existing subscriber.
        await validateOnline(Self.validation(valid: true, code: nil))
        var statuses: [LicenseStatus] = []
        let subscription = sdk.statusPublisher.sink { statuses.append($0) }
        defer { subscription.cancel() }
        sdk.cache.simulatedWriteFailures = [LicenseCache.Key.authoritativeDenial, LicenseCache.Key.license]

        await validateOnline(Self.validation(valid: false, code: "not_entitled"))

        let deadline = Date().addingTimeInterval(5)
        while !statuses.contains(where: { if case .invalid = $0 { return true } else { return false } }),
              Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(statuses.contains { if case .invalid = $0 { return true } else { return false } },
                      "subscribers kept a granting status: \(statuses)")
    }
    #endif

    func testADelayedRefusalOfASupersededReactivationIsIgnored() async throws {
        // R2-6: re-activation A's refusal arrives after re-activation B succeeded.
        #if canImport(Darwin)
        MockURLProtocol.deliversAsynchronously = true
        let firstStarted = expectation(description: "first activation started")
        firstStarted.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        let counter = RequestCounter()
        let success = try JSONSerialization.data(withJSONObject: [
            "object": "activation", "id": "act-denial-0001", "fingerprint": Self.deviceId,
            "device_name": "Test Device", "license_key": Self.licenseKey,
            "activated_at": ISO8601DateFormatter().string(from: Date()),
            "deactivated_at": NSNull(), "ip_address": "127.0.0.1", "metadata": NSNull(),
            "license": (Self.validation(valid: true, code: nil)["license"] as Any)
        ] as [String: Any])
        let refusal = try JSONSerialization.data(withJSONObject: [
            "error": ["code": "version_not_entitled", "message": "Not covered"]
        ])
        MockURLProtocol.requestHandler = { request in
            guard request.url?.path.hasSuffix("/activate") == true else {
                throw URLError(.notConnectedToInternet)
            }
            if counter.next() == 1 {
                firstStarted.fulfill()
                release.wait()
                return (HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil,
                                        headerFields: ["Content-Type": "application/json"])!, refusal)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil,
                                    headerFields: ["Content-Type": "application/json"])!, success)
        }

        let first = Task { try? await self.sdk.activate(licenseKey: Self.licenseKey) }
        await assertFulfillment(of: [firstStarted], timeout: 5)
        _ = try await sdk.activate(licenseKey: Self.licenseKey)
        release.signal()
        _ = await first.value

        XCTAssertFalse(sdk.authoritativeDenialApplies(), "a superseded refusal must not land")
        guard case .active = sdk.getStatus() else {
            return XCTFail("the newer success must stand, got \(sdk.getStatus())")
        }
        #else
        throw XCTSkip("needs MockURLProtocol.deliversAsynchronously (Darwin)")
        #endif
    }

    func testTheVersionParserMatchesTheServer() async {
        // R2-7: padding then strict rules, as Semver.parse_lenient does.
        XCTAssertNil(LicenseSeat.serverCoreVersion("02"))
        XCTAssertNil(LicenseSeat.serverCoreVersion("2.09"))
        XCTAssertNil(LicenseSeat.serverCoreVersion("01.2.3"))
        XCTAssertEqual(LicenseSeat.serverCoreVersion("2"), [2, 0, 0])
        XCTAssertEqual(LicenseSeat.serverCoreVersion("2.10"), [2, 10, 0])
        XCTAssertEqual(LicenseSeat.serverCoreVersion("v3.0.1-beta.1+build.5"), [3, 0, 1])
        XCTAssertEqual(LicenseSeat.serverCoreVersion(" 3.0 "), [3, 0, 0])
    }

    // MARK: - Round 2 (Astra on #26)

    func testRollbackThenUpgradeOfflineStaysDenied() async throws {
        // F1: the rollback launch must not erase the denial.
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "version_not_entitled"))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)

        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        await relaunch(appVersion: "2.9.0")
        guard case .offlineValid = sdk.getStatus() else {
            return XCTFail("the covered rollback must work offline, got \(sdk.getStatus())")
        }

        await relaunch(appVersion: "3.0.1")
        await assertNotOfflineValid("3.0.1 after rollback")
        assertGrantKept()
    }

    func testALeadingVOnTheDeniedVersionIsNotARollback() async throws {
        // F2: the server strips a leading "v"; "v3.0.1" is the refused version.
        await relaunch(appVersion: "v3.0.1")
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "version_not_entitled"))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)

        await assertNotOfflineValid("same process")
        await relaunch(appVersion: "v3.0.1")
        await assertNotOfflineValid("relaunch")
        XCTAssertEqual(LicenseSeat.serverCoreVersion("v3.0.1"), [3, 0, 1])
        XCTAssertEqual(LicenseSeat.serverCoreVersion(" 3 "), [3, 0, 0])
        XCTAssertNil(LicenseSeat.serverCoreVersion("3.0.99999999999999999999"))
        XCTAssertNil(LicenseSeat.serverCoreVersion("V3.0.1"))
    }

    func testARefusedReactivationIsRecordedAndARevokedOnePurges() async throws {
        // F3: activate's refusals are decisions about the cached activation.
        MockURLProtocol.requestHandler = Self.respond(403, [
            "error": ["code": "version_not_entitled", "message": "Not covered"]
        ])
        do {
            _ = try await sdk.activate(licenseKey: Self.licenseKey)
            XCTFail("expected the refusal")
        } catch {}
        assertInvalid()
        assertGrantKept()
        await assertNotOfflineValid("after refused re-activation")

        MockURLProtocol.requestHandler = Self.respond(422, [
            "error": ["code": "revoked", "message": "Revoked"]
        ])
        do {
            _ = try await sdk.activate(licenseKey: Self.licenseKey)
            XCTFail("expected the revocation")
        } catch {}
        XCTAssertNil(sdk.currentLicense())
        XCTAssertNil(sdk.cache.getOfflineToken())
    }

    func testAThrownDenialIsNotExemptedByAnOlderCeiling() async throws {
        // F4: cached metadata says < 4.0.0; the server now refuses 3.5.0.
        await relaunch(appVersion: "3.5.0")
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: true, code: nil, ceiling: "4.0.0"))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)

        MockURLProtocol.requestHandler = Self.respond(403, [
            "error": ["code": "version_not_entitled", "message": "Not covered"]
        ])
        do { _ = try await sdk.validate(licenseKey: Self.licenseKey) } catch {}

        await assertNotOfflineValid("3.5.0 with an obsolete 4.0.0 ceiling")
    }

    func testRollingBackToTheLastAcceptedVersionWorksWithoutCeilingEvidence() async throws {
        // F5: thrown denial (no ceiling) and valid:false without an updates
        // entitlement; the version accepted online before is still entitled.
        for thrown in [true, false] {
            sdk.shutdown()
            storagePrefix = "authoritative_denial_test_\(UUID().uuidString)_"
            sdk = makeSDK(appVersion: "2.9.0")
            try cacheActivationWithValidGrant()
            MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: true, code: nil, ceiling: nil))
            _ = try await sdk.validate(licenseKey: Self.licenseKey)

            await relaunch(appVersion: "3.0.1")
            MockURLProtocol.requestHandler = thrown
                ? Self.respond(403, ["error": ["code": "version_not_entitled", "message": "Not covered"]])
                : Self.respond(200, Self.validation(valid: false, code: "version_not_entitled", ceiling: nil))
            do { _ = try await sdk.validate(licenseKey: Self.licenseKey) } catch {}
            await assertNotOfflineValid("3.0.1, thrown=\(thrown)")

            MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
            await relaunch(appVersion: "2.9.0")
            guard case .offlineValid = sdk.getStatus() else {
                return XCTFail("thrown=\(thrown): rollback to 2.9.0 must work offline, got \(sdk.getStatus())")
            }
        }
    }

    func testHeartbeatSeatRefusalSurvivesALaterOutage() async throws {
        MockURLProtocol.requestHandler = Self.respond(422, [
            "error": ["code": "seat_limit_exceeded", "message": "All seats in use"]
        ])
        do {
            try await sdk.heartbeat()
            XCTFail("expected the server refusal")
        } catch let error as APIError {
            XCTAssertTrue(error.isAuthoritativeDenial)
        }
        assertInvalid()
        assertGrantKept()
        await assertNotOfflineValid("heartbeat seat refused")
    }

    func testSeatLimitExceededIsAnAuthoritativeDenial() async throws {
        // F6, both shapes.
        MockURLProtocol.requestHandler = Self.respond(422, [
            "error": ["code": "seat_limit_exceeded", "message": "All seats in use"]
        ])
        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("a seat-limit refusal must not fall back")
        } catch {}
        assertInvalid()
        assertGrantKept()

        sdk.shutdown()
        storagePrefix = "authoritative_denial_test_\(UUID().uuidString)_"
        sdk = makeSDK()
        try cacheActivationWithValidGrant()
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "seat_limit_exceeded"))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        assertGrantKept()
        await assertNotOfflineValid("valid:false seat_limit_exceeded")
    }

    func testAFailedDenialWriteStillRefuses() async throws {
        // F8: neither the denial record nor the validation can be persisted.
        sdk.cache.simulatedWriteFailures = [LicenseCache.Key.authoritativeDenial, LicenseCache.Key.license]
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "not_entitled"))
        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("a failed write must surface")
        } catch {}

        assertInvalid()
        XCTAssertFalse(sdk.checkEntitlement("updates").active)
        await assertNotOfflineValid("unpersisted denial")
    }

    // MARK: - Error-shaped denials

    func testVersionNotEntitledErrorUnderAlwaysDoesNotFallBackAndKeepsTheGrant() async throws {
        MockURLProtocol.requestHandler = Self.respond(403, [
            "error": ["code": "version_not_entitled", "message": "Not covered"]
        ])

        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("an authoritative denial must not be answered by the offline grant")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "version_not_entitled")
            XCTAssertTrue(error.isAuthoritativeDenial)
        }

        assertInvalid()
        assertGrantKept()
        XCTAssertFalse(sdk.checkEntitlement("updates").active)
        XCTAssertEqual(sdk.currentTrustedLicenseSource, .failClosedDenial)
    }

    func testEachThrownEntitlementDenialUnderAlwaysKeepsTheGrantAndDoesNotFallBack() async throws {
        // `not_entitled` is the one the engine throws (403) from validate
        // today; the other two arrive thrown from activate and from other
        // deployments. Each must behave the same.
        for (status, code) in [(403, "not_entitled"), (403, "version_not_entitled"), (422, "product_mismatch")] {
            sdk.shutdown()
            storagePrefix = "authoritative_denial_test_\(UUID().uuidString)_"
            sdk = makeSDK()
            try cacheActivationWithValidGrant()
            MockURLProtocol.requestHandler = Self.respond(status, [
                "error": ["code": code, "message": "Refused"]
            ])

            do {
                _ = try await sdk.validate(licenseKey: Self.licenseKey)
                XCTFail("\(code): the offline grant must not answer an authoritative denial")
            } catch let error as APIError {
                XCTAssertEqual(error.code, code)
            }
            assertInvalid()
            assertGrantKept()
            XCTAssertEqual(sdk.stateSnapshot().validation?.code, code)

            // A later outage must not revive it either.
            MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
            do {
                _ = try await sdk.validate(licenseKey: Self.licenseKey)
                XCTFail("\(code): a persisted denial must block offline fallback")
            } catch {}
            assertInvalid()
        }
    }

    func testDenialCodesBlockFallbackUnderNetworkOnlyToo() async throws {
        sdk.shutdown()
        sdk = makeSDK(mode: .networkOnly)
        MockURLProtocol.requestHandler = Self.respond(501, [
            "error": ["code": "floating_not_implemented", "message": "Not implemented"]
        ])

        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("expected the denial to be thrown")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "floating_not_implemented")
        }
        assertInvalid()
        assertGrantKept()
    }

    // MARK: - valid:false denials (what the engine's validate returns)

    func testValidFalseDenialKeepsTheGrantAndLaterOutagesCannotOverruleIt() async throws {
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "version_not_entitled"))

        let result = try await sdk.validate(licenseKey: Self.licenseKey)
        XCTAssertFalse(result.valid)
        assertInvalid()
        assertGrantKept()

        // The network goes away; `.always` would previously have revived the
        // denied version from the offline grant.
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("the persisted denial must block offline fallback")
        } catch {}
        assertInvalid()
        let explicit = await sdk.verifyCachedOffline()
        XCTAssertFalse(explicit.valid)
        XCTAssertEqual(explicit.code, "version_not_entitled")

        // Relaunch offline: launch verification must not overrule it either.
        sdk.shutdown()
        sdk = makeSDK()
        await sdk.waitForInitialization()
        assertInvalid()
        assertGrantKept()
    }

    func testRollingBackToACoveredVersionKeepsWorkingOffline() async throws {
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "version_not_entitled"))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        assertInvalid()

        // The user reinstalls 2.9.0 (below the 3.0.0 ceiling) and is offline.
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        sdk.shutdown()
        sdk = makeSDK(appVersion: "2.9.0")
        await sdk.waitForInitialization()
        guard case .offlineValid = sdk.getStatus() else {
            return XCTFail("a covered version must keep working offline, got \(sdk.getStatus())")
        }

        let result = try await sdk.validate(licenseKey: Self.licenseKey)
        XCTAssertTrue(result.valid, "network fallback for the covered version")
    }

    // MARK: - Still eligible for `.always` fallback

    func testRateLimitUnderAlwaysFallsBackToTheValidGrant() async throws {
        MockURLProtocol.requestHandler = Self.respond(429, [
            "error": ["code": "rate_limited", "message": "Slow down"]
        ])

        let result = try await sdk.validate(licenseKey: Self.licenseKey)

        XCTAssertTrue(result.valid, result.code ?? "")
        guard case .offlineValid = sdk.getStatus() else {
            return XCTFail("expected offlineValid, got \(sdk.getStatus())")
        }
    }

    func testAuthErrorUnderAlwaysFallsBackToTheValidGrant() async throws {
        MockURLProtocol.requestHandler = Self.respond(403, [
            "error": ["code": "forbidden", "message": "Missing scope"]
        ])

        let result = try await sdk.validate(licenseKey: Self.licenseKey)

        XCTAssertTrue(result.valid, result.code ?? "")
    }

    // MARK: - Revocation is unchanged

    func testRevokedErrorStillPurges() async throws {
        MockURLProtocol.requestHandler = Self.respond(422, [
            "error": ["code": "revoked", "message": "Revoked"]
        ])

        do {
            _ = try await sdk.validate(licenseKey: Self.licenseKey)
            XCTFail("expected revocation to be thrown")
        } catch {}

        XCTAssertNil(sdk.currentLicense())
        XCTAssertNil(sdk.cache.getOfflineToken())
    }

    func testRevokedValidFalseStillPurgesTheGrant() async throws {
        MockURLProtocol.requestHandler = Self.respond(200, Self.validation(valid: false, code: "revoked"))

        let result = try await sdk.validate(licenseKey: Self.licenseKey)

        XCTAssertFalse(result.valid)
        XCTAssertNil(sdk.cache.getOfflineToken())
    }

    func testClassification() async {
        XCTAssertTrue(APIError(code: "VERSION_NOT_ENTITLED", message: "", status: 403).isAuthoritativeDenial)
        XCTAssertTrue(APIError(code: "product_mismatch", message: "", status: 422).isAuthoritativeDenial)
        XCTAssertFalse(APIError(code: "forbidden", message: "", status: 403).isAuthoritativeDenial)
        XCTAssertFalse(APIError(code: "rate_limited", message: "", status: 429).isAuthoritativeDenial)
        XCTAssertFalse(APIError(code: "revoked", message: "", status: 422).isAuthoritativeDenial)
        XCTAssertFalse(APIError(code: "version_not_entitled", message: "", status: 403).invalidatesCachedLicense)
    }
}

// MARK: - Signed time sample after online restoration

extension AuthoritativeDenialTests {
    private enum RestoreService {
        case success, offline, refused, brokenGrant, checkoutRefused
    }

    /// Simulate an older server that issues signed tokens. The cached token
    /// is young enough that the ordinary age-based refresh should not run.
    private func installRestoreService(
        _ service: RestoreService = .success
    ) async throws -> (validations: RequestCounter, checkouts: RequestCounter, signedIat: Int) {
        await sdk.waitForInitialization()
        try cacheActivationWithValidGrant(ageSeconds: 120)
        let fresh = try XCTUnwrap(sdk.cache.getOfflineToken())
        let freshData = try JSONEncoder().encode(fresh)
        try cacheActivationWithValidGrant(ageSeconds: 600)
        let validations = RequestCounter()
        let checkouts = RequestCounter()
        let success = Self.respond(200, Self.validation(valid: true, code: nil, ceiling: nil))
        let denial = Self.respond(403, ["error": ["code": "not_entitled", "message": "Refused"]])
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST" {
                let body = MockURLProtocol.jsonBody(for: request)
                XCTAssertFalse(body.isEmpty)
                XCTAssertTrue(body["telemetry"] == nil)
            }
            if path.hasSuffix("/validate") {
                _ = validations.next()
                switch service {
                case .offline: throw URLError(.notConnectedToInternet)
                case .refused: return try denial(request)
                default: return try success(request)
                }
            }
            if path.hasSuffix("/machine-file") {
                _ = checkouts.next()
                if service == .checkoutRefused { return try denial(request) }
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil,
                                        headerFields: nil)!, Data())
            }
            guard path.hasSuffix("/offline-token") else { throw URLError(.unsupportedURL) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Date": "Thu, 01 Jan 2099 00:00:00 GMT"]
            )!
            return (response, service == .brokenGrant ? Data("{}".utf8) : freshData)
        }
        return (validations, checkouts, fresh.token.iat)
    }

    private func launchForSample(
        clock: ManualClockSource,
        configure: (inout LicenseSeatConfig) -> Void = { _ in }
    ) async {
        var config = sdk.config
        config.refreshOfflineGrantOnRestore = true
        config.telemetryEnabled = false
        config.autoValidateInterval = 3_600
        configure(&config)
        sdk.shutdown()
        sdk = LicenseSeat(config: config, urlSession: Self.makeMockedSession())
        sdk.authorizationClock = clock.makeClock()
        await sdk.waitForInitialization()
        await sdk.backgroundValidationTask?.value
        await sdk.offlineSyncTask?.value
        sdk.stopAutoValidation()
        sdk.stopConnectivityPolling()
        sdk.stopOfflineRefresh()
    }

    func testRestoreSampleFetchesOnFirstLaunchValidationEvenForAYoungGrant() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock)
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertTrue(sdk.authorizationClock.hasTrustedBaseline)
        XCTAssertEqual(sdk.cache.getOfflineToken()?.token.iat, server.signedIat)
        let restore = await sdk.restoreLicense()
        XCTAssertTrue(restore.restored)
        XCTAssertEqual(sdk.currentTrustedLicenseSource, .onlineResponse)
        XCTAssertEqual(server.validations.value, 1)
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 1)
        clock.elapse(60)
        clock.wall -= 3_600
        let expected = Double(server.signedIat + 60) - sdk.config.maxClockSkewMs / 1_000
        XCTAssertEqual(sdk.authorizationTime().timeIntervalSince1970, expected, accuracy: 0.001)
    }

    func testRestoreSampleColdOfflineLaunchUsesOnlyTheExistingValidation() async throws {
        let server = try await installRestoreService(.offline)
        let clock = ManualClockSource()
        await launchForSample(clock: clock)
        let restore = await sdk.restoreLicense()
        XCTAssertTrue(restore.restored)
        XCTAssertEqual(sdk.currentTrustedLicenseSource, .signedOfflineArtifact)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 0)
    }

    func testRestoreSampleNeitherStartsValidationNorTrustsTheYoungCache() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        let restore = await sdk.restoreLicense()
        XCTAssertTrue(restore.restored)
        XCTAssertEqual(server.validations.value, 0)
        XCTAssertEqual(server.checkouts.value, 0)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertTrue(sdk.authorizationClock.hasTrustedBaseline)
    }

    func testRestoreSampleDoesNotOverrideRefreshOrOfflineOptOut() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.offlineTokenRefreshInterval = 0 }
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 0)
        await launchForSample(clock: clock) {
            $0.offlineTokenRefreshInterval = 3_600
            $0.offlineFallbackEnabled = false
        }
        XCTAssertEqual(server.validations.value, 2)
        XCTAssertEqual(server.checkouts.value, 0)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
    }

    func testRestoreSampleRefusedOnlineValidationNeverStartsCheckout() async throws {
        let server = try await installRestoreService(.refused)
        let clock = ManualClockSource()
        await launchForSample(clock: clock)
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 0)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        assertInvalid()
    }

    func testRestoreSampleRefusedCheckoutKeepsTheDenialAcrossRestart() async throws {
        let server = try await installRestoreService(.checkoutRefused)
        let clock = ManualClockSource()
        await launchForSample(clock: clock)
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        assertInvalid()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        assertInvalid()
        XCTAssertEqual(server.checkouts.value, 1)
    }

    func testRestoreSampleBadGrantMakesNoBaselineAndDoesNotLoop() async throws {
        let server = try await installRestoreService(.brokenGrant)
        let clock = ManualClockSource()
        await launchForSample(clock: clock)
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        assertGrantKept()
        XCTAssertNotEqual(sdk.cache.getOfflineToken()?.token.iat, server.signedIat)
        sdk.lastStaleRefresh = nil // prove the one-shot behavior independently of throttling
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
    }

    func testRestoreSampleExistingSignedBaselineOrActiveCheckoutIsReused() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        await sdk.syncOfflineAssets()
        XCTAssertTrue(sdk.authorizationClock.hasTrustedBaseline)
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 1)

        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        // Reserve an actual background checkout. Check coalescing on the
        // main actor before the queued task has a chance to start.
        let current = try XCTUnwrap(sdk.currentLicense())
        sdk.startOfflineAssetSync()
        let checkout = try XCTUnwrap(sdk.currentOfflineSyncRequestID)
        sdk.refreshOfflineGrantAfterValidation(for: LicenseSeat.CachedLicenseIdentity(current))
        XCTAssertEqual(sdk.currentOfflineSyncRequestID, checkout)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 2)
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.checkouts.value, 2)
    }

    func testRestoreSampleExplicitOnlineRestoreAfterMissingGrant() async throws {
        let server = try await installRestoreService()
        sdk.cache.clearOfflineToken()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        XCTAssertEqual(server.validations.value, 0)
        XCTAssertEqual(server.checkouts.value, 0)
        let result = await sdk.restoreLicense()
        XCTAssertTrue(result.restored)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertTrue(sdk.authorizationClock.hasTrustedBaseline)
    }

    func testRestoreSampleDoesNotAdvanceClockWhenTheGrantCannotBeSaved() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        sdk.cache.simulatedWriteFailures = [LicenseCache.Key.offlineToken]
        let online = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertTrue(online.valid)
        XCTAssertEqual(server.checkouts.value, 1)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        assertGrantKept()
        XCTAssertNotEqual(sdk.cache.getOfflineToken()?.token.iat, server.signedIat)
    }

    func testRestoreSampleQueuedRefreshIsFencedBeforeDispatch() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        for operation in ["cancel", "shutdown", "deny"] {
            await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
            let current = try XCTUnwrap(sdk.currentLicense())
            sdk.refreshOfflineGrantAfterValidation(for: LicenseSeat.CachedLicenseIdentity(current))
            let queued = try XCTUnwrap(sdk.offlineSyncTask)
            switch operation {
            case "cancel": queued.cancel()
            case "shutdown": sdk.shutdown()
            default:
                XCTAssertTrue(sdk.recordAuthoritativeDenial(
                    code: "not_entitled", message: nil, ceiling: nil, for: current
                ))
            }
            await queued.value
            XCTAssertEqual(server.checkouts.value, 0, operation)
            XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
        }
    }

    func testRestoreSampleDoesNotFollowAReplacementActivation() async throws {
        let server = try await installRestoreService()
        let clock = ManualClockSource()
        await launchForSample(clock: clock) { $0.autoValidateInterval = 0 }
        let current = try XCTUnwrap(sdk.currentLicense())
        XCTAssertTrue(sdk.cache.setLicense(License(
            licenseKey: current.licenseKey, deviceId: current.deviceId, activationId: "replacement",
            activatedAt: current.activatedAt, lastValidated: current.lastValidated
        )))
        _ = try await sdk.validate(licenseKey: Self.licenseKey)
        await sdk.offlineSyncTask?.value
        XCTAssertEqual(server.validations.value, 1)
        XCTAssertEqual(server.checkouts.value, 0)
        XCTAssertFalse(sdk.authorizationClock.hasTrustedBaseline)
    }
}

/// Counts requests across the URLProtocol threads.
private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
