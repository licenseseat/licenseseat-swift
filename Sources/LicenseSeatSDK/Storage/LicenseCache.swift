//
//  LicenseCache.swift
//  LicenseSeatSDK
//
//  Created by LicenseSeat on 2025.
//  Copyright © 2025 LicenseSeat. All rights reserved.
//

// These files hold the security-critical state machine and stay whole for
// review; splitting them would widen private members to fileprivate/internal.
// swiftlint:disable file_length

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif
#if canImport(Security)
import Security
#endif

/// Cache manager for license data
final class LicenseCache {
    static let maxCacheBytes = 2 * 1024 * 1024
    static let maxPublicKeys = 64

    enum Key {
        static let license = "license"
        static let offlineToken = "offline_token"
        static let machineFile = "machine_file"
        static let publicKeys = "public_keys"
        static let lastSeenTimestamp = "last_seen_ts"
        static let authoritativeDenial = "authoritative_denial"

        /// Records deleted by `clear()`.
        ///
        /// The clock-rollback watermark (`lastSeenTimestamp`) deliberately
        /// survives `clear()`/reset, exactly like the installation identifier:
        /// a local reset combined with a clock rollback and re-imported,
        /// previously exported signed artifact files must not extend an
        /// offline window. License and artifact grants die here, so keeping
        /// the watermark costs nothing; it is re-anchored (and may move
        /// backward) only by an authoritative online operation — see
        /// `anchorLastSeenTimestamp(_:)`. This contract is shared with the
        /// other LicenseSeat SDKs.
        static let clearedOnReset = [
            license, offlineToken, machineFile, publicKeys,
            authoritativeDenial
        ]
    }

    /// New storage is always addressed by a fixed-length digest. The
    /// caller-controlled compatibility prefix is never used as a path
    /// component or an unbounded Keychain/UserDefaults account.
    let namespacePrefix: String

    /// Keys whose protected writes fail, so tests can prove the SDK does not
    /// fail open when persistence breaks. Always empty in production.
    var simulatedWriteFailures: Set<String> = []

    /// Keys whose protected reads fail, as a locked or unavailable Keychain
    /// would. Always empty in production.
    var simulatedReadFailures: Set<String> = []
    var simulatedLegacyReadFailures: Set<String> = []

    /// Keys whose next N protected reads fail, then succeed (a Keychain that
    /// unlocks mid-operation). Always empty in production.
    var simulatedReadFailureCounts: [String: Int] = [:]

    /// Pass through the first N reads before injecting a lock. This lets
    /// tests distinguish locking during an operation from starting locked.
    var simulatedReadFailureDelays: [String: Int] = [:]

    /// Keys whose most recent protected read failed for a reason other than
    /// "not found" (for example `errSecInteractionNotAllowed` while the
    /// Keychain is locked, or `errSecAuthFailed`). A `nil` read of such a key
    /// means "unknown", never "absent".
    private(set) var failedReadKeys: Set<String> = []

    enum ProtectedReadOutcome {
        case found(Data)
        case notFound
        case failed
    }

    /// Read a protected item, distinguishing absence from a read failure.
    func readProtectedOutcome(forKey key: String, legacy: Bool = false) -> ProtectedReadOutcome {
        let outcome: ProtectedReadOutcome
        if legacy {
            outcome = simulatedLegacyReadFailures.contains(key)
                ? .failed : platformReadLegacyProtectedOutcome(forKey: key)
        } else if simulatedReadFailures.contains(key) {
            outcome = .failed
        } else if let delay = simulatedReadFailureDelays[key], delay > 0 {
            simulatedReadFailureDelays[key] = delay - 1
            outcome = platformReadProtectedOutcome(forKey: key)
        } else if let remaining = simulatedReadFailureCounts[key], remaining > 0 {
            simulatedReadFailureCounts[key] = remaining - 1
            outcome = .failed
        } else {
            outcome = platformReadProtectedOutcome(forKey: key)
        }
        if case .failed = outcome {
            failedReadKeys.insert(key)
        } else {
            failedReadKeys.remove(key)
        }
        return outcome
    }

    /// Whether the cached activation exists but cannot be read right now
    /// (fresh read; absence is not a failure).
    func licenseIsUnreadable() -> Bool {
        switch readProtectedOutcome(forKey: Key.license) {
        case .failed: return true
        case .found: return false
        case .notFound:
            if case .failed = readProtectedOutcome(forKey: Key.license, legacy: true) { return true }
            return false
        }
    }

    /// Whether the rollback watermark exists but cannot be read right now
    /// (fresh read; absence is not a failure).
    func lastSeenTimestampIsUnreadable() -> Bool {
        if case .failed = readProtectedOutcome(forKey: Key.lastSeenTimestamp) { return true }
        if case .failed = readProtectedOutcome(forKey: Key.lastSeenTimestamp, legacy: true) { return true }
        return false
    }

    /// Whether the most recent read of the rollback watermark failed.
    var lastSeenTimestampReadFailed: Bool {
        failedReadKeys.contains(Key.lastSeenTimestamp)
    }

    /// Read a protected item; `nil` for absent *or* unreadable (see
    /// `readProtectedOutcome(forKey:)` and `failedReadKeys`).
    func readProtectedData(forKey key: String) -> Data? {
        if case .found(let data) = readProtectedOutcome(forKey: key) {
            return data
        }
        return nil
    }
    let legacyPreferencesPrefix: String?
    let legacyFilePrefix: String?
    let userDefaults: UserDefaults
    let fileManager = FileManager.default
    let cacheDirectory: URL?
    #if canImport(Security)
    let keychainService: String
    #endif

    init(prefix: String, userDefaults: UserDefaults = .standard) {
        let digest = SHA256.hash(data: Data(prefix.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        self.namespacePrefix = "licenseseat_\(digest)_"
        if !prefix.isEmpty,
           prefix.utf8.count <= 128,
           prefix.unicodeScalars.allSatisfy({
               $0.value > 31 && $0.value != 127
           }) {
            self.legacyPreferencesPrefix = prefix
        } else {
            self.legacyPreferencesPrefix = nil
        }
        if prefix.range(
            of: "^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$",
            options: .regularExpression
        ) != nil {
            self.legacyFilePrefix = prefix
        } else {
            self.legacyFilePrefix = nil
        }
        self.userDefaults = userDefaults

        let bundleId = Bundle.main.bundleIdentifier ?? "com.licenseseat.sdk"
        #if canImport(Security)
        self.keychainService = "\(bundleId).LicenseSeat"
        #endif

        // Retain the historical file location only for one-time migration.
        // New Apple-platform writes go exclusively to the Keychain.
        if let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let sdkDir = appSupport.appendingPathComponent(bundleId, isDirectory: true)

            try? fileManager.createDirectory(
                at: sdkDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            self.cacheDirectory = sdkDir
        } else {
            // Fallback to caches directory
            self.cacheDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
        }
    }
    
    // MARK: - License Storage

    func getLicense() -> License? {
        guard let data = protectedData(forKey: Key.license, legacyFileURL: licenseFileURL) else {
            return nil
        }
        guard data.count <= Self.maxCacheBytes,
              (try? StrictJSON.validate(data, limits: .cache)) != nil else {
            return nil
        }
        return try? licenseDecoder.decode(License.self, from: data)
    }

    @discardableResult
    func setLicense(_ license: License) -> Bool {
        do {
            let data = try licenseEncoder.encode(license)
            guard data.count <= Self.maxCacheBytes,
                  storeProtectedData(data, forKey: Key.license) else {
                return false
            }
            removeLegacyData(forKey: Key.license, fileURL: licenseFileURL)
            return true
        } catch {
            #if DEBUG
            print("[LicenseCache] Failed to encode license: \(error)")
            #endif
            return false
        }
    }
    
    @discardableResult
    func updateValidation(
        _ validation: ValidationResponse,
        markValidatedOnline: Bool = true
    ) -> Bool {
        guard var license = getLicense() else { return false }
        license.validation = validation
        if markValidatedOnline {
            license.lastValidated = Date()
        }
        return setLicense(license)
    }

    func getDeviceId() -> String? {
        return getLicense()?.deviceId
    }
    
    func clearLicense() {
        deleteProtectedData(forKey: Key.license)
        removeLegacyData(forKey: Key.license, fileURL: licenseFileURL)
    }
    
    // MARK: - Offline Token Storage

    func getOfflineToken() -> OfflineTokenResponse? {
        guard let data = protectedData(forKey: Key.offlineToken) else {
            return nil
        }
        guard data.count <= Self.maxCacheBytes,
              (try? StrictJSON.validate(data, limits: .cache)) != nil else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(OfflineTokenResponse.self, from: data)
    }

    @discardableResult
    func setOfflineToken(_ token: OfflineTokenResponse) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(token),
              data.count <= Self.maxCacheBytes else {
            return false
        }
        guard storeProtectedData(data, forKey: Key.offlineToken) else { return false }
        removeLegacyData(forKey: Key.offlineToken)
        return true
    }

    func clearOfflineToken() {
        deleteProtectedData(forKey: Key.offlineToken)
        removeLegacyData(forKey: Key.offlineToken)
    }

    // MARK: - Private Helpers
    
    var licenseFileURL: URL? {
        guard let legacyFilePrefix else { return nil }
        return cacheDirectory?.appendingPathComponent(
            legacyFilePrefix + "license.json",
            isDirectory: false
        )
    }

    func prefixed(_ key: String) -> String {
        namespacePrefix + key
    }

    func legacyPrefixed(_ key: String) -> String? {
        legacyPreferencesPrefix.map { $0 + key }
    }

    func legacyPreferenceValue(forKey key: String) -> TimeInterval {
        guard let legacyKey = legacyPrefixed(key) else { return 0 }
        return userDefaults.double(forKey: legacyKey)
    }

    func validKeyId(_ keyId: String) -> Bool {
        keyId.utf8.count <= 255 &&
            keyId.range(
                of: "^[A-Za-z0-9][A-Za-z0-9._:-]*$",
                options: .regularExpression
            ) != nil
    }

    /// Reads protected storage and migrates the plaintext 0.4.x locations on
    /// first access. Plaintext is removed only after the protected write has
    /// succeeded, so an interrupted migration never loses an activation.
    func protectedData(forKey key: String, legacyFileURL: URL? = nil) -> Data? {
        switch readProtectedOutcome(forKey: key) {
        case .found(let data):
            if data.count <= Self.maxCacheBytes { return data }
        case .failed:
            // Unknown, not absent: never fall back to (and migrate over the
            // protected item with) stale legacy plaintext.
            return nil
        case .notFound:
            break
        }

        let legacyData: Data?
        switch readProtectedOutcome(forKey: key, legacy: true) {
        case .failed:
            // A locked legacy entry may be newer than plaintext recovery data.
            return nil
        case .found(let data):
            legacyData = data
        case .notFound:
            legacyData = legacyPrefixed(key).flatMap { userDefaults.data(forKey: $0) }
                ?? boundedLegacyFileData(at: legacyFileURL)
        }
        guard let legacyData,
              legacyData.count <= Self.maxCacheBytes else {
            return nil
        }

        if storeProtectedData(legacyData, forKey: key) {
            removeLegacyData(forKey: key, fileURL: legacyFileURL)
        }
        return legacyData
    }

    func removeLegacyData(forKey key: String, fileURL: URL? = nil) {
        deleteLegacyProtectedData(forKey: key)
        if let legacyKey = legacyPrefixed(key) {
            userDefaults.removeObject(forKey: legacyKey)
        }
        if let fileURL {
            try? fileManager.removeItem(at: fileURL)
        }
    }

    private func boundedLegacyFileData(at url: URL?) -> Data? {
        guard let url,
              fileManager.fileExists(atPath: url.path),
              let values = try? url.resourceValues(
                  forKeys: [
                      .isSymbolicLinkKey,
                      .isRegularFileKey,
                      .fileSizeKey
                  ]
              ),
              values.isSymbolicLink != true,
              values.isRegularFile == true,
              let size = values.fileSize,
              size >= 0,
              size <= Self.maxCacheBytes else {
            return nil
        }
        return try? Data(contentsOf: url, options: [.mappedIfSafe])
    }

    #if canImport(Security)
    private func keychainQuery(forKey key: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: prefixed(key)
        ]
    }

    private func legacyKeychainQuery(forKey key: String) -> [CFString: Any]? {
        guard let account = legacyPrefixed(key),
              account != prefixed(key) else {
            return nil
        }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: account
        ]
    }

    func platformReadProtectedOutcome(forKey key: String) -> ProtectedReadOutcome {
        keychainRead(keychainQuery(forKey: key), key: key, operation: "read")
    }

    func platformReadLegacyProtectedOutcome(forKey key: String) -> ProtectedReadOutcome {
        guard let query = legacyKeychainQuery(forKey: key) else { return .notFound }
        return keychainRead(query, key: key, operation: "read legacy")
    }

    private func keychainRead(
        _ baseQuery: [CFString: Any], key: String, operation: String
    ) -> ProtectedReadOutcome {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failed }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            // errSecInteractionNotAllowed (locked), errSecAuthFailed, …
            logKeychainFailure(status, operation: operation, key: key)
            return .failed
        }
    }

    @discardableResult
    func storeProtectedData(_ data: Data, forKey key: String) -> Bool {
        guard data.count <= Self.maxCacheBytes,
              !simulatedWriteFailures.contains(key) else { return false }
        let query = keychainQuery(forKey: key)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }

        guard updateStatus == errSecItemNotFound else {
            logKeychainFailure(updateStatus, operation: "update", key: key)
            return false
        }

        var newItem = query
        newItem[kSecValueData] = data
        newItem[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(newItem as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            logKeychainFailure(addStatus, operation: "add", key: key)
            return false
        }
        return true
    }

    func deleteProtectedData(forKey key: String) {
        let status = SecItemDelete(keychainQuery(forKey: key) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logKeychainFailure(status, operation: "delete", key: key)
        }
    }

    func deleteLegacyProtectedData(forKey key: String) {
        guard let query = legacyKeychainQuery(forKey: key) else { return }
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logKeychainFailure(status, operation: "delete legacy", key: key)
        }
    }

    private func logKeychainFailure(_ status: OSStatus, operation: String, key: String) {
        #if DEBUG
        print("[LicenseCache] Keychain \(operation) failed for \(key) (OSStatus \(status))")
        #endif
    }
    #else
    func platformReadProtectedOutcome(forKey key: String) -> ProtectedReadOutcome {
        userDefaults.data(forKey: prefixed(key)).map(ProtectedReadOutcome.found) ?? .notFound
    }

    func platformReadLegacyProtectedOutcome(forKey key: String) -> ProtectedReadOutcome {
        guard let legacyKey = legacyPrefixed(key) else { return .notFound }
        return userDefaults.data(forKey: legacyKey).map(ProtectedReadOutcome.found) ?? .notFound
    }

    @discardableResult
    func storeProtectedData(_ data: Data, forKey key: String) -> Bool {
        guard data.count <= Self.maxCacheBytes,
              !simulatedWriteFailures.contains(key) else { return false }
        // Corelibs Foundation can keep these writes in process memory until
        // the program exits. Do not report a grant ready before it can be
        // read on the next launch, even for a short-lived client.
        let account = prefixed(key)
        let previous = userDefaults.data(forKey: account)
        userDefaults.set(data, forKey: account)
        guard userDefaults.synchronize() else {
            userDefaults.set(previous, forKey: account)
            return false
        }
        return true
    }

    func deleteProtectedData(forKey key: String) {
        userDefaults.removeObject(forKey: prefixed(key))
        userDefaults.synchronize()
    }

    func deleteLegacyProtectedData(forKey key: String) {
        guard let legacyKey = legacyPrefixed(key), userDefaults.object(forKey: legacyKey) != nil else { return }
        userDefaults.removeObject(forKey: legacyKey)
        userDefaults.synchronize()
    }
    #endif
}
