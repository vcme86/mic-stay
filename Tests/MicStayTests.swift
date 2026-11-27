import CoreAudio
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("TEST FAILED: \(message)\n", stderr)
        exit(1)
    }
}

private func makeIsolatedDefaults(suite: String) -> UserDefaults {
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@main
struct MicStayTestRunner {
    static func main() {
        // 1. Fresh defaults start disabled with empty saved list.
        do {
            let suite = "io.github.vcme86.mic-stay.tests.fresh.\(UUID().uuidString)"
            let defaults = makeIsolatedDefaults(suite: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = PreferencesStore(defaults: defaults)
            check(store.isEnabled == false, "Fresh PreferencesStore must start disabled")
            check(store.savedDevices.isEmpty, "Fresh PreferencesStore must have no saved devices")
            check(store.language == .system, "Default language must be system")
        }

        // 2. Legacy v0.1 migration runs once and never re-migrates after explicit clearing.
        do {
            let suite = "io.github.vcme86.mic-stay.tests.migrate.\(UUID().uuidString)"
            let defaults = makeIsolatedDefaults(suite: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(["uid-a", "uid-b"], forKey: "selectedDeviceUIDs")
            defaults.set(["uid-a": "Headset A"], forKey: "cachedDeviceNames")
            defaults.set(true, forKey: "hasCompletedInitialSelection")

            let migratedStore = PreferencesStore(defaults: defaults)
            check(migratedStore.savedDevices.count == 2, "Should migrate two legacy devices")
            check(migratedStore.savedDevices.first?.name == "Headset A", "Should preserve cached display name")
            check(migratedStore.savedDevices.allSatisfy(\.wasSelected), "Migrated devices preserve selection state")
            check(defaults.object(forKey: "selectedDeviceUIDs") == nil, "Legacy selectedDeviceUIDs key should be cleaned up")
            check(defaults.object(forKey: "hasCompletedInitialSelection") == nil, "Legacy initial selection key should be cleaned up")

            migratedStore.savedDevices = []
            let reopened = PreferencesStore(defaults: defaults)
            check(reopened.savedDevices.isEmpty, "Cleared savedDevices must remain empty across restarts")
        }

        // 3. Selection vs Saved separation.
        do {
            let suite = "io.github.vcme86.mic-stay.tests.saved.\(UUID().uuidString)"
            let defaults = makeIsolatedDefaults(suite: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = PreferencesStore(defaults: defaults)
            store.toggleSaved(uid: "bt-1", name: "Headset", transport: .bluetooth, isCurrentlySelected: true)
            check(store.savedDevices.first { $0.uid == "bt-1" }?.wasSelected == true, "Saving selected device retains selected flag")

            store.updateSavedSelection(uid: "bt-1", isSelected: false)
            check(store.savedDevices.first { $0.uid == "bt-1" }?.wasSelected == false, "Unselecting updates persisted saved choice")

            store.updateSavedSelection(uid: "unsaved-usb", isSelected: true)
            check(!store.savedDevices.contains { $0.uid == "unsaved-usb" }, "Updating selection for unsaved device must not implicitly save it")
        }

        // 4. Bilingual string alignment.
        do {
            let zh = L10n(language: .zh)
            let en = L10n(language: .en)
            check(zh.statusActive(activeCount: 1, totalSelected: 1) == "已生效 · 1 台设备", "ZH single active string")
            check(en.statusActive(activeCount: 1, totalSelected: 1) == "Active · 1 Device", "EN single active string")
            check(zh.statusActive(activeCount: 2, totalSelected: 3) == "已生效 · 2/3 台设备", "ZH partial active string")
            check(en.statusActive(activeCount: 2, totalSelected: 3) == "Active · 2/3 Devices", "EN partial active string")
            check(zh.enableAction == "启用功能" && en.enableAction == "Enable", "Action copy matches spec")
            check(zh.projectWebsite == "项目主页" && en.projectWebsite == "Project Page", "Project page copy matches feedback")
            check(zh.viewReleases == "发布页面" && en.viewReleases == "Releases", "Releases copy matches feedback")
        }

        // 5. C11 lock-free atomic stats helper only increments on non-empty status == 0 renders.
        do {
            let stats = UnsafeMutablePointer<MicStayRenderStats>.allocate(capacity: 1)
            defer {
                stats.deinitialize(count: 1)
                stats.deallocate()
            }
            micstay_stats_init(stats)
            micstay_stats_record(stats, 0, false)
            check(micstay_stats_count(stats) == 0, "Empty zero-frame render must not count as active delivery")

            micstay_stats_record(stats, -50, true)
            check(micstay_stats_count(stats) == 0, "Failed render must not increment renderCount")
            check(micstay_stats_status(stats) == -50, "Last status must reflect failure")

            micstay_stats_record(stats, 0, true)
            check(micstay_stats_count(stats) == 1 && micstay_stats_status(stats) == 0, "Successful non-empty render increments count")
        }

        // 6. Incomplete hardware snapshot merging preserves unconfirmed existing devices and adopts newly read devices.
        do {
            let devA = AudioInputDevice(id: AudioDeviceID(10), uid: "uid-a", name: "Mic A", transport: .bluetooth, inputChannels: 1, nominalSampleRate: 16_000)
            let devB = AudioInputDevice(id: AudioDeviceID(20), uid: "uid-b", name: "Mic B", transport: .usb, inputChannels: 2, nominalSampleRate: 48_000)
            let prev = AudioHardwareSnapshot(inputDevices: [devA], allDeviceIDsByUID: ["uid-a": AudioDeviceID(10)], isComplete: true)
            let incompleteWithNew = AudioHardwareSnapshot(inputDevices: [devB], allDeviceIDsByUID: ["uid-b": AudioDeviceID(20)], isComplete: false)

            let merged = mergeHardwareSnapshot(previous: prev, current: incompleteWithNew)
            check(merged.inputDevices.map(\.uid) == ["uid-a", "uid-b"], "Incomplete snapshot must retain unconfirmed device A while adding newly read device B")
            check(merged.allDeviceIDsByUID["uid-a"] == AudioDeviceID(10), "Unconfirmed device ID remains tracked for listeners")
            check(merged.allDeviceIDsByUID["uid-b"] == AudioDeviceID(20), "New device ID is included")

            let completeDrop = AudioHardwareSnapshot(inputDevices: [devB], allDeviceIDsByUID: ["uid-b": AudioDeviceID(20)], isComplete: true)
            let cleared = mergeHardwareSnapshot(previous: merged, current: completeDrop)
            check(cleared.inputDevices.map(\.uid) == ["uid-b"], "Complete snapshot removes truly disconnected device A")
        }

        // 7. MicStreamKeeper raw-only creation, retry accounting on attemptedUIDs, and unready format guard.
        do {
            let keeper = MicStreamKeeper()
            let dummyDevice = AudioInputDevice(
                id: AudioDeviceID(999_999),
                uid: "bt-a",
                name: "Test",
                transport: .bluetooth,
                inputChannels: 1,
                nominalSampleRate: 48_000
            )
            let zeroRateDevice = AudioInputDevice(
                id: AudioDeviceID(999_999),
                uid: "bt-a",
                name: "Test",
                transport: .bluetooth,
                inputChannels: 1,
                nominalSampleRate: 0
            )

            let skippedAttempts = keeper.reconcile(
                enabled: true,
                selectedUIDs: ["bt-a"],
                rawInputDevices: [dummyDevice],
                isSnapshotComplete: true,
                skipCreationForUIDs: ["bt-a"]
            )
            check(skippedAttempts.isEmpty, "Skipped UID must not report creation attempt")
            check(keeper.executionState(for: "bt-a") == nil, "Skipped UID must not create a session")
            check(!keeper.hasStartingSessions, "No starting session when creation is skipped")

            let unreadyAttempts = keeper.reconcile(
                enabled: true,
                selectedUIDs: ["bt-a"],
                rawInputDevices: [zeroRateDevice],
                isSnapshotComplete: true
            )
            check(unreadyAttempts.isEmpty, "Unready zero-rate format must not count as a session creation attempt")
            check(keeper.executionState(for: "bt-a") == nil, "Unready format must not mark failed before attempting creation")

            let realAttempt = keeper.reconcile(
                enabled: true,
                selectedUIDs: ["bt-a"],
                rawInputDevices: [dummyDevice],
                isSnapshotComplete: true
            )
            check(realAttempt == ["bt-a"], "Valid format entering MicStreamSession init reports creation attempt")
            check(keeper.executionState(for: "bt-a") == .failed, "Unreachable device transitions to failed")

            // Incomplete snapshot missing bt-a must not drop failure/state or create from stale data.
            let emptyAttempt = keeper.reconcile(
                enabled: true,
                selectedUIDs: ["bt-a"],
                rawInputDevices: [],
                isSnapshotComplete: false
            )
            check(emptyAttempt.isEmpty, "Incomplete empty snapshot must not attempt stream creation")

            keeper.stopUnselectedSessions(keeping: [])
            check(keeper.executionState(for: "bt-a") == nil, "stopUnselectedSessions clears unselected failure")

            keeper.reconcile(enabled: false, selectedUIDs: [], rawInputDevices: [], isSnapshotComplete: true)
            check(keeper.failedUIDs.isEmpty && !keeper.hasSessions, "Explicit disable clears state without hardware snapshot")
        }

        print("All MicStay unit tests passed.")
    }
}
