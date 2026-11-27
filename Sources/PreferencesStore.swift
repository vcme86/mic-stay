import Foundation

/// Supported menu bar UI language modes.
enum AppLanguage: String, CaseIterable {
    case system
    case zh
    case en
}

/// Persisted record for a user-saved microphone device and its last explicit selection state.
struct SavedDevice: Codable, Equatable {
    let uid: String
    var name: String
    var transport: AudioTransportKind
    var wasSelected: Bool
}

/// Persists user preferences in standard UserDefaults using stable CoreAudio device UIDs.
final class PreferencesStore {
    private enum Keys {
        static let isEnabled = "isEnabled"
        static let savedDevices = "savedDevices"
        static let appLanguage = "appLanguage"

        // Legacy v0.1 keys cleaned up after one-time migration.
        static let legacySelectedDeviceUIDs = "selectedDeviceUIDs"
        static let legacyCachedDeviceNames = "cachedDeviceNames"
        static let legacyInitialSelection = "hasCompletedInitialSelection"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.isEnabled: false,
            Keys.appLanguage: AppLanguage.system.rawValue
        ])
        migrateLegacyPreferencesIfNeeded()
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.isEnabled) }
        set { defaults.set(newValue, forKey: Keys.isEnabled) }
    }

    var savedDevices: [SavedDevice] {
        get {
            guard let data = defaults.data(forKey: Keys.savedDevices),
                  let decoded = try? JSONDecoder().decode([SavedDevice].self, from: data)
            else {
                return []
            }
            return decoded
        }
        set {
            if let encoded = try? JSONEncoder().encode(newValue) {
                defaults.set(encoded, forKey: Keys.savedDevices)
            }
        }
    }

    var language: AppLanguage {
        get {
            guard let raw = defaults.string(forKey: Keys.appLanguage),
                  let parsed = AppLanguage(rawValue: raw)
            else {
                return .system
            }
            return parsed
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.appLanguage)
        }
    }

    /// Toggles whether a device belongs to long-term saved devices without changing active selection.
    func toggleSaved(uid: String, name: String, transport: AudioTransportKind, isCurrentlySelected: Bool) {
        var devices = savedDevices
        if let index = devices.firstIndex(where: { $0.uid == uid }) {
            devices.remove(at: index)
        } else {
            devices.append(
                SavedDevice(
                    uid: uid,
                    name: name,
                    transport: transport,
                    wasSelected: isCurrentlySelected
                )
            )
        }
        savedDevices = devices
    }

    /// Synchronizes `wasSelected` into long-term persistence only when the device is already saved.
    func updateSavedSelection(uid: String, isSelected: Bool) {
        var devices = savedDevices
        guard let index = devices.firstIndex(where: { $0.uid == uid }) else { return }
        guard devices[index].wasSelected != isSelected else { return }
        devices[index].wasSelected = isSelected
        savedDevices = devices
    }

    /// Refreshes stored display names and transport types when saved devices are seen live.
    func updateSavedMetadata(from connectedDevices: [AudioInputDevice]) {
        var devices = savedDevices
        var changed = false
        let connectedByUID = Dictionary(uniqueKeysWithValues: connectedDevices.map { ($0.uid, $0) })

        for index in devices.indices {
            guard let live = connectedByUID[devices[index].uid] else { continue }
            if devices[index].name != live.name || devices[index].transport != live.transport {
                devices[index].name = live.name
                devices[index].transport = live.transport
                changed = true
            }
        }
        if changed {
            savedDevices = devices
        }
    }

    private func migrateLegacyPreferencesIfNeeded() {
        // Only migrate when the new key does not exist yet so clearing saved devices never re-migrates.
        guard defaults.object(forKey: Keys.savedDevices) == nil else { return }

        let legacyUIDs = Set(defaults.stringArray(forKey: Keys.legacySelectedDeviceUIDs) ?? [])
        let legacyNames = defaults.dictionary(forKey: Keys.legacyCachedDeviceNames) as? [String: String] ?? [:]

        let migrated = legacyUIDs.sorted().map { uid in
            SavedDevice(
                uid: uid,
                name: legacyNames[uid] ?? uid,
                transport: .other,
                wasSelected: true
            )
        }
        savedDevices = migrated

        defaults.removeObject(forKey: Keys.legacySelectedDeviceUIDs)
        defaults.removeObject(forKey: Keys.legacyCachedDeviceNames)
        defaults.removeObject(forKey: Keys.legacyInitialSelection)
    }
}
