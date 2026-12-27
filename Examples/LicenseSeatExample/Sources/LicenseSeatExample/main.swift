#if canImport(Combine)
import Combine
#endif
import Foundation
import LicenseSeat

/// Interactive client that exercises the public LicenseSeat SDK.
///
/// Required environment variables:
/// - `LICENSESEAT_API_KEY` (a publishable `pk_...` key)
/// - `LICENSESEAT_PRODUCT_SLUG`
///
/// `LICENSESEAT_API_URL` is optional and defaults to the production v1 API.
@main
@MainActor
struct LicenseSeatExample {
    private static var cancellables = Set<AnyCancellable>()

    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        guard let apiKey = environment["LICENSESEAT_API_KEY"], !apiKey.isEmpty,
              let productSlug = environment["LICENSESEAT_PRODUCT_SLUG"], !productSlug.isEmpty
        else {
            print("Set LICENSESEAT_API_KEY and LICENSESEAT_PRODUCT_SLUG before running the example.")
            exit(EXIT_FAILURE)
        }

        let config = LicenseSeatConfig(
            apiBaseUrl: environment["LICENSESEAT_API_URL"]
                ?? LicenseSeatConfig.productionAPIBaseURL,
            apiKey: apiKey,
            productSlug: productSlug,
            autoValidateInterval: 0, // The menu owns validation after startup.
            heartbeatInterval: 300,
            networkRecheckInterval: 2,
            telemetryEnabled: false,
            offlineFallbackMode: .networkOnly
        )
        let sdk = LicenseSeat(config: config)

        #if canImport(Combine)
        sdk.statusPublisher
            .receive(on: DispatchQueue.main)
            .sink { _ in
                print("\nLicense status changed:")
                printStatus(sdk)
            }
            .store(in: &cancellables)
        #endif

        for event in [
            "activation:success",
            "activation:error",
            "validation:success",
            "validation:failed",
            "validation:offline-success",
            "validation:offline-failed",
            "heartbeat:success",
            "heartbeat:error",
            "deactivation:success",
            "license:revoked",
        ] {
            sdk.on(event) { _ in
                // Event payloads can contain license or device identifiers.
                // Demonstrate safe logging by printing only the event name.
                print("\nSDK event: \(event)")
            }.store(in: &cancellables)
        }

        print("LicenseSeat SDK \(LicenseSeatConfig.sdkVersion)")
        let restoration = await sdk.restoreLicense()
        if let error = restoration.error {
            print("Restore failed: \(LicenseSeatFailure(error).userMessage)")
        }
        printStatus(sdk)

        await interactiveMenu(sdk: sdk)
    }

    private static func interactiveMenu(sdk: LicenseSeat) async {
        while true {
            print("""

            LicenseSeat Example
            1. Activate license
            2. Validate active license
            3. Send heartbeat
            4. Check entitlement
            5. Show status
            6. Deactivate license
            7. Check API health
            8. Reset local license state
            9. Exit
            """)

            guard let choice = await readInput("Choice: ") else { return }
            switch choice {
            case "1":
                await activateLicense(sdk: sdk)
            case "2":
                await validateLicense(sdk: sdk)
            case "3":
                await sendHeartbeat(sdk: sdk)
            case "4":
                await checkEntitlement(sdk: sdk)
            case "5":
                printStatus(sdk)
            case "6":
                await deactivateLicense(sdk: sdk)
            case "7":
                await checkHealth(sdk: sdk)
            case "8":
                sdk.reset()
                print("Local grant state cleared; the installation identifier was retained.")
            case "9":
                return
            default:
                print("Invalid choice")
            }
        }
    }

    private static func activateLicense(sdk: LicenseSeat) async {
        guard let key = await readInput("License key: "), !key.isEmpty else {
            print("A license key is required.")
            return
        }

        do {
            _ = try await sdk.activate(
                licenseKey: key,
                options: ActivationOptions(
                    metadata: ["integration": "LicenseSeatExample"]
                )
            )
            print("Activated.")
        } catch {
            print("Activation failed: \(LicenseSeatFailure(error).userMessage)")
        }
    }

    private static func validateLicense(sdk: LicenseSeat) async {
        guard let license = sdk.currentLicense() else {
            print("No active license to validate.")
            return
        }

        do {
            let result = try await sdk.validate(licenseKey: license.licenseKey)
            guard result.valid, let current = sdk.currentTrustedLicense else {
                print("Validation did not establish access.")
                return
            }
            print("Valid. Active entitlements: \(current.activeEntitlements.count)")
        } catch {
            print("Validation failed: \(LicenseSeatFailure(error).userMessage)")
        }
    }

    private static func sendHeartbeat(sdk: LicenseSeat) async {
        do {
            try await sdk.heartbeat()
            print("Heartbeat accepted.")
        } catch {
            print("Heartbeat failed: \(LicenseSeatFailure(error).userMessage)")
        }
    }

    private static func checkEntitlement(sdk: LicenseSeat) async {
        guard let key = await readInput("Entitlement key: "), !key.isEmpty else {
            print("An entitlement key is required.")
            return
        }

        guard let current = sdk.currentTrustedLicense else {
            print("Verify the license before checking access.")
            return
        }
        let status = sdk.checkEntitlement(key)
        let active = status.active && current.activeEntitlements.contains { $0.key == key }
        print("Active: \(active)")
        if let reason = status.reason { print("Reason: \(reason)") }
        if let expiresAt = status.expiresAt { print("Expires: \(expiresAt)") }
    }

    private static func deactivateLicense(sdk: LicenseSeat) async {
        do {
            try await sdk.deactivate()
            print("License deactivated and local grant state cleared.")
        } catch {
            print("Deactivation failed: \(LicenseSeatFailure(error).userMessage)")
        }
    }

    private static func checkHealth(sdk: LicenseSeat) async {
        do {
            _ = try await sdk.healthCheck()
            print("API health check completed.")
        } catch {
            print("Health check failed: \(LicenseSeatFailure(error).userMessage)")
        }
    }

    private static func printStatus(_ sdk: LicenseSeat) {
        switch sdk.getStatus() {
        case .active, .offlineValid:
            guard let current = sdk.currentTrustedLicense else {
                print("Saved activation needs verification.")
                return
            }
            print("Verified. Active entitlements: \(current.activeEntitlements.count)")
        case .inactive:
            print("No active license.")
        case .invalid:
            print("License invalid.")
        case .pending:
            print("License pending verification.")
        case .offlineInvalid:
            print("Offline verification failed.")
        }
    }

    /// Read stdin on a detached task so main-actor timers and URLSession
    /// callbacks continue to run while the CLI waits at a prompt.
    private static func readInput(_ prompt: String) async -> String? {
        FileHandle.standardOutput.write(Data(prompt.utf8))
        return await Task.detached { readLine() }.value
    }
}
