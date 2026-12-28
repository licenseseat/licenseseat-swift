//
//  LicenseSeat+Network.swift
//  LicenseSeatSDK
//
//  Connectivity monitoring and offline-fallback policy.
//

import Foundation
#if canImport(Network)
import Network
#endif

extension LicenseSeat {
    internal func setupNetworkMonitoring() {
        #if canImport(Network)
        guard !isShutDown, networkMonitor == nil else { return }
        networkMonitor = NWPathMonitor()
        networkMonitor?.pathUpdateHandler = { [weak self] path in
            self?.queueNetworkStatusChange(isOnline: path.status == .satisfied)
        }
        networkMonitor?.start(queue: networkQueue)
        #else
        // APIClient reports the first observed transport failure through
        // `handleNetworkStatusChange`. Only then should platforms without the
        // Network framework begin polling. Starting a repeating timer while the
        // client is presumed online wastes requests and keeps command-line
        // processes (including Linux XCTest) alive after their work is done.
        #endif
    }

    // A monitor or HTTP callback can already be in flight when the instance
    // is replaced. Check its lifetime on the main actor when the task runs.
    @discardableResult
    nonisolated func queueNetworkStatusChange(isOnline: Bool) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            self?.handleNetworkStatusChange(isOnline: isOnline)
        }
    }

    internal func handleNetworkStatusChange(isOnline: Bool) {
        guard !isShutDown else { return }
        let wasOnline = self.isOnline
        self.isOnline = isOnline

        if !wasOnline && isOnline {
            handleNetworkReconnection()
        } else if wasOnline && !isOnline {
            handleNetworkDisconnection()
        }
    }

    private func handleNetworkReconnection() {
        eventBus.emit(.networkOnline, [:])
        stopConnectivityPolling()

        if let licenseKey = currentAutoLicenseKey {
            if validationTimer == nil && validationTask == nil {
                startAutoValidation(licenseKey: licenseKey)
            }
            if heartbeatTask == nil { startHeartbeat() }
            if config.offlineAuthorityEnabled {
                scheduleOfflineRefresh()
                startOfflineAssetSync()
            }
        }
    }

    private func handleNetworkDisconnection() {
        eventBus.emit(.networkOffline, [:])
        stopAutoValidation()
        stopHeartbeat()
        stopOfflineRefresh()
        startConnectivityPolling()
    }

    internal func shouldFallbackToOffline(error: Error) -> Bool {
        guard config.offlineAuthorityEnabled else { return false }
        // An explicit refusal of this version/product/feature is a decision,
        // not an outage. A signed offline grant carries no version ceiling,
        // so falling back would overrule it, under either mode.
        if let apiError = error as? APIError, apiError.isAuthoritativeDenial {
            return false
        }
        switch config.offlineFallbackMode {
        case .always:
            return true
        case .networkOnly:
            if error is URLError { return true }
            if let apiError = error as? APIError {
                if apiError.status == 0 { return true }
                if apiError.status == 408 { return true }
                if (500...599).contains(apiError.status) { return true }
            }
            return false
        }
    }
}
