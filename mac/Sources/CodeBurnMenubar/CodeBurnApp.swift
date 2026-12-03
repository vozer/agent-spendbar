import Foundation
import CoreGraphics
import SwiftUI
import AppKit
import Observation
import ServiceManagement
import UserNotifications

private let refreshIntervalSeconds: UInt64 = 30
private let forceRefreshWatchdogSeconds: TimeInterval = 90
private let refreshLoopWatchdogSeconds: TimeInterval = 90
private let statusPayloadRefreshWatchdogSeconds: TimeInterval = 60
private let refreshRateLimitSeconds: TimeInterval = 5
private let interactiveQuotaRefreshFloorSeconds: TimeInterval = 30
private let statusItemWidth: CGFloat = NSStatusItem.variableLength
private let popoverWidth: CGFloat = 320
private let popoverHeight: CGFloat = 300
private let menubarTitleFontSize: CGFloat = 13

struct MenubarIndicatorItem: Equatable, Sendable {
    let id: String
    let label: String
    let percentage: String
    let estimated: Bool
    let stale: Bool
    let accessibilityLabel: String
    let tooltipSummary: String
}

enum SubscriptionRefreshBackoff {
    static let initialDelaySeconds: TimeInterval = TimeInterval(refreshIntervalSeconds)
    static let maxJitterSeconds: TimeInterval = 5

    static func delay(
        failureCount: Int,
        cadence: TimeInterval,
        jitterUnit: Double
    ) -> TimeInterval {
        guard cadence > 0 else { return 0 }

        let exponent = min(max(failureCount, 1) - 1, 10)
        let exponential = min(cadence, initialDelaySeconds * pow(2, Double(exponent)))
        let normalizedJitter = min(max(jitterUnit, 0), 1)
        let jitter = normalizedJitter * min(maxJitterSeconds, cadence)
        return min(cadence, exponential + jitter)
    }
}

@main
struct CodeBurnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // The Settings scene gives us a real macOS Settings window with the
        // standard ⌘, shortcut and the menubar "Settings…" item. Provider tabs
        // (Claude today, Codex/Cursor/etc. in follow-ups) live inside SettingsView.
        Settings {
            SettingsView()
                .environment(delegate.store)
                .environment(delegate.updateChecker)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusItemPlacementRecoveryTask: Task<Void, Never>?
    private var popover: NSPopover!
    private var capacityDockController: CapacityDockController?
    private var remoteCommandObserver: DefaultsKeyObserver?
    private var languageObserver: DefaultsKeyObserver?
    private var rightClickMonitor: Any?
    private var lastContextMenuPresentedAt: Date = .distantPast
    /// Held only while the right-click menu is open. Cleared in menuDidClose so
    /// left-click goes back to the popover action instead of re-showing the menu.
    private var contextMenu: NSMenu?
    fileprivate let store = AppStore()
    let updateChecker = UpdateChecker()
    /// Bounds status staleness under App Nap: the 30s timer can be coalesced
    /// once the app naps (no permanent activity assertion anymore, #647), so
    /// this system-scheduled activity guarantees a tick attempt every few
    /// minutes. It goes through the same cadence gate as every other tick.
    private var napBackstop: NSBackgroundActivityScheduler?
    private var pendingRefreshWork: DispatchWorkItem?
    private var refreshTimer: DispatchSourceTimer?
    private var forceRefreshTask: Task<Void, Never>?
    private var forceRefreshStartedAt: Date?
    private var forceRefreshGeneration: UInt64 = 0
    private var statusPayloadRefreshTask: Task<Void, Never>?
    private var statusPayloadRefreshStartedAt: Date?
    private var statusPayloadRefreshGeneration: UInt64 = 0
    private var manualRefreshTask: Task<Void, Never>?
    private var manualRefreshGeneration: UInt64 = 0
    private var claudeQuotaRefreshTask: Task<Bool, Never>?
    private var codexQuotaRefreshTask: Task<Bool, Never>?
    private var refreshLoopHeartbeatAt: Date = .distantPast
    private var providerSettingsObserver: NSObjectProtocol?
    private let cursorSafeStorage = CursorSafeStorage()
    private var cursorReading: CursorPersonalSpendService.Reading?
    private var cursorScope: CursorAppSessionStore.PersonalSpendContext?
    private var cursorReadingStale = false
    private var cursorUsesEstimate = false
    private var cursorRefreshTask: Task<Void, Never>?
    private var cursorNextAttempt: Date = .distantPast
    private var cursorRateLimitedUntil: Date = .distantPast
    private var cursorConnectQueued = false

    func applicationWillTerminate(_ notification: Notification) {
        // Bounded by its own timeout, so a slow network can never hold up quit.
        Telemetry.shared.flushOnQuit()
        // Synchronously, before the actor hop: the app can exit before a
        // detached Task is ever scheduled, and a serve child that outlives us
        // is the orphan in #1117. shutdown() still runs for the tidy case.
        ServeChildRegistry.shared.reapAll()
        Task { await ServeConnection.shared.shutdown() }
        stopStatusItemPlacementRecovery()
        capacityDockController?.stop()
        capacityDockController = nil
        if let providerSettingsObserver {
            NotificationCenter.default.removeObserver(providerSettingsObserver)
            self.providerSettingsObserver = nil
        }
        if let monitor = rightClickMonitor {
            NSEvent.removeMonitor(monitor)
            rightClickMonitor = nil
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Belt-and-suspenders for dev runs only: packaged builds ship
        // LSUIElement=true (package-app.sh / build-local.sh), so LaunchServices
        // starts the process at .accessory before main() runs and this call is
        // a measured no-op there (returns false, no state change — #868
        // analysis). What actually matters is that the policy NEVER
        // transitions while a live NSStatusItem exists: the .regular →
        // .accessory dance from #147 is what plausibly caused the ghost item
        // that 85b5728 fixed. Keep the policy pinned; see the activate() call
        // in applicationDidFinishLaunching for the other half of the story.
        NSApp.setActivationPolicy(.accessory)
    }

    private func observeSubscriptionDisconnect() {
        NotificationCenter.default.addObserver(
            forName: .codeBurnSubscriptionDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetSubscriptionCadenceAnchor()
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SingleInstanceGuard.enforceSingleInstance() else { return }
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = false
        ProcessInfo.processInfo.disableSuddenTermination()
        // Deliberately NO app-lifetime beginActivity here. A permanent
        // assertion opted the app out of App Nap forever, which kept the 30s
        // spawn loop running at full tilt on battery and with the display
        // off (#647). App Nap coalescing an idle tick is the desired
        // behavior; each in-flight refresh holds its own short .background
        // activity so a fetch is never napped mid-flight, and any user
        // interaction (popover open, wake) refreshes immediately.

        // Start the resident CLI early without an artificial query. The first
        // real status refresh becomes its only cold warm-up. See ServeConnection.
        Task { await ServeConnection.shared.ensureStarted() }
        // #868 experiment: restore only the activation half of the #147 fix.
        // Packaged builds ship LSUIElement=true, so the policy is .accessory
        // before main() runs and never transitions (the transition is what
        // plausibly caused the ghost item). Accessory apps can still activate,
        // which registers the app with the window server before the status
        // item is created - the effect #147 actually needed for #146.
        NSApp.activate(ignoringOtherApps: true)
        setupStatusItem()
        setupPopover()
        capacityDockController = CapacityDockController(store: store)
        capacityDockController?.start()
        observeStore()
        startRefreshLoop()
        startNapBackstop()
        setupWakeObservers()
        removeLegacyRefreshAgent()
        registerLoginItemIfNeeded()
        observeRemoteCommands()
        observeSubscriptionDisconnect()
        observeCapacityDockProviderSettingsRequests()
        setupUpdateNotifications()
        Telemetry.shared.start()
        updateChecker.settlePendingUpdate()
        Task { await updateChecker.poll() }
    }

    /// Delegate only: authorization is requested lazily by UpdateChecker the
    /// first time a notification would actually be posted.
    private func setupUpdateNotifications() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    private func observeCapacityDockProviderSettingsRequests() {
        providerSettingsObserver = NotificationCenter.default.addObserver(
            forName: .capacityDockOpenProviderSettings,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let providerID = notification.object as? String else { return }
            Task { @MainActor [weak self] in
                self?.store.settingsTab = providerID
                self?.openSettings()
            }
        }
    }

    private func setupWakeObservers() {
        // Pause the refresh loop while the machine is asleep. Without this,
        // Task.sleep keeps a wakeup pending across the suspension and the
        // loop tick fires the same instant the wake notifications do,
        // producing 2-3 concurrent CLI spawns within ms of every wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stopStatusItemPlacementRecovery()
                self?.prepareRefreshPipelineForSleep()
            }
        }

        // didWakeNotification + screensDidWakeNotification can both fire on
        // the same wake. forceRefreshTask squashes overlap; both notifications
        // still bypass the short manual-click rate limit so a just-before-sleep
        // refresh cannot block wake recovery.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverRefreshPipelineAfterInterruption(resetLoading: true, reason: "wake")
                self?.startStatusItemPlacementRecovery()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverRefreshPipelineAfterInterruption(resetLoading: true, reason: "screen wake")
                self?.startStatusItemPlacementRecovery()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stopStatusItemPlacementRecovery()
            }
        }
    }

    private func prepareRefreshPipelineForSleep() {
        // Leave the timer running: the kernel pauses it during sleep, and tearing
        // it down stranded the loop whenever a wake notification was missed.
        forceRefreshTask?.cancel()
        forceRefreshTask = nil
        forceRefreshStartedAt = nil
        forceRefreshGeneration &+= 1
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        manualRefreshGeneration &+= 1
        statusPayloadRefreshTask?.cancel()
        statusPayloadRefreshTask = nil
        statusPayloadRefreshStartedAt = nil
        statusPayloadRefreshGeneration &+= 1
        store.resetLoadingState()
        lastRefreshTime = .distantPast
    }

    private func recoverRefreshPipelineAfterInterruption(resetLoading: Bool, clearCache: Bool = false, reason: String) {
        if resetLoading {
            forceRefreshTask?.cancel()
            forceRefreshTask = nil
            forceRefreshStartedAt = nil
            forceRefreshGeneration &+= 1
            manualRefreshTask?.cancel()
            manualRefreshTask = nil
            manualRefreshGeneration &+= 1
            statusPayloadRefreshTask?.cancel()
            statusPayloadRefreshTask = nil
            statusPayloadRefreshStartedAt = nil
            statusPayloadRefreshGeneration &+= 1
            store.resetRefreshState(clearCache: clearCache)
        } else {
            _ = store.clearStaleLoadingIfNeeded()
        }
        let now = Date()
        let loopAge = now.timeIntervalSince(refreshLoopHeartbeatAt)
        if refreshTimer == nil || loopAge > refreshLoopWatchdogSeconds {
            if refreshTimer != nil {
                NSLog("CodeBurn: refresh loop stale for %ds after %@ - restarting", Int(loopAge), reason)
            }
            startRefreshLoop(forceQuotaOnStart: false)
        } else {
            // Manual cadence means no automatic spawns, wakes included; the
            // user refreshes via popover open or Refresh Now. The tick still
            // runs so stuck-state cleanup happens.
            runRefreshLoopTick(
                reason: reason,
                forcePayload: UsageRefreshCadence.current != .manual,
                forceQuota: false
            )
        }
    }

    // Earlier builds installed a launchd job that re-fetched data out of process.
    // macOS attributes a launchd-spawned binary differently from the LaunchServices
    // app, so it triggered its own "access data from other apps" prompt on every
    // run. Remove any such leftover job on upgrade; the in-app loop is the source of
    // truth and writes the badge backstop file itself.
    private func removeLegacyRefreshAgent() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let destPath = "\(home)/Library/LaunchAgents/com.codeburn.refresh.plist"
        guard fm.fileExists(atPath: destPath) else { return }

        let unload = Process()
        unload.launchPath = "/bin/launchctl"
        unload.arguments = ["unload", destPath]
        try? unload.run()
        unload.waitUntilExit()
        try? fm.removeItem(atPath: destPath)
    }

    /// The one key the desktop app's Plugins card writes to ask this app to go away. Quitting
    /// could be a signal, but dropping the login item cannot: `SMAppService.mainApp` only ever
    /// speaks for the app that calls it, so the app has to unregister itself before it goes.
    static let remoteCommandKey = "CodeBurnMenubarRemoteCommand"
    static let loginItemRegisteredKey = "codeburn.loginItemRegistered"
    static let loginItemBundlePathKey = "codeburn.loginItemBundlePath"

    private func observeRemoteCommands() {
        remoteCommandObserver = DefaultsKeyObserver(defaults: .standard, key: Self.remoteCommandKey) { [weak self] in
            Task { @MainActor [weak self] in self?.handleRemoteCommand() }
        }
        // A command written while this app was not running is answered at launch, not ignored.
        handleRemoteCommand()

        // The desktop app's language switch writes AppleLanguages into this app's
        // domain and nothing else. KVO on UserDefaults carries a write made by
        // another process (that is the whole reason the remote-command key works),
        // so the switch lands here while the app keeps running. It used to restart
        // instead, and every restart re-asked a Warp user for "access data from
        // other apps": that consent lasts only as long as the process does.
        languageObserver = DefaultsKeyObserver(defaults: .standard, key: LanguagePreference.defaultsKey) { [weak self] in
            Task { @MainActor [weak self] in self?.applyLanguage() }
        }
    }

    /// Re-point `L(_:)` and refresh everything that is not rebuilt on demand.
    /// The right-click menu is built from scratch each time it opens, and the
    /// Settings window and Capacity Dock rail rebuild their SwiftUI content off
    /// `LanguageGeneration`, which `L10n.use` bumps. That leaves the status item,
    /// whose title and tooltip are set once per refresh tick, and the popover,
    /// whose content is built once and kept until it closes.
    @MainActor
    private func applyLanguage() {
        // A language change rebuilds the rail's SwiftUI view, which destroys a
        // DragGesture in flight before it can report its end. Settle it first,
        // or the controller stays stuck mid-drag.
        capacityDockController?.settleActiveDrag()
        L10n.use(LanguagePreference.current())
        if popover?.isShown == true {
            // refreshStatusButton() refuses to touch the title while the popover
            // is anchored to the button, and the popover's own content was built
            // in the old language, so close it: popoverDidClose drops the content
            // view and refreshes the button.
            popover.performClose(nil)
        } else {
            // setupPopover builds the content once at launch and popoverDidClose
            // drops it, so the only stale copy is one that has never been shown.
            popover?.contentViewController = nil
        }
        refreshStatusButton()
    }

    @MainActor
    private func handleRemoteCommand() {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: Self.remoteCommandKey), !raw.isEmpty else { return }
        // Cleared before acting, so a command that outlives this process cannot quit the next one.
        defaults.removeObject(forKey: Self.remoteCommandKey)
        guard let command = MenubarRemoteCommand(rawValue: raw) else { return }
        if command.unregistersLoginItem {
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("CodeBurn: login item unregister failed: \(error.localizedDescription)")
            }
            defaults.removeObject(forKey: Self.loginItemRegisteredKey)
            defaults.removeObject(forKey: Self.loginItemBundlePathKey)
        }
        if command == .settings {
            openSettings()
            return
        }
        guard command.terminates else { return }
        NSApp.terminate(nil)
    }

    private func registerLoginItemIfNeeded() {
        let defaults = UserDefaults.standard
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        // Never persist Gatekeeper's temporary launch path as the login item.
        guard !bundlePath.contains("/AppTranslocation/") else { return }

        let previouslyRegistered = defaults.bool(forKey: Self.loginItemRegisteredKey)
        let registeredBundlePath = defaults.string(forKey: Self.loginItemBundlePathKey)
        let service = SMAppService.mainApp
        var replacingOldLocation = false

        // Registers in-process. The old path told System Events to make the login
        // item, which made macOS ask for Automation access on first launch (#1026).
        // No AppleScript fallback: a failure here must not bring that prompt back.
        do {
            if service.status == .enabled {
                guard registeredBundlePath != bundlePath else {
                    defaults.set(true, forKey: Self.loginItemRegisteredKey)
                    return
                }
                try service.unregister()
                replacingOldLocation = true
            } else {
                // A user-disabled login item stays disabled. A legacy registration
                // has no saved path, so migrate it only while it remains enabled.
                guard !previouslyRegistered else { return }
            }

            try service.register()
            defaults.set(true, forKey: Self.loginItemRegisteredKey)
            defaults.set(bundlePath, forKey: Self.loginItemBundlePathKey)
        } catch {
            if replacingOldLocation {
                defaults.removeObject(forKey: Self.loginItemRegisteredKey)
                defaults.removeObject(forKey: Self.loginItemBundlePathKey)
            }
            NSLog("CodeBurn: login item registration failed: \(error.localizedDescription)")
        }
    }

    private var lastRefreshTime: Date = .distantPast
    /// Anchors the shallow provider-root snapshot only after a complete usage
    /// refresh succeeds. It sits beside the cadence anchor so a failed fetch
    /// never makes a later unchanged tick look successful.
    private var lastSuccessfulUsageDataSnapshot: UsageDataSnapshot?
    private var lastSuccessfulUsageDataSnapshotAt: Date?

    private func recordSuccessfulUsageDataSnapshot() {
        lastSuccessfulUsageDataSnapshot = UsageDataChangeGuard.snapshot()
        lastSuccessfulUsageDataSnapshotAt = Date()
    }

    private func shouldSkipBackgroundUsageRefresh() -> Bool {
        let current = UsageDataChangeGuard.snapshot()
        let shouldSkip = UsageDataChangeGuard.shouldSkip(
            current: current,
            lastSuccessful: lastSuccessfulUsageDataSnapshot,
            lastSuccessAt: lastSuccessfulUsageDataSnapshotAt,
            force: false
        )
#if DEBUG
        if shouldSkip {
            NSLog("CodeBurn: skipping unchanged background usage refresh")
        }
#endif
        return shouldSkip
    }

    @discardableResult
    private func clearStaleForceRefreshIfNeeded(now: Date = Date()) -> Bool {
        if forceRefreshTask != nil {
            guard let started = forceRefreshStartedAt else {
                NSLog("CodeBurn: force refresh task had no start timestamp - clearing")
                forceRefreshTask?.cancel()
                forceRefreshTask = nil
                forceRefreshGeneration &+= 1
                store.resetLoadingState()
                return true
            }
            let elapsed = now.timeIntervalSince(started)
            guard elapsed > forceRefreshWatchdogSeconds else { return false }
            NSLog("CodeBurn: force refresh stuck for %ds - cancelling and restarting", Int(elapsed))
            forceRefreshTask?.cancel()
            forceRefreshTask = nil
            forceRefreshStartedAt = nil
            forceRefreshGeneration &+= 1
            store.resetLoadingState()
            return true
        }
        return false
    }

    @discardableResult
    private func clearStaleStatusPayloadRefreshIfNeeded(now: Date = Date()) -> Bool {
        if statusPayloadRefreshTask != nil {
            guard let started = statusPayloadRefreshStartedAt else {
                NSLog("CodeBurn: today status refresh task had no start timestamp - clearing")
                statusPayloadRefreshTask?.cancel()
                statusPayloadRefreshTask = nil
                statusPayloadRefreshGeneration &+= 1
                return true
            }
            let elapsed = now.timeIntervalSince(started)
            guard elapsed > statusPayloadRefreshWatchdogSeconds else { return false }
            NSLog("CodeBurn: today status refresh stuck for %ds - cancelling", Int(elapsed))
            statusPayloadRefreshTask?.cancel()
            statusPayloadRefreshTask = nil
            statusPayloadRefreshStartedAt = nil
            statusPayloadRefreshGeneration &+= 1
            return true
        }
        return false
    }

    private func refreshStatusPayloadIfNeeded(
        reason: String,
        force: Bool = false,
        minAgeSeconds: TimeInterval = 0,
        qualityOfService: QualityOfService = .userInitiated
    ) {
        let now = Date()
        _ = clearStaleStatusPayloadRefreshIfNeeded(now: now)
        guard statusPayloadRefreshTask == nil else { return }
        guard force || store.needsStatusPayloadRefresh else { return }
        // The 30s cache TTL would otherwise defeat the battery/low-power
        // backoff through this fallback path: honor the same spawn interval
        // the main loop uses. A missing payload (nil age) always fetches.
        if !force, minAgeSeconds > 0, let age = store.menubarPayloadAgeSeconds,
           TimeInterval(age) < minAgeSeconds { return }

        let menubarPeriod = store.menubarPeriod
        if let age = store.menubarPayloadAgeSeconds, age > 120 {
            NSLog("CodeBurn: status payload stale for %ds on %@ refresh", age, reason)
        }

        statusPayloadRefreshStartedAt = now
        statusPayloadRefreshGeneration &+= 1
        let generation = statusPayloadRefreshGeneration
        statusPayloadRefreshTask = Task { [weak self] in
            guard let self else { return }
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .background, reason: "CodeBurn status refresh")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            async let statusPayload = self.store.refreshQuietly(
                period: menubarPeriod,
                force: true,
                qualityOfService: qualityOfService
            )
            async let spendbarPayload = self.store.refreshSpendbarBudget(
                force: true,
                qualityOfService: qualityOfService
            )
            let (succeeded, _) = await (statusPayload, spendbarPayload)
            if succeeded {
                self.recordSuccessfulUsageDataSnapshot()
            }
            self.refreshStatusButton()
            guard self.statusPayloadRefreshGeneration == generation, !Task.isCancelled else { return }
            self.statusPayloadRefreshTask = nil
            self.statusPayloadRefreshStartedAt = nil
        }
    }

    private func forceRefresh(
        bypassRateLimit: Bool = false,
        forceQuota: Bool = false,
        qualityOfService: QualityOfService = .userInitiated
    ) {
        let now = Date()
        _ = clearStaleForceRefreshIfNeeded(now: now)
        if forceRefreshTask != nil {
            if qualityOfService != .utility || !shouldSkipBackgroundUsageRefresh() {
                refreshStatusPayloadIfNeeded(reason: "blocked force refresh", qualityOfService: qualityOfService)
            }
        }
        guard forceRefreshTask == nil else { return }
        if !bypassRateLimit {
            guard now.timeIntervalSince(lastRefreshTime) > refreshRateLimitSeconds else { return }
        }
        lastRefreshTime = now
        forceRefreshStartedAt = now
        forceRefreshGeneration &+= 1
        let generation = forceRefreshGeneration

        forceRefreshTask = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .background, reason: "CodeBurn refresh")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            async let main = refreshUsagePayloads(
                force: true,
                showLoading: true,
                qualityOfService: qualityOfService
            )
            async let quotas: Bool = refreshLiveQuotaProgressIfDue(force: forceQuota)
            let mainSucceeded = await main
            if mainSucceeded {
                recordSuccessfulUsageDataSnapshot()
            }
            refreshStatusButton()
            _ = await quotas
            await MainActor.run { [weak self] in
                guard let self, self.forceRefreshGeneration == generation else { return }
                self.forceRefreshTask = nil
                self.forceRefreshStartedAt = nil
                self.lastRefreshTime = Date()
            }
        }
    }

    private func refreshUsagePayloads(
        force: Bool,
        showLoading: Bool = false,
        qualityOfService: QualityOfService = .userInitiated
    ) async -> Bool {
        let menubarPeriod = store.menubarPeriod

        // With the popover closed, only the payloads the status item actually
        // renders are worth a Node spawn: the menubar period, plus today for
        // the context-menu summary and day views. The popover's selected key
        // is refreshed by refreshPayloadForPopoverOpen the moment it opens,
        // so a closed-popover tick never pays for it (#647).
        if !(popover?.isShown ?? false) {
            async let menubar = store.refreshMenubarBadge(
                period: menubarPeriod,
                force: force,
                qualityOfService: qualityOfService
            )
            async let spendbar = store.refreshSpendbarBudget(force: force, qualityOfService: qualityOfService)
            async let today = menubarPeriod != .today
                ? store.refreshQuietly(period: .today, force: force, qualityOfService: qualityOfService)
                : true
            let (menubarSucceeded, todaySucceeded, _) = await (menubar, today, spendbar)
            return menubarSucceeded && todaySucceeded
        }

        let needsMenubarPayload = store.selectedPeriod != menubarPeriod || store.selectedProvider != .all
        let needsTodayPayload = (store.selectedPeriod != .today || store.selectedProvider != .all) && menubarPeriod != .today

        async let visible = store.refresh(
            includeOptimize: false,
            force: force,
            showLoading: showLoading,
            qualityOfService: qualityOfService
        )
        async let menubar = needsMenubarPayload
            ? store.refreshMenubarBadge(period: menubarPeriod, force: force, qualityOfService: qualityOfService)
            : true
        async let today = needsTodayPayload
            ? store.refreshQuietly(period: .today, force: force, qualityOfService: qualityOfService)
            : true
        async let spendbar = store.refreshSpendbarBudget(force: force, qualityOfService: qualityOfService)
        let (visibleSucceeded, menubarSucceeded, todaySucceeded, _) = await (visible, menubar, today, spendbar)
        return visibleSucceeded && menubarSucceeded && todaySucceeded
    }

    fileprivate var lastSubscriptionRefreshAt: Date?
    fileprivate var lastCodexRefreshAt: Date?
    fileprivate var lastKimiRefreshAt: Date?
    fileprivate var lastGeminiRefreshAt: Date?
    fileprivate var lastCopilotRefreshAt: Date?
    fileprivate var lastAntigravityRefreshAt: Date?
    fileprivate var lastCapacityDockProviderRefreshAt: Date?
    private var claudeQuotaFailureCount = 0
    private var nextClaudeQuotaRefreshAt: Date?
    private var lastQuotaRolloverCheckAt = Date()

    /// Reset instants crossed since the previous tick, grouped by the force
    /// flags `refreshLiveQuotaProgressIfDue` takes. Without this a window that
    /// resets at 14:00 keeps showing its pre-reset percentage until the next
    /// cadence tick.
    private func quotaGroupsRolledOver(
        now: Date = Date()
    ) -> (claude: Bool, codex: Bool, dock: Bool, any: Bool) {
        let since = lastQuotaRolloverCheckAt
        lastQuotaRolloverCheckAt = now
        func rolledOver(_ dates: [Date?]) -> Bool {
            QuotaRefreshDecision.windowRolledOver(
                resetDates: dates.compactMap { $0 },
                lastCheckedAt: since,
                now: now
            )
        }
        let claude = rolledOver(store.subscription.map {
            [$0.fiveHourResetsAt, $0.sevenDayResetsAt, $0.sevenDayOpusResetsAt, $0.sevenDaySonnetResetsAt]
        } ?? [])
        let codex = rolledOver(store.codexUsage.map { [$0.primary?.resetsAt, $0.secondary?.resetsAt] } ?? [])
        let dock = rolledOver(store.capacityDockProviderSummaries.values.flatMap {
            [$0.primary?.resetsAt] + $0.details.map(\.resetsAt)
        })
        return (claude, codex, dock, claude || codex || dock)
    }

    @discardableResult
    private func refreshLiveQuotaProgressIfDue(
        force: Bool = false,
        forceClaude: Bool = false,
        forceCodex: Bool = false,
        forceCapacityDockProviders: Bool = false
    ) async -> Bool {
        let cadence = SubscriptionRefreshCadence.current
        let autoRefreshAllowed = cadence != .manual
        if !force && !forceClaude && !forceCodex && !forceCapacityDockProviders
            && !autoRefreshAllowed { return false }

        let now = Date()
        let threshold = TimeInterval(cadence.rawValue)
        let claudeDue = autoRefreshAllowed && (
            nextClaudeQuotaRefreshAt.map { now >= $0 } ??
            (now.timeIntervalSince(lastSubscriptionRefreshAt ?? .distantPast) >= threshold)
        )
        let shouldRefreshClaude = force || forceClaude || claudeDue
        let shouldRefreshCodex = QuotaRefreshDecision.isDue(
            force: force || forceCodex,
            autoRefreshAllowed: autoRefreshAllowed,
            lastAttemptAt: lastCodexRefreshAt,
            now: now,
            threshold: threshold
        )
        let shouldRefreshCapacityDockProviders = QuotaRefreshDecision.isDue(
            force: force || forceCapacityDockProviders,
            autoRefreshAllowed: autoRefreshAllowed,
            lastAttemptAt: lastCapacityDockProviderRefreshAt,
            now: now,
            threshold: threshold
        )
        guard shouldRefreshClaude || shouldRefreshCodex || shouldRefreshCapacityDockProviders else {
            return false
        }

        if shouldRefreshClaude {
            // The cadence anchor represents the start of an attempt, even if
            // the provider fails. Failures get their own shorter backoff below.
            lastSubscriptionRefreshAt = now
        }
        if shouldRefreshCodex {
            // Attempt anchor, like the generic adapters below: a disconnected
            // or failing Codex must not force this branch on every tick.
            lastCodexRefreshAt = now
        }

        if shouldRefreshCapacityDockProviders {
            // Ahead of the Claude/Codex awaits: the dock must not wait on a
            // slow provider to redraw its rings.
            lastCapacityDockProviderRefreshAt = now
            await store.refreshSelectedCapacityDockProviders()
        }

        switch (shouldRefreshClaude, shouldRefreshCodex) {
        case (true, true):
            async let claude = refreshClaudeQuotaSingleFlight()
            async let codex = refreshCodexQuotaSingleFlight()
            let claudeSucceeded = await claude
            _ = await codex
            finishClaudeQuotaRefresh(
                succeeded: claudeSucceeded,
                attemptedAt: now,
                cadence: threshold
            )
        case (true, false):
            let succeeded = await refreshClaudeQuotaSingleFlight()
            finishClaudeQuotaRefresh(succeeded: succeeded, attemptedAt: now, cadence: threshold)
        case (false, true):
            _ = await refreshCodexQuotaSingleFlight()
        case (false, false):
            break
        }
        await store.quotaCrossingMonitor.record(windows: store.quotaWindows)
        return true
    }

    private func finishClaudeQuotaRefresh(
        succeeded: Bool,
        attemptedAt: Date,
        cadence: TimeInterval
    ) {
        guard !succeeded else {
            claudeQuotaFailureCount = 0
            nextClaudeQuotaRefreshAt = nil
            return
        }

        claudeQuotaFailureCount += 1
        let delay = SubscriptionRefreshBackoff.delay(
            failureCount: claudeQuotaFailureCount,
            cadence: cadence,
            jitterUnit: Double.random(in: 0...1)
        )
        nextClaudeQuotaRefreshAt = attemptedAt.addingTimeInterval(delay)
    }

    private func refreshClaudeQuotaSingleFlight() async -> Bool {
        if let task = claudeQuotaRefreshTask {
            return await task.value
        }
        let task = Task { [store] in
            await store.refreshSubscriptionReportingSuccess()
        }
        claudeQuotaRefreshTask = task
        let result = await task.value
        if claudeQuotaRefreshTask != nil {
            claudeQuotaRefreshTask = nil
        }
        return result
    }

    private func refreshCodexQuotaSingleFlight() async -> Bool {
        if let task = codexQuotaRefreshTask {
            return await task.value
        }
        // Kimi Code, Gemini, Copilot, and Antigravity ride the same tick,
        // each with its own cadence anchor: when Codex is not connected its
        // refresh returns false
        // immediately, so lastCodexRefreshAt never advances — anchoring them
        // on it would poll the quota endpoints on every payload tick instead
        // of the configured quota cadence. Anchor on attempt (not success)
        // so a failing endpoint also respects the cadence.
        let kimiDue: Bool = {
            let cadence = SubscriptionRefreshCadence.current
            guard cadence != .manual else { return false }
            return Date().timeIntervalSince(lastKimiRefreshAt ?? .distantPast) >= TimeInterval(cadence.rawValue)
        }()
        if kimiDue { lastKimiRefreshAt = Date() }
        let geminiDue: Bool = {
            let cadence = SubscriptionRefreshCadence.current
            guard cadence != .manual else { return false }
            return Date().timeIntervalSince(lastGeminiRefreshAt ?? .distantPast) >= TimeInterval(cadence.rawValue)
        }()
        if geminiDue { lastGeminiRefreshAt = Date() }
        let copilotDue: Bool = {
            let cadence = SubscriptionRefreshCadence.current
            guard cadence != .manual else { return false }
            return Date().timeIntervalSince(lastCopilotRefreshAt ?? .distantPast) >= TimeInterval(cadence.rawValue)
        }()
        if copilotDue { lastCopilotRefreshAt = Date() }
        let antigravityDue: Bool = {
            let cadence = SubscriptionRefreshCadence.current
            guard cadence != .manual else { return false }
            return Date().timeIntervalSince(lastAntigravityRefreshAt ?? .distantPast) >= TimeInterval(cadence.rawValue)
        }()
        if antigravityDue { lastAntigravityRefreshAt = Date() }
        let task = Task { [store, kimiDue, geminiDue, copilotDue, antigravityDue] in
            async let codex = store.refreshCodexReportingSuccess()
            if kimiDue {
                _ = await store.refreshKimiReportingSuccess()
            }
            if geminiDue {
                _ = await store.refreshGeminiReportingSuccess()
            }
            if copilotDue {
                _ = await store.refreshCopilotReportingSuccess()
            }
            if antigravityDue {
                _ = await store.refreshAntigravityReportingSuccess()
            }
            return await codex
        }
        codexQuotaRefreshTask = task
        let result = await task.value
        if codexQuotaRefreshTask != nil {
            codexQuotaRefreshTask = nil
        }
        return result
    }

    private func refreshLiveQuotaProgressForPopoverOpen() {
        let now = Date()
        let claudeElapsed = now.timeIntervalSince(lastSubscriptionRefreshAt ?? .distantPast)
        let codexElapsed = now.timeIntervalSince(lastCodexRefreshAt ?? .distantPast)
        let capacityDockElapsed = now.timeIntervalSince(lastCapacityDockProviderRefreshAt ?? .distantPast)
        let refreshClaude = claudeElapsed >= interactiveQuotaRefreshFloorSeconds
        let refreshCodex = codexElapsed >= interactiveQuotaRefreshFloorSeconds
        let refreshCapacityDockProviders = capacityDockElapsed >= interactiveQuotaRefreshFloorSeconds
        guard refreshClaude || refreshCodex || refreshCapacityDockProviders else { return }

        Task { [weak self] in
            guard let self else { return }
            _ = await self.refreshLiveQuotaProgressIfDue(
                forceClaude: refreshClaude,
                forceCodex: refreshCodex,
                forceCapacityDockProviders: refreshCapacityDockProviders
            )
        }
    }

    private func refreshPayloadForPopoverOpen() {
        // A user viewing the popover is ground truth and must always recover.
        // Unconditionally ensure the loop is alive, then clear the current
        // key's stuck loading / in-flight / generation bookkeeping and force a
        // fresh fetch — even if the cache looks "not stale yet". This is the
        // guaranteed one-round-trip recovery path.
        if refreshTimer == nil {
            startRefreshLoop(forceQuotaOnStart: false)
        }
        // The status figure may have gone stale under App Nap while the
        // popover was closed; catch it up alongside the visible payload.
        refreshStatusPayloadIfNeeded(reason: "popover open")
        if store.shouldResetInteractiveRefreshPipeline,
           let age = store.staleInteractivePayloadAgeSeconds {
            NSLog("CodeBurn: popover opened with %ds stale payload cache - hard recovery", age)
        }
        Task { [weak self] in
            guard let self else { return }
            let succeeded = await self.store.recoverFromStuckLoading()
            if succeeded {
                self.recordSuccessfulUsageDataSnapshot()
            }
            self.refreshStatusButton()
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.setEventHandler {}
        refreshTimer?.cancel()
        refreshTimer = nil
    }

    private func startNapBackstop() {
        let scheduler = NSBackgroundActivityScheduler(
            identifier: "io.github.vozer.agent-spendbar.refresh-backstop")
        scheduler.repeats = true
        scheduler.interval = 180
        scheduler.tolerance = 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor [weak self] in
                self?.runRefreshLoopTick(reason: "nap backstop")
                completion(.finished)
            }
        }
        napBackstop = scheduler
    }

    private func runRefreshLoopTick(reason: String, forcePayload: Bool = false, forceQuota: Bool = false) {
        refreshLoopHeartbeatAt = Date()
        // Display sleep without system sleep (clamshell displays off, screen
        // saver energy settings) otherwise keeps the full spawn cadence running
        // for hours (#647). Asked live rather than latched from
        // screensDidSleep, so a missed wake notification cannot strand it.
        if !forcePayload && CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return }
        refreshCursorPersonalSpend()
        let hadForceRefreshInFlight = forceRefreshTask != nil
        let clearedStaleForceRefresh = clearStaleForceRefreshIfNeeded()
        let clearedStaleStatusRefresh = clearStaleStatusPayloadRefreshIfNeeded()
        let clearedStaleLoading = store.clearStaleLoadingIfNeeded()
        let statusPayloadStale = store.needsStatusPayloadRefresh
        let sinceLast = Date().timeIntervalSince(lastRefreshTime)
        // The timer stays at 30s; the spawn interval follows the user's
        // Settings cadence, stretching on battery / Low Power Mode in Auto
        // and never auto-spawning in Manual (#647).
        let interval = currentRefreshInterval()
        let intervalElapsed = interval.map { sinceLast >= $0 } ?? false
        // Stuck-refresh cleanup may retrigger a spawn only when the cadence
        // allows auto-spawns at all: in Manual mode the stale state is
        // cleared and the next user interaction fetches fresh.
        let recoveryRespawnAllowed = interval != nil
        let shouldForceRefresh = forcePayload ||
            ((clearedStaleForceRefresh || clearedStaleLoading) && recoveryRespawnAllowed) ||
            intervalElapsed
        let popoverOpen = popover?.isShown ?? false
        let interactiveUsageRefresh = forcePayload || popoverOpen
        let qualityOfService: QualityOfService = interactiveUsageRefresh ? .userInitiated : .utility
        var skippedUnchangedUsageRefresh = false

        if shouldForceRefresh {
            skippedUnchangedUsageRefresh = !interactiveUsageRefresh && shouldSkipBackgroundUsageRefresh()
            if !skippedUnchangedUsageRefresh {
                forceRefresh(
                    bypassRateLimit: true,
                    forceQuota: forceQuota,
                    qualityOfService: qualityOfService
                )
            }
        }

        let rolledOver = quotaGroupsRolledOver()
        if rolledOver.any || QuotaRefreshDecision.needsQuotaOnlyTick(
            payloadRefreshDue: shouldForceRefresh,
            payloadSkippedUnchanged: skippedUnchangedUsageRefresh
        ) {
            Task { [weak self] in
                _ = await self?.refreshLiveQuotaProgressIfDue(
                    force: forceQuota,
                    forceClaude: rolledOver.claude,
                    forceCodex: rolledOver.codex,
                    forceCapacityDockProviders: rolledOver.dock
                )
            }
        }

        let forceRefreshWasBlocked = hadForceRefreshInFlight && forceRefreshTask != nil
        if statusPayloadStale && (!shouldForceRefresh || forceRefreshWasBlocked || clearedStaleStatusRefresh) {
            guard forcePayload || interval != nil else { return }
            if !interactiveUsageRefresh && (skippedUnchangedUsageRefresh || shouldSkipBackgroundUsageRefresh()) {
                return
            }
            refreshStatusPayloadIfNeeded(
                reason: reason,
                force: forcePayload,
                minAgeSeconds: interval ?? 0,
                qualityOfService: qualityOfService
            )
        }
    }

    private func currentRefreshInterval() -> TimeInterval? {
        RefreshCadence.interval(
            mode: UsageRefreshCadence.current,
            popoverOpen: popover?.isShown ?? false,
            onBattery: PowerSource.isOnBattery(),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private func startRefreshLoop(forceQuotaOnStart: Bool = false) {
        stopRefreshTimer()
        runRefreshLoopTick(reason: "start", forcePayload: true, forceQuota: forceQuotaOnStart)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .seconds(Int(refreshIntervalSeconds)),
            repeating: .seconds(Int(refreshIntervalSeconds)),
            leeway: .seconds(2)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.runRefreshLoopTick(reason: "timer")
            }
        }
        refreshTimer = timer
        refreshLoopHeartbeatAt = Date()
        timer.resume()
    }

    @MainActor
    func refreshSubscriptionNow() {
        manualRefreshTask?.cancel()
        manualRefreshGeneration &+= 1
        let generation = manualRefreshGeneration
        forceRefreshTask?.cancel()
        forceRefreshTask = nil
        forceRefreshStartedAt = nil
        forceRefreshGeneration &+= 1
        statusPayloadRefreshTask?.cancel()
        statusPayloadRefreshTask = nil
        statusPayloadRefreshStartedAt = nil
        statusPayloadRefreshGeneration &+= 1
        pendingRefreshWork?.cancel()
        pendingRefreshWork = nil
        stopRefreshTimer()
        store.resetRefreshState(clearCache: true)
        lastRefreshTime = .distantPast
        refreshStatusButton()

        manualRefreshTask = Task { [weak self] in
            guard let self else { return }
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiated, reason: "CodeBurn manual refresh")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // "Refresh Now" should refresh the menubar payload AND every
            // connected provider's live quota. The user's intent is "make
            // this match reality right now."
            async let payload = self.refreshUsagePayloads(
                force: true,
                showLoading: true,
                qualityOfService: .userInitiated
            )
            async let quotas: Bool = self.refreshLiveQuotaProgressIfDue(force: true)
            let payloadSucceeded = await payload
            if payloadSucceeded {
                self.recordSuccessfulUsageDataSnapshot()
            }
            guard self.manualRefreshGeneration == generation, !Task.isCancelled else { return }
            self.lastRefreshTime = Date()
            self.refreshStatusButton()
            _ = await quotas
            guard self.manualRefreshGeneration == generation, !Task.isCancelled else { return }
            self.manualRefreshTask = nil
            if self.refreshTimer == nil {
                self.startRefreshLoop()
            }
        }
    }

    /// Reset the cadence anchor so the next loop tick re-evaluates from "now"
    /// rather than measuring against a timestamp from the previous connection.
    /// Triggered on disconnect of any provider — the cost of clearing all
    /// anchors is one extra refresh tick on the unaffected providers, far less
    /// disruptive than waiting a full cadence after a reconnect.
    @MainActor
    func resetSubscriptionCadenceAnchor() {
        lastSubscriptionRefreshAt = nil
        lastCodexRefreshAt = nil
        lastKimiRefreshAt = nil
        lastGeminiRefreshAt = nil
        lastCopilotRefreshAt = nil
        lastAntigravityRefreshAt = nil
        lastCapacityDockProviderRefreshAt = nil
        claudeQuotaFailureCount = 0
        nextClaudeQuotaRefreshAt = nil
    }

    private func observeStore() {
        // Read closure uses [weak self] so the implicit self capture from
        // accessing store.* doesn't pin self for the lifetime of an
        // unfired observation. withObservationTracking is one-shot per
        // call: once any read property changes, onChange fires and the
        // registration is consumed, then we re-arm. There is at most one
        // active subscription at a time.
        withObservationTracking { [weak self] in
            guard let self else { return }
            _ = self.store.payload
            _ = self.store.menubarPeriod
            _ = self.store.menubarPayload
            _ = self.store.spendbarBudgetPayload
            // Combined-scope badge total: re-render the badge when the cross-device
            // aggregate for the menubar period lands (or a peer goes reachable).
            _ = self.store.menubarBadgeCombined
            // Track live quota state so the optional detail row updates immediately.
            _ = self.store.subscription
            _ = self.store.subscriptionLoadState
            _ = self.store.codexUsage
            _ = self.store.codexLoadState
            _ = self.store.kimiUsage
            _ = self.store.kimiLoadState
            _ = self.store.geminiUsage
            _ = self.store.geminiLoadState
            _ = self.store.copilotUsage
            _ = self.store.copilotLoadState
            _ = self.store.antigravityUsage
            _ = self.store.antigravityLoadState
            _ = self.store.capacityDockProviderSummaries
            _ = self.store.capacityDockProviderErrors
            _ = self.store.capacityDockProvidersLoading
            _ = self.store.capacityDockProviderTransientFailures
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingRefreshWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.refreshStatusButton()
                    self?.seedCapacityDockFromConnectedProviders()
                    self?.capacityDockController?.refreshQuotaPresentation()
                    self?.observeStore()
                }
                self.pendingRefreshWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
            }
        }
    }

    /// Fresh-install default: mirror the connected subscriptions (capped) into
    /// the dock until the user first edits the set. Cheap — reads cached quota
    /// state — and no-ops once seeded or once the user takes over.
    private func seedCapacityDockFromConnectedProviders() {
        let connected = CapacityDockPreferences.supportedProviders
            .filter { store.capacityDockProviderIsConnected($0) }
        CapacityDockPreferences.autoSeedFromConnected(connected)
    }

    // MARK: - Status Item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: statusItemWidth)
        item.autosaveName = StatusItemPlacementPolicy.autosaveName
        // `autosaveName` makes AppKit restore status-item state across launches.
        // CodeBurn has no user-facing hide toggle, so explicitly restore the
        // supported visible state in case Tahoe persisted a hidden/parked item.
        item.isVisible = true
        statusItem = item
        guard let button = statusItem.button else {
            startStatusItemPlacementRecovery()
            return
        }

        // Set the bundled flame image immediately to ensure the status item renders.
        // On macOS Tahoe, status items may fail to appear if only an attributed title
        // is set during initial setup.
        button.image = Self.menubarFlameImage()
        button.imagePosition = .imageLeading

        button.target = self
        button.action = #selector(handleButtonClick(_:))
        // Left-click drives the popover. We keep .rightMouseUp in the mask so the
        // legacy action path below still fires on macOS <= 26; on macOS 27 the
        // system consumes the right button entirely and this never fires, so the
        // global monitor (below) is what restores the right-click menu there.
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        // macOS 27 no longer routes any right-mouse event to the status-item
        // button's target/action. A global monitor still observes right-mouse-up;
        // we hit-test it against our own status-item window and present the menu
        // ourselves.
        //
        // Must be mouse-*up*, not mouse-down: presenting on down starts menu
        // tracking while the button is still held, so the matching rightMouseUp
        // is treated as an outside click and the menu flashes then dismisses.
        // Presenting on up (after the click completes) keeps it open. Harmless
        // on 15/26 too (the debounce in showContextMenu prevents a double-present
        // if the legacy path also fires).
        rightClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: StatusItemContextMenuPolicy.presentEventMask) { [weak self] _ in
            guard let self,
                  let button = self.statusItem.button,
                  let window = button.window,
                  window.frame.contains(NSEvent.mouseLocation) else { return }
            // Defer one turn so menu presentation is not nested inside the
            // monitor callback. Safe on mouse-*up* (the click is already
            // complete); on mouse-down a deferred present was killed by the
            // matching up event and the menu only flashed.
            DispatchQueue.main.async { self.showContextMenu(from: button) }
        }

        // Defer the full attributed title setup to ensure initial render completes
        DispatchQueue.main.async { [weak self] in
            self?.refreshStatusButton()
            self?.startStatusItemPlacementRecovery()
        }
    }

    /// Tahoe can park an accessory app's status item at the screen's top-right
    /// corner when the auto-hidden menu bar is hidden during launch (#1148).
    /// Wait for the user's pointer to reveal the bar, then perform up to three
    /// supported visibility pulses. Never remove/recreate the item: repeated
    /// creation churn is implicated in poisoning the bundle-id state this
    /// recovery protects.
    private func startStatusItemPlacementRecovery() {
        stopStatusItemPlacementRecovery()

        statusItemPlacementRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(120))
            var recovery = StatusItemPlacementRecoveryCoordinator()

            while !Task.isCancelled && clock.now < deadline {
                let placement = self.statusItemPlacementState
                let menuBar = Self.menuBarState(for: placement.screen)
                switch recovery.action(
                    for: placement.geometry,
                    isMenuBarRevealed: menuBar.revealed,
                    revealHasSettled: false,
                    menuBarAutoHides: menuBar.autoHides
                ) {
                case .stopHealthy:
                    return
                case .poll, .waitForReveal:
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                case .stopExhausted:
                    NSLog("CodeBurn: status item remains parked after bounded retries")
                    return
                case .settleBeforePulse:
                    // Let the auto-hide animation finish before asking AppKit
                    // to place the existing item again.
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    let settledPlacement = self.statusItemPlacementState
                    let settledMenuBar = Self.menuBarState(for: settledPlacement.screen)
                    switch recovery.action(
                        for: settledPlacement.geometry,
                        isMenuBarRevealed: settledMenuBar.revealed,
                        revealHasSettled: true,
                        menuBarAutoHides: settledMenuBar.autoHides
                    ) {
                    case .stopHealthy:
                        return
                    case .poll, .waitForReveal, .settleBeforePulse:
                        continue
                    case .stopExhausted:
                        NSLog("CodeBurn: status item remains parked after bounded retries")
                        return
                    case .pulse(let attempt):
                        NSLog("CodeBurn: retrying parked status-item placement after menu bar reveal (\(attempt)/\(recovery.maximumPulseCount))")
                        await StatusItemVisibilityPulse.run { self.statusItem.isVisible = $0 }
                        guard !Task.isCancelled else { return }
                        try? await Task.sleep(for: .milliseconds(250))
                        continue
                    }
                case .pulse:
                    // A pulse is only emitted after the settle phase above.
                    assertionFailure("status item pulse emitted before reveal settled")
                    return
                }
            }

            guard !Task.isCancelled else { return }
            switch self.statusItemPlacementState {
            case .healthy:
                return
            case .unrealized:
                NSLog("CodeBurn: status item did not realize before placement recovery timed out")
            case .parked:
                NSLog("CodeBurn: status item stayed parked without a menu-bar reveal")
            }
        }
    }

    private static func menuBarState(for screen: NSScreen?) -> (revealed: Bool, autoHides: Bool) {
        guard let screen else { return (false, true) }
        return (
            StatusItemPlacementPolicy.isMenuBarRevealed(
                pointer: NSEvent.mouseLocation,
                screenFrame: screen.frame,
                screenVisibleFrame: screen.visibleFrame
            ),
            StatusItemPlacementPolicy.menuBarAutoHides(
                screenFrame: screen.frame,
                screenVisibleFrame: screen.visibleFrame
            )
        )
    }

    private func stopStatusItemPlacementRecovery() {
        statusItemPlacementRecoveryTask?.cancel()
        statusItemPlacementRecoveryTask = nil
    }

    private enum StatusItemPlacementState {
        case unrealized
        case healthy
        case parked(NSScreen)

        var geometry: StatusItemPlacementRecoveryGeometry {
            switch self {
            case .unrealized: return .unrealized
            case .healthy: return .healthy
            case .parked: return .parked
            }
        }

        var screen: NSScreen? {
            if case .parked(let screen) = self { return screen }
            return nil
        }
    }

    private var statusItemPlacementState: StatusItemPlacementState {
        guard let window = statusItem?.button?.window else { return .unrealized }
        let frame = window.frame
        guard !frame.isEmpty else { return .unrealized }
        guard let screen = window.screen
                ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
                ?? NSScreen.main else { return .unrealized }
        let parked = StatusItemPlacementPolicy.isParked(
            itemFrame: frame,
            screenFrame: screen.frame,
            statusBarThickness: NSStatusBar.system.thickness
        )
        return parked ? .parked(screen) : .healthy
    }

    /// A temporary icon keeps the status item visible until its budget title renders.
    private static func menubarFlameImage(pointSize: CGFloat = menubarTitleFontSize) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: "Agent Spendbar")?
            .withSymbolConfiguration(config) else { return nil }
        symbol.isTemplate = true
        return symbol
    }

    private func refreshStatusButton() {
        guard let button = statusItem.button else { return }
        // Skip while the popover is anchored to this button. Rewriting the
        // attributedTitle changes the button's intrinsic width, which makes
        // macOS reflow the status item in the menubar and detaches the
        // anchored popover (it pops to a stale default position). The
        // popoverDidClose delegate calls back through here once the popover
        // is dismissed so the menubar cost catches up immediately on close.
        if popover != nil && popover.isShown { return }

        // Clear any previously-set image so the attachment is the only glyph rendered.
        button.image = nil
        button.imagePosition = .noImage

        let budgetItems = menubarIndicatorItems()
        let font = NSFont.monospacedDigitSystemFont(ofSize: menubarTitleFontSize, weight: .regular)
        let textAttributes: [NSAttributedString.Key: Any] = [.font: font, .baselineOffset: -1.0]
        let title = NSMutableAttributedString()
        for (index, item) in budgetItems.enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: "  ", attributes: textAttributes))
            }
            let attachment = NSTextAttachment()
            attachment.image = ProviderIconCache.image(named: item.id)
            attachment.bounds = CGRect(x: 0, y: -3, width: menubarTitleFontSize, height: menubarTitleFontSize)
            title.append(NSAttributedString(attachment: attachment))
            title.append(NSAttributedString(string: " \(item.percentage)", attributes: textAttributes))
        }
        button.attributedTitle = title
        let budgetLabel = budgetItems.map(\.accessibilityLabel).joined(separator: ", ")
        button.setAccessibilityLabel(budgetLabel)
        let budgetSummary = budgetItems.map(\.tooltipSummary).joined(separator: " · ")
        button.toolTip = L("Agent Spendbar · Codex live quota · Claude and Cursor monthly budgets · %@", budgetSummary)
            + (cursorReadingStale ? " · Cursor * = stale" : "")

        persistBadgeStatusFile()
    }

    private func refreshCursorPersonalSpend(allowPrompt: Bool = false) {
        if let reading = cursorReading, Date() >= reading.cycleEnd {
            cursorReading = nil
            cursorReadingStale = false
            refreshStatusButton()
        }
        if cursorRefreshTask != nil {
            if allowPrompt { cursorConnectQueued = true }
            return
        }
        if Date() < cursorRateLimitedUntil {
            if allowPrompt {
                let alert = NSAlert()
                alert.messageText = L("Cursor usage is temporarily rate limited")
                alert.informativeText = L("Try connecting again later.")
                alert.runModal()
            }
            return
        }
        guard allowPrompt || Date() >= cursorNextAttempt else { return }
        cursorNextAttempt = Date().addingTimeInterval(TimeInterval(refreshIntervalSeconds))
        let storage = cursorSafeStorage
        cursorRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.cursorRefreshTask = nil
                if self.cursorConnectQueued {
                    self.cursorConnectQueued = false
                    self.refreshCursorPersonalSpend(allowPrompt: true)
                }
            }
            do {
                guard let context = try await Task.detached(operation: {
                    try CursorAppSessionStore().loadPersonalSpendContext()
                }).value else {
                    self.cursorReading = nil
                    self.cursorScope = nil
                    self.cursorUsesEstimate = true
                    storage.clear()
                    throw CursorPersonalSpendService.FetchError.invalidIdentity
                }
                if let previous = self.cursorScope,
                   previous.authID != context.authID || previous.teamID != context.teamID {
                    self.cursorReading = nil
                    self.cursorReadingStale = false
                    storage.clear()
                }
                self.cursorScope = context
                self.cursorUsesEstimate = false
                let token = try await Task.detached {
                    try storage.unlock(context.storedToken, allowPrompt: allowPrompt)
                }.value
                let identity = try await CursorPersonalSpendService.loadIdentity(accessToken: token, teamID: context.teamID, expectedAuthID: context.authID)
                guard identity.authID == context.authID else { throw CursorPersonalSpendService.FetchError.invalidIdentity }
                let reading = try await CursorPersonalSpendService.refresh(identity: identity)
                if reading.onDemandOnly {
                    self.cursorReading = nil
                    self.cursorReadingStale = false
                    self.cursorUsesEstimate = true
                    self.refreshStatusButton()
                    return
                }
                let latest = try await Task.detached { try CursorAppSessionStore().loadPersonalSpendContext() }.value
                guard latest == context else {
                    self.cursorReading = nil
                    self.cursorScope = nil
                    throw CursorPersonalSpendService.FetchError.invalidIdentity
                }
                self.cursorReading = reading
                self.cursorReadingStale = false
            } catch {
                if case CursorPersonalSpendService.FetchError.invalidIdentity = error {
                    self.cursorReading = nil
                    self.cursorScope = nil
                    storage.clear()
                }
                self.cursorReadingStale = self.cursorReading != nil
                if let reading = self.cursorReading, Date() >= reading.cycleEnd {
                    self.cursorReading = nil
                    self.cursorReadingStale = false
                }
                if case CursorPersonalSpendService.FetchError.rateLimited(let seconds) = error {
                    self.cursorRateLimitedUntil = Date().addingTimeInterval(max(TimeInterval(refreshIntervalSeconds), seconds))
                    self.cursorNextAttempt = self.cursorRateLimitedUntil
                }
                if allowPrompt {
                    let alert = NSAlert()
                    alert.messageText = L("Could not connect Cursor usage")
                    alert.informativeText = L("Check Cursor and Keychain access, then try again.")
                    alert.runModal()
                }
            }
            self.refreshStatusButton()
        }
    }

    @objc private func connectCursorPersonalSpend() {
        refreshCursorPersonalSpend(allowPrompt: true)
    }

    private func monthlyBudgetItems() -> [MenubarBudgetItem] {
        let payload = store.spendbarBudgetPayload
        return MenubarBudgetStatus.items(
            current: payload?.current,
            codexBudget: MenubarBudgetStatus.codexBudget(),
            unavailable: payload == nil,
            estimatedFromPartial: payload?.stale == true || payload?.hydration?.complete == false,
            cursorPercent: cursorReading.map { Double($0.spentCents) / Double($0.limitCents) * 100 },
            cursorStale: cursorReadingStale,
            useCursorEstimate: cursorUsesEstimate
        )
    }

    private func menubarIndicatorItems() -> [MenubarIndicatorItem] {
        let quota = store.quotaSummary(for: .codex)
        return monthlyBudgetItems().map { item in
            guard item.id == "codex" else {
                return MenubarIndicatorItem(
                    id: item.id,
                    label: item.label,
                    percentage: item.percentage,
                    estimated: item.estimated,
                    stale: item.stale,
                    accessibilityLabel: item.accessibilityLabel,
                    tooltipSummary: "\(item.label) \(item.percentage)"
                )
            }

            guard let quota, let window = quota.primary else {
                let unavailable = L("Codex live quota unavailable")
                return MenubarIndicatorItem(
                    id: item.id,
                    label: item.label,
                    percentage: "—",
                    estimated: false,
                    stale: false,
                    accessibilityLabel: unavailable,
                    tooltipSummary: unavailable
                )
            }

            let stale = quota.connection != .connected || !window.isFresh()
            let value = MenubarBudgetStatus.percentage(
                used: window.percent * 100,
                budget: 100,
                estimated: false
            )
            let percentage = value + (stale && value != "—" ? "*" : "")
            let staleSuffix = stale ? " · \(L("stale"))" : ""
            let label = L("Codex %@ quota", window.label)
            return MenubarIndicatorItem(
                id: item.id,
                label: label,
                percentage: percentage,
                estimated: false,
                stale: stale,
                accessibilityLabel: L(
                    "Codex live quota: %@ of %@ used%@",
                    value,
                    window.label,
                    staleSuffix
                ),
                tooltipSummary: L("Codex %@ quota %@", window.label, percentage)
            )
        }
    }

    private var lastWrittenBadgeGenerated: String?

    // Mirror the freshest in-memory payload to disk so the badge survives an app
    // restart. Skips redundant writes by tracking the last payload's `generated`
    // stamp. This is the only writer now that the launchd fetcher is gone.
    private func persistBadgeStatusFile() {
        // Only persist the unscoped (All) badge. Config selection resets to All
        // on relaunch, so a scoped payload on disk would show the wrong config's
        // number at next launch.
        guard store.selectedClaudeConfigSourceId == nil else { return }
        guard let payload = store.menubarPayload else { return }
        guard payload.generated != lastWrittenBadgeGenerated else { return }
        do {
            try MenubarStatusCache.standard().writeStatus(payload)
            lastWrittenBadgeGenerated = payload.generated
        } catch {
            NSLog("CodeBurn: failed to write badge status file: \(error)")
        }
    }

    // MARK: - Popover

    private func setupPopover() {
        popover = NSPopover()
        popover.contentSize = NSSize(width: popoverWidth, height: popoverHeight)
        popover.behavior = .transient  // auto-close only on explicit outside click
        popover.animates = true
        popover.delegate = self

        popover.contentViewController = makePopoverContent()
    }

    /// Built fresh for every show and dropped on close: a popover content view
    /// that outlives its window kept re-laying itself out at display cadence
    /// after being shown once during the first load (6 percent idle CPU until
    /// relaunch). Rebuilding a 360pt view on open is far cheaper than that.
    private func makePopoverContent() -> NSViewController {
        let monthFormatter = DateFormatter()
        monthFormatter.setLocalizedDateFormatFromTemplate("LLLL yyyy")
        let content = MenuBarContent(
            usageItems: menubarIndicatorItems(),
            monthLabel: monthFormatter.string(from: Date())
        )
            .environment(store)
            .environment(updateChecker)
            .frame(width: popoverWidth)

        let hosting = NSHostingController(rootView: content)
        // Let the popover size itself from preferredContentSize only. With the
        // default options the hosting view also pushes min/max content sizes at
        // its window on every pass, and once the popover has been shown while
        // loading (content 520pt tall, then the real height), the closed
        // popover keeps re-laying itself out at display cadence: 6 percent idle
        // CPU until relaunch.
        hosting.sizingOptions = [.preferredContentSize]
        return hosting
    }

    @objc private func handleButtonClick(_ sender: AnyObject?) {
        guard let button = statusItem.button,
              let event = NSApp.currentEvent else { return }

        // Legacy right-click path for macOS <= 26 (no-op on 27, where the action
        // never receives a right-mouse event — the global monitor handles it).
        if event.type == .rightMouseUp {
            showContextMenu(from: button)
            return
        }

        if popover.isShown {
            popover.performClose(sender)
        } else {
            // Do NOT call NSApp.activate(ignoringOtherApps:) here. On macOS
            // Tahoe an accessory app activating while a popover anchors to
            // its NSStatusItem can race with the system menu bar's auto-hide
            // logic and leave the user's apple-menu hidden until the popover
            // closes. The popover's window takes keyboard focus on its own
            // via makeKeyAndOrderFront, which is enough for keystrokes to
            // reach the SwiftUI content.
            if popover.contentViewController == nil {
                popover.contentViewController = makePopoverContent()
            }
            store.menuPopoverVisible = true
            Telemetry.shared.track("popover_open")
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                // Pin the popover's window above the status-bar layer but tag
                // it as auxiliary so macOS Tahoe does not treat it as an
                // app-level focus event — that's what was hiding the system
                // menu bar (Terminal's apple-logo / Shell / Edit / View row)
                // every time the popover opened.
                window.level = .statusBar
                window.collectionBehavior.insert(.fullScreenAuxiliary)
                window.collectionBehavior.insert(.canJoinAllSpaces)
                window.makeKeyAndOrderFront(nil)
            }
            refreshPayloadForPopoverOpen()
            refreshLiveQuotaProgressForPopoverOpen()
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        // Debounce: on macOS <= 26 both the legacy action path and the global
        // monitor can fire for a single right-click. Present at most once per click.
        // Policy lives in StatusItemContextMenuPolicy so the gate is unit-tested (#802).
        guard StatusItemContextMenuPolicy.acceptPresent(
            now: Date(),
            lastPresentedAt: &lastContextMenuPresentedAt
        ) else { return }

        // Don't let an open popover steal the click / sit under the menu.
        if popover?.isShown == true {
            popover.performClose(nil)
        }

        let menu = NSMenu()

        // Show the same monthly percentages as the status item.
        let usageItem = NSMenuItem(title: contextMenuUsageSummary(), action: nil, keyEquivalent: "")
        usageItem.isEnabled = false
        menu.addItem(usageItem)

        let settingsItem = NSMenuItem(title: L("Settings…"), action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")
        menu.addItem(settingsItem)

        let dockSettingsItem = NSMenuItem(title: L("Capacity Dock Settings…"), action: #selector(openCapacityDockSettings), keyEquivalent: "")
        dockSettingsItem.target = self
        dockSettingsItem.image = NSImage(systemSymbolName: "rectangle.trailinghalf.inset.filled.arrow.trailing", accessibilityDescription: "Capacity Dock")
        menu.addItem(dockSettingsItem)

        let connectCursor = NSMenuItem(title: L("Connect Cursor usage…"), action: #selector(connectCursorPersonalSpend), keyEquivalent: "")
        connectCursor.target = self
        menu.addItem(connectCursor)

        let refreshNow = NSMenuItem(title: L("Refresh Now"), action: #selector(refreshNowAction), keyEquivalent: "")
        refreshNow.target = self
        menu.addItem(refreshNow)

        if updateChecker.supportsAutomaticUpdates {
            let updateItem = NSMenuItem(title: L("Check for Updates"), action: #selector(checkForUpdates), keyEquivalent: "")
            updateItem.target = self
            menu.addItem(updateItem)
        }

        let aboutItem = NSMenuItem(title: L("About Agent Spendbar"), action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(title: L("Quit Agent Spendbar"), action: #selector(quitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        // Present via the status item's own menu slot. AppKit positions and tracks
        // that menu correctly under the status item (no scroll chevron / first-row
        // jump). Manual NSMenu.popUp(at:in:) is what caused the jump: the menu was
        // tracked against a point while the cursor still sat on the status item
        // above it, so the first mouse move engaged scroll mode.
        //
        // #472 dropped this pattern because assigning `statusItem.menu` from the
        // right-mouse *action* never ran on macOS 27 (right-clicks no longer reach
        // the button action). We still open from our global rightMouseUp monitor
        // (or the legacy action on ≤26); once we set `statusItem.menu` ourselves,
        // performClick is just "open the attached menu" and works on 27 too.
        //
        // menuDidClose clears `statusItem.menu` so the next left-click hits our
        // action (popover) instead of re-opening this menu.
        menu.delegate = self
        contextMenu = menu
        statusItem.menu = menu
        button.performClick(nil)
    }

    // MARK: - NSMenuDelegate

    // AppKit invokes menu callbacks on the main thread. Clear the status-item
    // menu slot so the next left-click hits our action (popover) again.
    nonisolated func menuDidClose(_ menu: NSMenu) {
        // Hop explicitly — don't assumeIsolated across the NSMenuDelegate boundary
        // under Swift 6 strict concurrency (NSMenu isn't Sendable).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Always clear: we only ever attach our own context menu to the item.
            self.statusItem.menu = nil
            self.contextMenu = nil
        }
    }

    /// One-line monthly percentage summary for the context menu.
    private func contextMenuUsageSummary() -> String {
        L("Monthly usage") + " · " + monthlyBudgetItems().map { "\($0.label) \($0.percentage)" }.joined(separator: " · ")
    }

    private var settingsWindowController: NSWindowController?

    @objc private func openAbout() {
        store.settingsTab = "about"
        openSettings()
    }

    @objc private func openCapacityDockSettings() {
        // The Capacity Dock controls live in the General pane; jump straight there.
        store.settingsTab = "general"
        openSettings()
    }

    @objc private func openSettings() {
        Telemetry.shared.track("settings_open")
        // Accessory-policy apps (no Dock icon, no main menu) don't get the
        // SwiftUI Settings scene wired into the responder chain reliably, so
        // the standard `showSettingsWindow:` selector silently no-ops. We host
        // the SwiftUI view in our own NSWindowController instead.
        if let controller = settingsWindowController {
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(
            rootView: SettingsView().environment(store).environment(updateChecker)
        )
        let window = NSWindow(
            // The view's own minimum, so the window is never positioned at a
            // placeholder size that SwiftUI then grows away from the screen.
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SettingsView.windowWidth,
                height: SettingsView.windowHeight
            ),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L("Agent Spendbar Settings")
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        let savedFrame = window.setFrameUsingName(Self.settingsFrameAutosaveName) ? window.frame : nil
        window.setFrameAutosaveName(Self.settingsFrameAutosaveName)
        placeSettingsWindow(window, savedFrame: savedFrame)
        let controller = NSWindowController(window: window)
        // Cascading would walk the window away from where we just put it.
        controller.shouldCascadeWindows = false
        settingsWindowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        // SwiftUI can still resize the window past the initial contentRect after
        // first layout, and a resize keeps the top-left corner. Place it again
        // once that settles, at whatever size it ended up.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            self.placeSettingsWindow(window, savedFrame: savedFrame)
        }
    }

    private static let settingsFrameAutosaveName = "AgentSpendbar.SettingsWindow"

    private func placeSettingsWindow(_ window: NSWindow, savedFrame: NSRect?) {
        // The popover's screen is the one the user is looking at.
        let active = statusItem?.button?.window?.screen ?? NSScreen.main
        guard let active else { return }
        window.setFrameOrigin(SettingsWindowPlacement.origin(
            savedFrame: savedFrame,
            size: window.frame.size,
            activeVisibleFrame: active.visibleFrame,
            screenVisibleFrames: NSScreen.screens.map(\.visibleFrame)
        ))
    }

    @objc private func refreshNowAction() {
        refreshSubscriptionNow()
    }

    private func codeburnAlertIcon() -> NSImage? {
        guard let flame = AboutFlameImage.load(), let icon = flame.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 64, height: 64 * flame.size.height / flame.size.width)
        icon.isTemplate = false
        return icon
    }

    @objc private func checkForUpdates() {
        Task {
            await updateChecker.check()
            let alert = NSAlert()
            alert.icon = codeburnAlertIcon()
            if let error = updateChecker.updateError {
                alert.messageText = L("Update Check Failed")
                alert.informativeText = error
                alert.alertStyle = .warning
            } else if updateChecker.updateAvailable, let latest = updateChecker.latestVersion {
                alert.messageText = L("Update Available")
                let header = L(
                    "%1$@ is available (you have %2$@).",
                    AppVersion.display(latest),
                    AppVersion.display(updateChecker.currentVersion)
                )
                if updateChecker.cliTooOldForUpdate {
                    alert.informativeText = L(
                        "%1$@ Your codeburn CLI is too old to install it. First run:\n\n%2$@\n\nthen:\n\ncodeburn menubar --force",
                        header,
                        updateChecker.cliUpdateCommand
                    )
                } else {
                    alert.informativeText = L("%@ Run:\n\ncodeburn menubar --force", header)
                }
                alert.alertStyle = .informational
            } else {
                alert.messageText = L("Up to Date")
                alert.informativeText = L(
                    "You're on the latest version (%@).",
                    AppVersion.display(updateChecker.currentVersion)
                )
                alert.alertStyle = .informational
            }
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - NSPopoverDelegate

    func popoverShouldDetach(_ popover: NSPopover) -> Bool {
        false
    }

    func popoverDidClose(_ notification: Notification) {
        store.menuPopoverVisible = false
        popover.contentViewController = nil
        // Catch up on any menubar title updates that were skipped while the
        // popover was anchored.
        refreshStatusButton()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        // Only the release notice installs anything. Every other poster shares
        // this delegate, so a tap on one of those must not start an update.
        guard response.notification.request.identifier
            .hasPrefix(UpdateChecker.notificationIdentifierPrefix) else { return }
        await MainActor.run { self.updateChecker.performFullUpdate() }
    }
}
