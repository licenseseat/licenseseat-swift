//
//  LicenseCache+Artifacts.swift
//  LicenseSeatSDK
//
//  Offline verification keys, rollback state, and grant cleanup.
//

import Foundation

extension LicenseCache {
    var licenseEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    var licenseDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Machine File Storage
    //
    // Machine files are the modern offline artifact and live beside the legacy
    // offline token in the same protected slot family, so a reset,
    // deactivation, or authoritative invalidation retires both together.

    func getMachineFile() -> MachineFile? {
        guard let data = protectedData(forKey: Key.machineFile) else {
            return nil
        }
        guard data.count <= Self.maxCacheBytes,
              (try? StrictJSON.validate(data, limits: .cache)) != nil else {
            return nil
        }
        return try? licenseDecoder.decode(MachineFile.self, from: data)
    }

    @discardableResult
    func setMachineFile(_ machineFile: MachineFile) -> Bool {
        guard let data = try? licenseEncoder.encode(machineFile),
              data.count <= Self.maxCacheBytes else {
            return false
        }
        guard storeProtectedData(data, forKey: Key.machineFile) else { return false }
        removeLegacyData(forKey: Key.machineFile)
        return true
    }

    func clearMachineFile() {
        deleteProtectedData(forKey: Key.machineFile)
        removeLegacyData(forKey: Key.machineFile)
    }

    /// A failed read is not proof of deletion. Never delete the surviving
    /// grant or treat a partial migration as a successful replacement.
    func retireSupersededArtifact(_ key: String) -> Bool {
        guard key == Key.machineFile || key == Key.offlineToken,
              !simulatedWriteFailures.contains(key) else { return false }
        let survivor = key == Key.machineFile ? Key.offlineToken : Key.machineFile
        guard case .found = readProtectedOutcome(forKey: survivor) else { return false }
        if case .failed = readProtectedOutcome(forKey: key, legacy: true) { return false }
        guard !Task.isCancelled else { return false }
        deleteProtectedData(forKey: key)
        removeLegacyData(forKey: key)
        guard case .notFound = readProtectedOutcome(forKey: key),
              case .notFound = readProtectedOutcome(forKey: key, legacy: true) else { return false }
        return legacyPrefixed(key).flatMap { userDefaults.object(forKey: $0) } == nil
    }

    // MARK: - Signing Keys

    func getPublicKey(_ keyId: String) -> String? {
        guard validKeyId(keyId) else { return nil }
        return getPublicKeys()[keyId]
    }

    @discardableResult
    func setPublicKey(_ keyId: String, _ publicKey: String) -> Bool {
        guard validKeyId(keyId),
              publicKey.utf8.count <= 128,
              (try? Base64URL.decode(publicKey))?.count == 32 else {
            return false
        }
        var keys = getPublicKeys()
        // A failed read is not an empty list. A replacement would discard
        // other cached keys, including entries awaiting legacy migration.
        guard !failedReadKeys.contains(Key.publicKeys) else { return false }
        guard keys[keyId] != nil || keys.count < Self.maxPublicKeys else {
            return false
        }
        keys[keyId] = publicKey

        guard let data = try? JSONSerialization.data(withJSONObject: keys),
              data.count <= Self.maxCacheBytes,
              storeProtectedData(data, forKey: Key.publicKeys) else { return false }
        removeLegacyData(forKey: Key.publicKeys)
        return true
    }

    private func getPublicKeys() -> [String: String] {
        guard let data = protectedData(forKey: Key.publicKeys),
              data.count <= Self.maxCacheBytes,
              (try? StrictJSON.validate(data, limits: .cache)) != nil,
              let keys = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        guard keys.count <= Self.maxPublicKeys else { return [:] }
        return keys.filter {
            validKeyId($0.key) &&
                $0.value.utf8.count <= 128 &&
                (try? Base64URL.decode($0.value))?.count == 32
        }
    }

    func getLastSeenTimestamp() -> TimeInterval? {
        if let data = protectedData(forKey: Key.lastSeenTimestamp),
           let string = String(data: data, encoding: .utf8),
           let value = TimeInterval(string),
           value.isFinite,
           value > 0 {
            return value
        }

        guard !lastSeenTimestampReadFailed else { return nil }
        let legacyValue = legacyPreferenceValue(forKey: Key.lastSeenTimestamp)
        guard legacyValue > 0 else { return nil }
        setLastSeenTimestamp(legacyValue)
        return legacyValue
    }

    /// Ratchet the clock watermark forward after offline verification.
    @discardableResult
    func setLastSeenTimestamp(_ timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite, timestamp > 0 else { return false }

        // Never ratchet over a watermark we could not read: that could lower it.
        func timestampValue(_ outcome: ProtectedReadOutcome) -> TimeInterval? {
            guard case .found(let data) = outcome,
                  let string = String(data: data, encoding: .utf8) else { return nil }
            return TimeInterval(string)
        }
        let current = readProtectedOutcome(forKey: Key.lastSeenTimestamp)
        if case .failed = current { return false }
        let legacy = readProtectedOutcome(forKey: Key.lastSeenTimestamp, legacy: true)
        if case .failed = legacy { return false }
        let protectedValue = timestampValue(current)
        let legacyProtectedValue = timestampValue(legacy)
        let legacyValue = legacyPreferenceValue(forKey: Key.lastSeenTimestamp)
        let protectedWatermark = protectedValue.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        } ?? 0
        let legacyWatermark = legacyValue.isFinite && legacyValue > 0 ? legacyValue : 0
        let legacyProtectedWatermark = legacyProtectedValue.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        } ?? 0
        let watermark = max(
            timestamp,
            max(protectedWatermark, max(legacyProtectedWatermark, legacyWatermark))
        )

        guard let data = String(watermark).data(using: .utf8),
              storeProtectedData(data, forKey: Key.lastSeenTimestamp) else {
            return false
        }
        removeLegacyData(forKey: Key.lastSeenTimestamp)
        return true
    }

    /// Re-anchor the rollback watermark after authoritative online acceptance.
    @discardableResult
    func anchorLastSeenTimestamp(_ timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite, timestamp > 0,
              let data = String(timestamp).data(using: .utf8),
              storeProtectedData(data, forKey: Key.lastSeenTimestamp) else {
            return false
        }
        removeLegacyData(forKey: Key.lastSeenTimestamp)
        return true
    }

    /// Clear grants while preserving the rollback watermark and installation ID.
    func clear() {
        for key in Key.clearedOnReset {
            deleteProtectedData(forKey: key)
            deleteLegacyProtectedData(forKey: key)
            userDefaults.removeObject(forKey: prefixed(key))
            if let legacyKey = legacyPrefixed(key) {
                userDefaults.removeObject(forKey: legacyKey)
            }
        }
        if let url = licenseFileURL {
            try? fileManager.removeItem(at: url)
        }
    }
}

// MARK: - Authoritative decisions (kept apart from offline results)

extension LicenseCache {
    func getAuthoritativeDenial() -> AuthoritativeDecisionRecord? {
        guard let data = protectedData(forKey: Key.authoritativeDenial),
              data.count <= 64 * 1024 else { return nil }
        return try? licenseDecoder.decode(AuthoritativeDecisionRecord.self, from: data)
    }

    @discardableResult
    func setAuthoritativeDenial(_ record: AuthoritativeDecisionRecord) -> Bool {
        guard let data = try? licenseEncoder.encode(record) else { return false }
        return storeProtectedData(data, forKey: Key.authoritativeDenial)
    }

    func clearAuthoritativeDenial() {
        deleteProtectedData(forKey: Key.authoritativeDenial)
    }

}
