import AVFoundation
import AppKit
import ServiceManagement

/// Coordinates menu bar UI, device selection/persistence separation, CoreAudio events, and lifecycle handling.
final class StatusBarController: NSObject, NSMenuDelegate {
    private enum Links {
        static let projectHomepage = URL(string: "https://github.com/vcme86/mic-stay")!
        static let releasesPage = URL(string: "https://github.com/vcme86/mic-stay/releases")!
    }

    private struct DeviceRetryState {
        var attempts = 0
        var nextRetryAt: Date?
    }

    private let preferences = PreferencesStore()
    private let catalog = AudioDeviceCatalog()
    private let keeper = MicStreamKeeper()

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    // In-memory state for the active process session.
    private var selectedUIDs: Set<String> = []
    private var sessionKnownNames: [String: String] = [:]
    private var sessionKnownTransports: [String: AudioTransportKind] = [:]
    private var lastKnownSnapshot = AudioHardwareSnapshot(inputDevices: [], allDeviceIDsByUID: [:], isComplete: true)

    private var isSystemSleeping = false
    private var pendingEnableAfterPermission = false
    private var pendingReconcileWorkItem: DispatchWorkItem?
    private var pendingConfirmWorkItem: DispatchWorkItem?
    private var forceRecreatePending = false

    private var retryStateByUID: [String: DeviceRetryState] = [:]
    private var hardwareRecoveryChecksRemaining = 0
    private var wasAnyDeviceActivePreviously = false

    private var healthTimer: DispatchSourceTimer?
    private weak var statusLineMenuItem: NSMenuItem?

    private let maxRetriesPerUID = 2

    func start() {
        _ = AudioDeviceCatalog.configureSleepingIsAllowed()

        // Restore saved devices and their saved selection state; never select un-saved devices across launches.
        let saved = preferences.savedDevices
        selectedUIDs = Set(saved.filter(\.wasSelected).map(\.uid))
        for item in saved {
            sessionKnownNames[item.uid] = item.name
            sessionKnownTransports[item.uid] = item.transport
        }

        // Never claim enabled or silently prompt microphone permission at launch without valid targets and auth.
        if selectedUIDs.isEmpty || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            preferences.isEnabled = false
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        catalog.startMonitoring { [weak self] event in
            self?.handleHardwareEvent(event)
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )

        reconcileNow()
    }

    deinit {
        cancelPendingReconcile()
        cancelPendingConfirmation()
        stopHealthTimer()
        catalog.stopMonitoring()
        keeper.stopAll()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        reconcileNow(allowStartingRetries: false)
        rebuildMenu()
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        if preferences.isEnabled {
            preferences.isEnabled = false
            pendingEnableAfterPermission = false
            cancelPendingReconcile()
            retryStateByUID.removeAll()
            hardwareRecoveryChecksRemaining = 0
            wasAnyDeviceActivePreviously = false
            reconcileNow()
            return
        }

        guard !selectedUIDs.isEmpty else {
            preferences.isEnabled = false
            refreshStatusDisplay()
            return
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch authStatus {
        case .authorized:
            preferences.isEnabled = true
            retryStateByUID.removeAll()
            wasAnyDeviceActivePreviously = false
            reconcileNow()
        case .notDetermined:
            guard !pendingEnableAfterPermission else { return }
            pendingEnableAfterPermission = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let shouldProceed = self.pendingEnableAfterPermission
                    self.pendingEnableAfterPermission = false
                    if granted && shouldProceed && !self.isSystemSleeping && !self.selectedUIDs.isEmpty {
                        self.preferences.isEnabled = true
                        self.retryStateByUID.removeAll()
                        self.wasAnyDeviceActivePreviously = false
                    } else {
                        self.preferences.isEnabled = false
                    }
                    self.reconcileNow()
                }
            }
        case .denied, .restricted:
            preferences.isEnabled = false
            refreshStatusDisplay()
        @unknown default:
            preferences.isEnabled = false
            refreshStatusDisplay()
        }
    }

    @objc private func toggleDeviceSelection(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }

        if selectedUIDs.contains(uid) {
            selectedUIDs.remove(uid)
        } else {
            selectedUIDs.insert(uid)
        }
        retryStateByUID.removeValue(forKey: uid)

        preferences.updateSavedSelection(uid: uid, isSelected: selectedUIDs.contains(uid))

        if selectedUIDs.isEmpty {
            preferences.isEnabled = false
            pendingEnableAfterPermission = false
            cancelPendingReconcile()
            retryStateByUID.removeAll()
            hardwareRecoveryChecksRemaining = 0
            wasAnyDeviceActivePreviously = false
        }

        reconcileNow()
    }

    @objc private func toggleSavedDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        let name = sessionKnownNames[uid] ?? uid
        let transport = sessionKnownTransports[uid] ?? .other

        preferences.toggleSaved(
            uid: uid,
            name: name,
            transport: transport,
            isCurrentlySelected: selectedUIDs.contains(uid)
        )
        // Updating saved state must never stop active streams or alter current selection.
        refreshStatusDisplay()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled:
            do {
                try service.unregister()
            } catch {
                NSLog("MicStay: SMAppService.unregister failed: %@", error.localizedDescription)
            }
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
        case .notRegistered, .notFound:
            do {
                try service.register()
            } catch {
                NSLog("MicStay: SMAppService.register failed: %@", error.localizedDescription)
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        @unknown default:
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshStatusDisplay()
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let language = AppLanguage(rawValue: raw)
        else {
            return
        }
        preferences.language = language
        refreshStatusDisplay()
    }

    @objc private func openMicrophonePrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func openProjectWebsite() {
        NSWorkspace.shared.open(Links.projectHomepage)
    }

    @objc private func openReleasesPage() {
        NSWorkspace.shared.open(Links.releasesPage)
    }

    @objc private func quitApp() {
        cancelPendingReconcile()
        cancelPendingConfirmation()
        stopHealthTimer()
        catalog.stopMonitoring()
        keeper.stopAll()
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Lifecycle & Hardware Notifications

    @objc private func handleSystemWillSleep() {
        isSystemSleeping = true
        pendingEnableAfterPermission = false
        cancelPendingReconcile()
        cancelPendingConfirmation()
        stopHealthTimer()
        keeper.stopAll()
        refreshStatusDisplay()
    }

    @objc private func handleSystemDidWake() {
        isSystemSleeping = false
        // Re-apply sleep allowance and reinstall system listeners in case coreaudiod reset during sleep.
        _ = AudioDeviceCatalog.configureSleepingIsAllowed()
        catalog.resetMonitoringAfterServiceRestart()
        retryStateByUID.removeAll()
        hardwareRecoveryChecksRemaining = preferences.isEnabled && !selectedUIDs.isEmpty ? 2 : 0
        // Give Bluetooth controllers and coreaudiod time to reinitialize before restoring streams.
        scheduleReconcile(delay: 1.5)
    }

    @objc private func handleApplicationDidBecomeActive() {
        reconcileNow(allowStartingRetries: false)
    }

    private func handleHardwareEvent(_ event: AudioHardwareEvent) {
        guard !isSystemSleeping else { return }

        switch event {
        case .serviceRestarted:
            _ = AudioDeviceCatalog.configureSleepingIsAllowed()
            catalog.resetMonitoringAfterServiceRestart()
            retryStateByUID.removeAll()
            hardwareRecoveryChecksRemaining = preferences.isEnabled && !selectedUIDs.isEmpty ? 2 : 0
            scheduleReconcile(delay: 0.6, forceRecreate: true)
        case .devicesChanged:
            scheduleReconcile(delay: 0.35)
        case .targetDeviceChanged:
            scheduleReconcile(delay: 0.25)
        }
    }

    // MARK: - Reconciliation & Health Check

    private func cancelPendingReconcile() {
        pendingReconcileWorkItem?.cancel()
        pendingReconcileWorkItem = nil
    }

    private func scheduleReconcile(delay: TimeInterval, forceRecreate: Bool = false) {
        guard !isSystemSleeping else { return }
        if forceRecreate {
            forceRecreatePending = true
        }
        cancelPendingReconcile()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReconcileWorkItem = nil
            self.reconcileNow()
        }
        pendingReconcileWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func reconcileNow(allowStartingRetries: Bool = true) {
        guard !isSystemSleeping else { return }

        let forceRecreate = forceRecreatePending
        forceRecreatePending = false

        // Apply explicit disable, permission revocation, or device deselection before reading hardware snapshots.
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if selectedUIDs.isEmpty || (authStatus != .authorized && preferences.isEnabled) {
            preferences.isEnabled = false
        }

        let shouldRun = preferences.isEnabled && authStatus == .authorized && !selectedUIDs.isEmpty
        if !shouldRun {
            cancelPendingReconcile()
            keeper.reconcile(enabled: false, selectedUIDs: [], rawInputDevices: [], isSnapshotComplete: true)
            catalog.updateTargetDeviceListeners([], removeMissing: true)
        } else {
            keeper.stopUnselectedSessions(keeping: selectedUIDs)
        }

        let previousInputByUID = Dictionary(uniqueKeysWithValues: lastKnownSnapshot.inputDevices.map { ($0.uid, $0) })
        let rawSnapshot = catalog.snapshot()
        let rawInputByUID = Dictionary(uniqueKeysWithValues: rawSnapshot.inputDevices.map { ($0.uid, $0) })
        let mergedSnapshot = mergeHardwareSnapshot(previous: lastKnownSnapshot, current: rawSnapshot)
        lastKnownSnapshot = mergedSnapshot

        for device in mergedSnapshot.inputDevices {
            sessionKnownNames[device.uid] = device.name
            sessionKnownTransports[device.uid] = device.transport
        }
        preferences.updateSavedMetadata(from: mergedSnapshot.inputDevices)

        // Reset retry state only on confirmed disconnects or meaningful hardware format/ID changes (never name-only or rate=0).
        for uid in selectedUIDs {
            if rawSnapshot.isComplete && rawSnapshot.allDeviceIDsByUID[uid] == nil {
                retryStateByUID.removeValue(forKey: uid)
            } else if let curr = rawInputByUID[uid], curr.hasValidInputFormat {
                if let prev = previousInputByUID[uid], prev.hasValidInputFormat {
                    let changedFormat = curr.id != prev.id
                        || curr.inputChannels != prev.inputChannels
                        || curr.nominalSampleRate != prev.nominalSampleRate
                    if changedFormat {
                        retryStateByUID.removeValue(forKey: uid)
                    }
                } else {
                    retryStateByUID.removeValue(forKey: uid)
                }
            }
        }

        // Attach listeners for selected devices seen in current HAL snapshot; retain existing listeners on incomplete snapshots.
        if shouldRun {
            let currentTargetIDs = Set(selectedUIDs.compactMap { rawSnapshot.allDeviceIDsByUID[$0] })
            catalog.updateTargetDeviceListeners(currentTargetIDs, removeMissing: rawSnapshot.isComplete)
        }

        let now = Date()
        var dueRetryUIDs: Set<String> = []
        if allowStartingRetries && shouldRun {
            for uid in selectedUIDs {
                if let state = retryStateByUID[uid], let nextAt = state.nextRetryAt, nextAt <= now {
                    dueRetryUIDs.insert(uid)
                }
            }
        }

        if shouldRun {
            var blockedUIDs: Set<String> = []
            for (uid, state) in retryStateByUID where !dueRetryUIDs.contains(uid) {
                if state.nextRetryAt != nil || state.attempts >= maxRetriesPerUID {
                    blockedUIDs.insert(uid)
                }
            }

            let attemptedUIDs = keeper.reconcile(
                enabled: true,
                selectedUIDs: selectedUIDs,
                rawInputDevices: rawSnapshot.inputDevices,
                isSnapshotComplete: rawSnapshot.isComplete,
                forceRecreateAll: forceRecreate,
                skipCreationForUIDs: blockedUIDs
            )

            // Consume a retry attempt only when MicStreamSession construction actually ran; otherwise clear the due reservation.
            for uid in dueRetryUIDs {
                var state = retryStateByUID[uid] ?? DeviceRetryState()
                state.nextRetryAt = nil
                if attemptedUIDs.contains(uid) {
                    state.attempts += 1
                }
                retryStateByUID[uid] = state
            }

            _ = keeper.confirmActiveRenders()
        }

        if keeper.activeSessionCount > 0 {
            wasAnyDeviceActivePreviously = true
        }

        for uid in selectedUIDs {
            if case .active = keeper.executionState(for: uid) {
                retryStateByUID.removeValue(forKey: uid)
            }
        }

        if allowStartingRetries && shouldRun && !keeper.hasReachedTeardownLimit {
            var nextDelay: TimeInterval?

            // 1. Bounded per-UID retry only for actual session start/health failures with valid raw format.
            for uid in selectedUIDs {
                guard !keeper.quarantinedUIDs.contains(uid),
                      rawInputByUID[uid]?.hasValidInputFormat == true,
                      case .failed = keeper.executionState(for: uid)
                else {
                    continue
                }
                if let delay = scheduleRetryStateIfAllowed(for: uid, now: now) {
                    nextDelay = min(nextDelay ?? delay, delay)
                }
            }

            // 2. Bounded post-wake / post-service-restart recovery window driven strictly by current rawSnapshot readiness.
            if nextDelay == nil && hardwareRecoveryChecksRemaining > 0 {
                let rawReadyUIDs = Set(rawSnapshot.inputDevices.filter(\.hasValidInputFormat).map(\.uid))
                let anySelectedUnready = selectedUIDs.contains { !rawReadyUIDs.contains($0) }
                if anySelectedUnready {
                    hardwareRecoveryChecksRemaining -= 1
                    nextDelay = 1.5
                } else {
                    hardwareRecoveryChecksRemaining = 0
                }
            }

            if let delay = nextDelay {
                scheduleReconcile(delay: delay)
            }
        }

        syncHealthTimer()
        refreshStatusDisplay()
    }

    private func scheduleRetryStateIfAllowed(for uid: String, now: Date) -> TimeInterval? {
        var state = retryStateByUID[uid] ?? DeviceRetryState()
        if let nextAt = state.nextRetryAt {
            return max(0.1, nextAt.timeIntervalSince(now))
        }
        guard state.attempts < maxRetriesPerUID else {
            return nil
        }
        state.nextRetryAt = now.addingTimeInterval(1.5)
        retryStateByUID[uid] = state
        return 1.5
    }

    private func syncHealthTimer() {
        let shouldMonitor = keeper.hasSessions && !isSystemSleeping
        if !shouldMonitor {
            cancelPendingConfirmation()
            stopHealthTimer()
            return
        }

        if keeper.hasStartingSessions {
            if pendingConfirmWorkItem == nil {
                scheduleQuickRenderConfirmation(delay: 0.25)
            }
        } else {
            cancelPendingConfirmation()
        }

        guard healthTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 5.0, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.runHealthCheck()
        }
        healthTimer = timer
        timer.resume()
    }

    private func cancelPendingConfirmation() {
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
    }

    private func scheduleQuickRenderConfirmation(delay: TimeInterval) {
        cancelPendingConfirmation()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isSystemSleeping else { return }
            self.pendingConfirmWorkItem = nil
            if self.keeper.confirmActiveRenders() {
                self.wasAnyDeviceActivePreviously = true
                self.refreshStatusDisplay()
            }
            if self.keeper.hasStartingSessions {
                self.scheduleQuickRenderConfirmation(delay: 0.6)
            }
        }
        pendingConfirmWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func stopHealthTimer() {
        healthTimer?.cancel()
        healthTimer = nil
    }

    private func runHealthCheck() {
        guard !isSystemSleeping else {
            stopHealthTimer()
            return
        }
        let result = keeper.evaluateHealth(startupGraceSeconds: 4.0)
        if !keeper.hasStartingSessions {
            cancelPendingConfirmation()
        }
        if result.becameActive {
            wasAnyDeviceActivePreviously = true
            refreshStatusDisplay()
        }
        if !result.failedUIDs.isEmpty {
            let now = Date()
            var earliestDelay: TimeInterval?
            for uid in result.failedUIDs {
                if let delay = scheduleRetryStateIfAllowed(for: uid, now: now) {
                    earliestDelay = min(earliestDelay ?? delay, delay)
                }
            }
            reconcileNow(allowStartingRetries: false)
            if let delay = earliestDelay, !isSystemSleeping && preferences.isEnabled && !keeper.hasReachedTeardownLimit {
                scheduleReconcile(delay: delay)
                refreshStatusDisplay()
            }
        } else if !keeper.hasSessions {
            stopHealthTimer()
            refreshStatusDisplay()
        }
    }

    // MARK: - UI Rendering

    private func refreshStatusDisplay() {
        guard let button = statusItem.button else { return }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let activeCount = keeper.activeSessionCount
        let symbolName: String

        if !preferences.isEnabled || authStatus == .denied || authStatus == .restricted || selectedUIDs.isEmpty {
            symbolName = "mic.slash"
        } else if activeCount > 0 {
            symbolName = "mic.fill"
        } else {
            symbolName = "mic"
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MicStay") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = activeCount > 0 ? "Mic:ON" : "Mic"
        }

        let statusText = currentStatusText()
        statusLineMenuItem?.title = statusText
        button.toolTip = statusText
    }

    private func currentStatusText() -> String {
        let l10n = L10n(language: preferences.language)
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        if authStatus == .denied || authStatus == .restricted {
            return l10n.statusPermissionRequired
        }
        if selectedUIDs.isEmpty {
            return l10n.statusNoDevicesSelected
        }
        if !preferences.isEnabled {
            return l10n.statusDisabled
        }
        if keeper.hasReachedTeardownLimit {
            return l10n.statusRestartRequired
        }

        var activeCount = 0
        var startingCount = 0
        var failedCount = 0
        var connectedCount = 0

        for uid in selectedUIDs {
            if lastKnownSnapshot.allDeviceIDsByUID[uid] != nil {
                connectedCount += 1
            }
            switch keeper.executionState(for: uid) {
            case .active:
                activeCount += 1
            case .starting:
                startingCount += 1
            case .failed:
                failedCount += 1
            case nil:
                break
            }
        }

        if activeCount > 0 {
            return l10n.statusActive(activeCount: activeCount, totalSelected: selectedUIDs.count)
        }
        if startingCount > 0 {
            return l10n.statusStarting
        }
        if connectedCount == 0 {
            return l10n.statusWaitingForDevices(count: selectedUIDs.count)
        }
        if pendingReconcileWorkItem != nil {
            return l10n.statusRecovering
        }
        if failedCount > 0 {
            return wasAnyDeviceActivePreviously ? l10n.statusRuntimeError : l10n.statusFailedToStart
        }
        return l10n.statusWaitingForDevices(count: selectedUIDs.count)
    }

    private func rebuildMenu() {
        let l10n = L10n(language: preferences.language)
        menu.removeAllItems()

        let statusLine = NSMenuItem(title: currentStatusText(), action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        statusLineMenuItem = statusLine
        menu.addItem(statusLine)

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .denied || authStatus == .restricted {
            let openPrivacy = NSMenuItem(
                title: l10n.openMicrophoneSettings,
                action: #selector(openMicrophonePrivacySettings),
                keyEquivalent: ""
            )
            openPrivacy.target = self
            menu.addItem(openPrivacy)
        }

        let toggleTitle = preferences.isEnabled ? l10n.disableAction : l10n.enableAction
        let toggleItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        toggleItem.target = self
        let canToggle = preferences.isEnabled
            || (!selectedUIDs.isEmpty && authStatus != .denied && authStatus != .restricted)
        toggleItem.isEnabled = canToggle
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let sectionHeader: NSMenuItem
        if #available(macOS 14.0, *) {
            sectionHeader = NSMenuItem.sectionHeader(title: l10n.inputDevicesHeader)
        } else {
            let item = NSMenuItem(title: l10n.inputDevicesHeader, action: nil, keyEquivalent: "")
            item.isEnabled = false
            sectionHeader = item
        }
        menu.addItem(sectionHeader)

        let savedByUID = Dictionary(uniqueKeysWithValues: preferences.savedDevices.map { ($0.uid, $0) })
        let inputDevices = lastKnownSnapshot.inputDevices
        let inputUIDs = Set(inputDevices.map(\.uid))

        // Show known inputs first, then tracked devices without a current input entry.
        let otherUIDs = selectedUIDs.union(savedByUID.keys).subtracting(inputUIDs)
        let otherDevices: [(uid: String, name: String, transport: AudioTransportKind)] = otherUIDs.map { uid in
            let name = sessionKnownNames[uid] ?? savedByUID[uid]?.name ?? uid
            let transport = sessionKnownTransports[uid] ?? savedByUID[uid]?.transport ?? .other
            return (uid, name, transport)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.uid < rhs.uid
        }
        let deviceRows = inputDevices.map { (uid: $0.uid, name: $0.name, transport: $0.transport) } + otherDevices

        if deviceRows.isEmpty {
            let emptyItem = NSMenuItem(title: l10n.noInputDevices, action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for device in deviceRows {
                let item = makeDeviceMenuItem(
                    uid: device.uid,
                    name: device.name,
                    transport: device.transport,
                    isConnected: lastKnownSnapshot.allDeviceIDsByUID[device.uid] != nil,
                    isSaved: savedByUID[device.uid] != nil,
                    l10n: l10n
                )
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        // Single Save Management submenu covering both connected and offline saved/selected devices.
        let saveMenuItem = NSMenuItem(title: l10n.manageSavedDevices, action: nil, keyEquivalent: "")
        let saveSubmenu = NSMenu()
        saveSubmenu.autoenablesItems = false
        if deviceRows.isEmpty {
            let emptyManage = NSMenuItem(title: l10n.noDevicesToManage, action: nil, keyEquivalent: "")
            emptyManage.isEnabled = false
            saveSubmenu.addItem(emptyManage)
        } else {
            for row in deviceRows {
                let title = lastKnownSnapshot.allDeviceIDsByUID[row.uid] != nil
                    ? row.name
                    : "\(row.name) · \(l10n.tagOffline)"
                let subItem = NSMenuItem(
                    title: title,
                    action: #selector(toggleSavedDevice(_:)),
                    keyEquivalent: ""
                )
                subItem.target = self
                subItem.representedObject = row.uid
                subItem.state = savedByUID[row.uid] != nil ? .on : .off
                subItem.image = transportMenuIcon(for: row.transport)
                saveSubmenu.addItem(subItem)
            }
        }
        saveMenuItem.submenu = saveSubmenu
        menu.addItem(saveMenuItem)

        // Launch at Login directly backed by SMAppService.mainApp status.
        let loginStatus = SMAppService.mainApp.status
        let loginTitle = loginStatus == .requiresApproval
            ? l10n.launchAtLoginNeedsApproval
            : l10n.launchAtLogin
        let loginItem = NSMenuItem(
            title: loginTitle,
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = loginStatus == .enabled ? .on : .off
        menu.addItem(loginItem)

        let languageItem = NSMenuItem(title: l10n.languageMenuTitle, action: nil, keyEquivalent: "")
        let languageSubmenu = NSMenu()
        languageSubmenu.autoenablesItems = false
        for option in AppLanguage.allCases {
            let optionItem = NSMenuItem(
                title: l10n.languageOptionTitle(for: option),
                action: #selector(selectLanguage(_:)),
                keyEquivalent: ""
            )
            optionItem.target = self
            optionItem.representedObject = option.rawValue
            optionItem.state = preferences.language == option ? .on : .off
            languageSubmenu.addItem(optionItem)
        }
        languageItem.submenu = languageSubmenu
        menu.addItem(languageItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: l10n.aboutMenuTitle, action: nil, keyEquivalent: "")
        let aboutSubmenu = NSMenu()
        aboutSubmenu.autoenablesItems = false

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let versionItem = NSMenuItem(title: l10n.versionLabel(version), action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        aboutSubmenu.addItem(versionItem)

        let homepageItem = NSMenuItem(
            title: l10n.projectWebsite,
            action: #selector(openProjectWebsite),
            keyEquivalent: ""
        )
        homepageItem.target = self
        aboutSubmenu.addItem(homepageItem)

        let releasesItem = NSMenuItem(
            title: l10n.viewReleases,
            action: #selector(openReleasesPage),
            keyEquivalent: ""
        )
        releasesItem.target = self
        aboutSubmenu.addItem(releasesItem)

        aboutItem.submenu = aboutSubmenu
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(title: l10n.quitApp, action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func makeDeviceMenuItem(
        uid: String,
        name: String,
        transport: AudioTransportKind,
        isConnected: Bool,
        isSaved: Bool,
        l10n: L10n
    ) -> NSMenuItem {
        let isSelected = selectedUIDs.contains(uid)
        var tags: [String] = []
        if isSaved {
            tags.append(l10n.tagSaved)
        }
        if !isConnected {
            tags.append(l10n.tagOffline)
        } else if preferences.isEnabled && isSelected {
            switch keeper.executionState(for: uid) {
            case .active:
                tags.append(l10n.tagActive)
            case .starting:
                tags.append(l10n.tagStarting)
            case .failed:
                tags.append(l10n.tagFailed)
            case nil:
                break
            }
        }

        let title = tags.isEmpty ? name : "\(name) · \(tags.joined(separator: " · "))"
        let item = NSMenuItem(
            title: title,
            action: #selector(toggleDeviceSelection(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = uid
        item.state = isSelected ? .on : .off
        item.image = transportMenuIcon(for: transport)
        return item
    }

    private func transportMenuIcon(for transport: AudioTransportKind) -> NSImage? {
        guard let image = NSImage(systemSymbolName: transport.sfSymbolName, accessibilityDescription: nil) else {
            return nil
        }
        image.isTemplate = true
        return image
    }
}
