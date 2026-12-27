//
//  PublicAPISurfaceTests.swift
//  LicenseSeatSDKTests
//
//  Compiled against the module's public interface only. A member that loses
//  `public` breaks this file at build time instead of silently narrowing the
//  supported API.
//

import XCTest
import LicenseSeat

@MainActor
final class PublicAPISurfaceTests: LicenseSeatTestCase {
    private static let testProductSlug = "test-app"

    func testOriginalInitializerReferencesAndVersionedCalls() async {
        let makeConfig: (
            String, String?, String?, String, String?, TimeInterval, TimeInterval, TimeInterval,
            TimeInterval, Int, TimeInterval, Bool, Bool, String?, String?, TimeInterval,
            LicenseSeatConfig.OfflineFallbackMode, Bool, Int, TimeInterval
        ) -> LicenseSeatConfig = LicenseSeatConfig.init
        var config = makeConfig(
            "https://example.invalid", nil, Self.testProductSlug, "sample_", nil,
            900, 600, 60, 10, 2, 1, false, false, "2.0", "44", 7200, .always, false, 5, 60000
        )
        XCTAssertNil(config.softwareVersion)
        XCTAssertFalse(config.refreshOfflineGrantOnRestore)
        config.refreshOfflineGrantOnRestore = true
        XCTAssertTrue(config.refreshOfflineGrantOnRestore)
        XCTAssertFalse(config.telemetryEnabled)
        XCTAssertEqual(config.appVersion, "2.0")
        XCTAssertEqual(config.appBuild, "44")
        XCTAssertEqual(config.offlineFallbackMode, .always)
        XCTAssertFalse(config.offlineFallbackEnabled)
        XCTAssertEqual(config.maxOfflineDays, 5)
        XCTAssertEqual(config.maxClockSkewMs, 60000)
        XCTAssertEqual(LicenseSeatConfig(softwareVersion: "3.0").softwareVersion, "3.0")

        let makeEntitlement = Entitlement.init(key:expiresAt:belowVersion:metadata:)
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let grant = makeEntitlement("updates", expiry, "3.0", [:])
        XCTAssertEqual(grant.expiresAt, expiry)
        XCTAssertEqual(grant.belowVersion, "3.0")
        XCTAssertNil(grant.minimumVersion)
        XCTAssertEqual(grant.metadata?.count, 0)
        XCTAssertEqual(Entitlement(key: "updates", minimumVersion: "2.0").minimumVersion, "2.0")
    }

    func testBackgroundTaskControlIsPubliclyAvailable() async {
        var config = LicenseSeatConfig(
            apiKey: "public-surface-key",
            productSlug: Self.testProductSlug,
            storagePrefix: "public_surface_\(UUID().uuidString)_",
            autoValidateInterval: 900,
            heartbeatInterval: 900
        )
        config.requestTimeout = 15
        config.appVersion = "1.2.3"
        config.appBuild = "77"
        config.offlineFallbackEnabled = false

        let seat = LicenseSeat(config: config)
        defer { seat.reset() }

        XCTAssertFalse(seat.isAutoValidating)
        XCTAssertNil(seat.nextAutoValidationAt)
        XCTAssertNil(seat.lastSeenTimestamp())

        seat.startAutoValidation(licenseKey: "PUBLIC-SURFACE-LICENSE")
        seat.startHeartbeat()

        XCTAssertTrue(seat.isAutoValidating)
        XCTAssertNotNil(seat.nextAutoValidationAt)

        seat.stopHeartbeat()
        seat.stopAutoValidation()

        XCTAssertFalse(seat.isAutoValidating)
        XCTAssertNil(seat.nextAutoValidationAt)
    }

    func testConfigureReportsWhetherItWasApplied() async {
        let store = LicenseSeatStore(
            config: LicenseSeatConfig(
                storagePrefix: "public_surface_store_\(UUID().uuidString)_",
                autoValidateInterval: 0,
                heartbeatInterval: 0
            )
        )
        defer { store.reset() }

        let applied: Bool = store.configure(
            apiKey: "public-surface-key",
            productSlug: Self.testProductSlug,
            force: true
        ) { config in
            config.storagePrefix = "public_surface_store_\(UUID().uuidString)_"
            config.autoValidateInterval = 0
            config.heartbeatInterval = 0
        }
        XCTAssertTrue(applied)

        let ignored: Bool = store.configure(
            apiKey: "public-surface-replacement",
            productSlug: Self.testProductSlug
        )
        XCTAssertFalse(ignored)
        XCTAssertEqual(store.seat?.config.apiKey, "public-surface-key")
    }
}
