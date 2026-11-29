import Cocoa
import CodexProfileCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var codexMenuImage: NSImage?
    private var claudeMenuImage: NSImage?
    private var codexMenuCountdownText = ""
    private var claudeMenuCountdownTexts: [String] = ["", ""]
    private var codexMenuTooltip = "Codex — usage unavailable"
    private var claudeMenuTooltip = "Claude Code — usage unavailable"
    private var lastMenuBarSignature: String?
    private var lastMenuBarImageSetAt: Date?
    private var lastLoggedMenuBarSummary: String?
    private var didLogMissingMenuBarButton = false
    private var claudeStore: ClaudeProfileStore!
    private var claudeRefreshTimer: Timer?
    private var externalStore: ExternalProviderStore!
    private var externalRefreshTimer: Timer?
    private var menuBarDisplayRefreshTimer: Timer?
    private var store: ProfileStore!
    private var usageProvider: UsageProvider!
    private var resetScheduler: BankedResetScheduler!
    private var isRenewing = false
    private var periodicRefreshTimer: Timer?
    private var activeRefreshTimer: Timer?
    private var menu: PersistentActionMenu!
    private weak var refreshMenuItem: PersistentRefreshMenuItem?
    private var liveAuthWarning: LiveAuthWarning?
    private var lastLiveAuthMtime: Date?
    private var isMenuOpen = false
    private var menuRefreshRetryTask: Task<Void, Never>?
    private var hasPendingForcedRefresh = false
    private var hasPendingActiveRefresh = false
    private var hasPendingRecoveryNotice = false
    private var hasShownRecoveryNotice = false
    private var canHandleRecoveryNotices = false
    private let refreshPreferences = RefreshPreferences()
    private let sparkleUpdater = SparkleUpdater()
    /// Last provider selection observed by the app, used to cancel in-flight
    /// background work the moment a provider is hidden and to refresh on re-enable.
    private var lastVisibleProviders: [ProviderID] = []
    /// SMAppService unregisters asynchronously. A visible-provider registration
    /// must never be issued until that completion has run, so remember any
    /// visibility sync request that arrives while removal is still in flight.
    private var renewalAgentUnregisterInFlight = false
    private var renewalAgentSyncAfterUnregister = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        CoreLogger.configure { level, message, metadata in
            switch level {
            case .info:
                AppLogger.info(message, metadata: metadata)
            case .warning:
                AppLogger.warning(message, metadata: metadata)
            case .error:
                AppLogger.error(message, metadata: metadata)
            }
        }
        AppLogger.info("App launched", metadata: ["version": AppInfo.version])
        let decision = StartupIdentityGate.classify(
            bundleURL: Bundle.main.bundleURL,
            environment: ProcessInfo.processInfo.environment,
            realHome: FileManager.default.homeDirectoryForCurrentUser,
            hasDataProtectionKeychainAccess: ProcessSigningIdentity.hasDataProtectionKeychainAccess)
        let outcome = StartupIdentityGate.resolveRecovery(
            decision: decision,
            validateInstalledBundle: StartupIdentityGate.validateInstalledBundle,
            handoff: StartupIdentityGate.handoffToInstalledApp,
            scheduleTermination: { [weak self] in self?.scheduleRecoveryTermination() },
            continueStartup: { [weak self] in self?.continueStartup(decision: decision) },
            presentInvalidCandidate: { [weak self] in self?.presentRecoveryFailure() })
        guard outcome == .continued else { return }
    }

    private func continueStartup(decision: StartupIdentityGate.Decision) {
        self.canHandleRecoveryNotices = StartupIdentityGate.canHandleRecoveryNotice(
            decision: decision)
        self.lastVisibleProviders = ProviderVisibility.selection()
        if decision == .production {
            guard !self.terminateIfInstalledInstanceIsRunning() else { return }
            LaunchAtLogin.migrateLegacyLaunchAgentIfNeeded()
            self.syncRenewalAgentRegistration()
        }

        if AppInfo.isLocalBuild {
            guard !self.terminateIfLocalInstanceIsRunning() else { return }
            LaunchAtLogin.migrateLegacyLaunchAgentIfNeeded()
        }
        let environment = ProcessInfo.processInfo.environment
        if decision == .isolated {
            self.store = ProfileStore(
                authVault: StartupIdentityGate.makeIsolatedAuthVault(environment: environment),
                environment: environment)
        } else {
            self.store = ProfileStore(environment: environment)
        }
        self.claudeStore = ClaudeProfileStore(environment: environment)
        self.claudeStore.isVisible = { ProviderVisibility.isVisible(.claude) }
        self.claudeStore.onChange = { [weak self] in
            self?.updateClaudeIcon()
            if self?.isMenuOpen == true { self?.rebuildMenu() }
        }
        self.externalStore = ExternalProviderStore(adapters: [AntigravityProviderAdapter(), GLMProviderAdapter()])
        self.externalStore.isVisible = { ProviderVisibility.isVisible($0) }
        self.externalStore.onChange = { [weak self] in
            self?.updateCombinedIcon()
            if self?.isMenuOpen == true { self?.rebuildMenu() }
        }
        self.usageProvider = UsageProvider(store: self.store)
        self.usageProvider.isVisible = { ProviderVisibility.isVisible(.codex) }
        self.resetScheduler = BankedResetScheduler(store: self.store)
        self.resetScheduler.canRun = { [weak self] in
            guard let self else { return false }
            return ProviderVisibility.isVisible(.codex)
                && !self.usageProvider.isRefreshing && !self.isRenewing
        }
        self.resetScheduler.diagnosticBlockReason = { [weak self] in
            guard let self else { return "app_unavailable" }
            if !ProviderVisibility.isVisible(.codex) { return "provider_hidden" }
            if self.isRenewing { return "renewal" }
            return self.usageProvider.isRefreshing ? "usage_refresh" : nil
        }
        self.resetScheduler.diagnosticContext = { [weak self] in
            guard let self else { return [:] }
            return ["settings_visible": String(SettingsWindow.isVisible),
                "menu_open": String(self.isMenuOpen)]
        }
        self.resetScheduler.onCompletion = { [weak self] in
            guard let self else { return }
            self.updateIcon()
            if self.isMenuOpen { self.rebuildMenu() }
            self.hasPendingForcedRefresh = false
            self.requestRefresh(force: true)
        }
        self.resetScheduler.start()
        self.syncActiveProfile(force: true)

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem.autosaveName = "CodexMultiSwitcherProviders"
        self.statusItem.button?.image = IconRenderer.renderEmpty()
        self.statusItem.button?.imageScaling = .scaleNone
        #if CODEX_MULTI_SWITCHER_PREVIEW
            self.statusItem.button?.toolTip = "Codex Multi Switcher Preview — usage for the selected profile"
        #endif

        self.menu = PersistentActionMenu(refreshAction: { [weak self] in
            self?.refreshAll()
        })
        self.menu.delegate = self
        self.statusItem.menu = self.menu
        self.updateClaudeIcon()
        self.claudeStore.refresh(respectingVisibility: true)
        let claudeTimer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.claudeStore.refresh(respectingVisibility: true)
                self?.updateIcon()
            }
        }
        RunLoop.main.add(claudeTimer, forMode: .common)
        self.claudeRefreshTimer = claudeTimer
        self.externalStore.refresh(respectingVisibility: true)
        let externalTimer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.externalStore.refresh(respectingVisibility: true) }
        }
        RunLoop.main.add(externalTimer, forMode: .common)
        self.externalRefreshTimer = externalTimer
        let displayTimer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshMenuBarDisplay()
            }
        }
        RunLoop.main.add(displayTimer, forMode: .common)
        self.menuBarDisplayRefreshTimer = displayTimer
        if self.canHandleRecoveryNotices {
            self.registerRecoveryNoticeObserver()
        }

        self.registerWorkspaceObservers()
        NotificationCenter.default.addObserver(self, selector: #selector(self.quotaDisplayChanged),
            name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        self.usageProvider.onRefreshComplete = { [weak self] in
            self?.handleRefreshComplete()
        }
        self.usageProvider.onProfileRefresh = { [weak self] _ in
            guard let self else { return }
            self.updateIcon()
            if self.isMenuOpen { self.rebuildMenu() }
        }
        self.startPeriodicRefreshTimer()
        // Renewal and the first usage refresh both touch the shared lease/auth
        // state; requestRefresh() only schedules a Task while startRenewal()
        // spawns its subprocess synchronously, so firing both here would race
        // with no coordination between them. Sequence instead: the first usage
        // refresh fires from the renewal's completion handler.
        self.startRenewal()

        self.sparkleUpdater.startIfBundledApp()
        if ((AppInfo.isPreview || AppInfo.isLocalBuild) && !ProcessInfo.processInfo.arguments.contains("--launch-at-login"))
            || ProcessInfo.processInfo.arguments.contains("--settings") {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
        }
        if self.canHandleRecoveryNotices {
            self.prepareRecoveryNoticeIfNeeded()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard self.store != nil else { return false }
        self.openSettings()
        return true
    }

    private func terminateIfLocalInstanceIsRunning() -> Bool {
        let current = NSRunningApplication.current
        let url = Bundle.main.bundleURL.standardizedFileURL
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.codexmultiswitcher.local")
            .filter({ $0.processIdentifier != current.processIdentifier && $0.bundleURL?.standardizedFileURL == url })
            .filter({ Self.launchedBefore($0, current) }).first else { return false }
        _ = running.activate(options: [.activateAllWindows])
        NSApp.terminate(nil)
        return true
    }

    private func terminateIfInstalledInstanceIsRunning() -> Bool {
        let installedBundleURL = StartupIdentityGate.installedBundleURL.standardizedFileURL
        let installedExecutableURL = installedBundleURL
            .appendingPathComponent("Contents/MacOS/CodexMultiSwitcher")
        let current = NSRunningApplication.current

        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.codexmultiswitcher.app")
            .filter { application in
                guard application.processIdentifier != current.processIdentifier,
                      let bundleURL = application.bundleURL,
                      let executableURL = application.executableURL else { return false }
                return Self.isLiteralURL(bundleURL, expected: installedBundleURL)
                    && Self.isLiteralURL(executableURL, expected: installedExecutableURL)
            }
            .filter { Self.launchedBefore($0, current) }
            .min { Self.launchedBefore($0, $1) }
        guard let running else { return false }

        AppLogger.info("Installed app is already running; activating it and terminating newcomer")
        _ = running.activate(options: [.activateAllWindows])
        NSApp.terminate(nil)
        return true
    }

    private static func launchedBefore(
        _ lhs: NSRunningApplication,
        _ rhs: NSRunningApplication
    ) -> Bool {
        if let lhsDate = lhs.launchDate,
           let rhsDate = rhs.launchDate,
           lhsDate != rhsDate {
            return lhsDate < rhsDate
        }
        return lhs.processIdentifier < rhs.processIdentifier
    }

    private static func canonicalURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func isLiteralURL(_ url: URL, expected: URL) -> Bool {
        let standardizedURL = url.standardizedFileURL
        return standardizedURL == expected
            && Self.canonicalURL(standardizedURL) == standardizedURL
    }

    deinit {
        self.periodicRefreshTimer?.invalidate()
        self.activeRefreshTimer?.invalidate()
        self.claudeRefreshTimer?.invalidate()
        self.externalRefreshTimer?.invalidate()
        self.menuBarDisplayRefreshTimer?.invalidate()
        self.menuRefreshRetryTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        guard self.store != nil, self.usageProvider != nil else { return }
        self.isMenuOpen = true
        self.claudeStore.refresh(respectingVisibility: true)
        if self.refreshPreferences.refreshWhenMenuOpens { self.externalStore.refresh(respectingVisibility: true) }
        self.syncActiveProfile()
        self.rebuildMenu()
        if self.refreshPreferences.refreshWhenMenuOpens {
            self.requestRefresh(activeOnly: true)
            self.scheduleOpenMenuRefreshRetry()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        self.isMenuOpen = false
        if self.hasShownRecoveryNotice {
            if self.canHandleRecoveryNotices {
                StartupIdentityGate.acknowledgeRecoveryNotice()
            }
            self.hasPendingRecoveryNotice = false
            self.hasShownRecoveryNotice = false
        }
        self.menuRefreshRetryTask?.cancel()
        self.menuRefreshRetryTask = nil
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        self.refreshMenuItem?.setHighlighted(item === self.refreshMenuItem)
    }

    // MARK: - Timer

    private func startPeriodicRefreshTimer() {
        self.periodicRefreshTimer?.invalidate()
        self.periodicRefreshTimer = nil
        self.activeRefreshTimer?.invalidate()
        self.activeRefreshTimer = nil
        if let interval = self.refreshPreferences.interval.timerInterval {
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncActiveProfile()
                    self.requestRefresh()
                }
            }
            timer.tolerance = min(5, interval * 0.05)
            RunLoop.main.add(timer, forMode: .common)
            self.periodicRefreshTimer = timer
        }
        if self.refreshPreferences.refreshActiveAccountAutomatically {
            let timer = Timer(timeInterval: RefreshPreferences.activeAccountRefreshInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncActiveProfile()
                    self.updateIcon()
                    self.requestRefresh(activeOnly: true)
                }
            }
            timer.tolerance = 0
            RunLoop.main.add(timer, forMode: .common)
            self.activeRefreshTimer = timer
        }
    }

    /// Exit codes `renew --json` can report. 0 and 3 are non-failure outcomes;
    /// everything else is a real problem the app should surface instead of
    /// logging at INFO as if nothing happened. 7 (watchdog timeout) is not
    /// reachable here: the watchdog's exit() preempts the JSON print, so that
    /// path already lands in the CodexBridgeError.failure branch below.
    private static let renewalOkExitStatuses: Set<Int32> = [0, 3]

    private func startRenewal() {
        // Renewal spawns the helper CLI and touches credentials: never run it
        // for a hidden provider. The first usage refresh is unnecessary then too.
        guard ProviderVisibility.isVisible(.codex) else { return }
        guard let path = CodexBridge.codexProfilePath() else {
            AppLogger.warning("Skipping renewal; codex-profile helper not found")
            self.requestRefresh()
            return
        }

        self.isRenewing = true
        CodexBridge.runCommand(path: path, arguments: ["renew", "--json"]) { [weak self] result in
            DispatchQueue.main.async {
                self?.handleRenewalResult(result)
            }
        }
    }

    private func handleRenewalResult(
        _ result: Result<CodexBridge.CommandResult, CodexBridgeError>
    ) {
        self.isRenewing = false
        defer { self.requestRefresh(force: self.hasPendingForcedRefresh) }
        switch result {
        case let .success(command):
            do {
                let report = try JSONDecoder().decode(
                    RenewalReport.self,
                    from: Data(command.stdout.utf8))
                for record in report.records {
                    self.store.recordRenewalState(
                        RenewalState(
                            action: record.action,
                            reason: record.reason,
                            timestamp: Date(),
                            credentialFingerprint: record.credential),
                        for: record.id)
                }
                self.store.recordRenewalRun(
                    LastRenewalRun(timestamp: Date(), exitStatus: command.status, recordCount: report.records.count))
                if Self.renewalOkExitStatuses.contains(command.status) {
                    AppLogger.info("Credential renewal completed",
                                   metadata: [
                                       "status": "\(command.status)",
                                       "records": "\(report.records.count)",
                                   ])
                } else {
                    AppLogger.warning("Credential renewal reported a failure",
                                       metadata: [
                                           "status": "\(command.status)",
                                           "records": "\(report.records.count)",
                                       ])
                }
            } catch {
                self.store.recordRenewalRun(
                    LastRenewalRun(timestamp: Date(), exitStatus: command.status, recordCount: nil))
                AppLogger.warning("Could not parse credential renewal output",
                                  metadata: ["error": error.localizedDescription])
            }
        case let .failure(error):
            self.store.recordRenewalRun(
                LastRenewalRun(timestamp: Date(), exitStatus: nil, recordCount: nil))
            AppLogger.warning("Could not run credential renewal",
                              metadata: ["error": error.localizedDescription])
        }
    }

    private struct RenewalReport: Decodable {
        let records: [RenewalRecord]
    }

    private struct RenewalRecord: Decodable {
        let id: String
        let action: String
        let reason: String
        let credential: String?
    }

    private func registerWorkspaceObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(self.handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil)
    }

    @objc private func handleSystemWake() {
        guard self.store != nil, self.usageProvider != nil else { return }
        AppLogger.info("System woke; forcing usage refresh")
        self.resetScheduler.checkDueSchedules(reason: "system_wake")
        self.externalStore.refresh(force: true, respectingVisibility: true)
        self.claudeStore.refresh(respectingVisibility: true)
        self.syncActiveProfile(force: true)
        self.updateIcon()
        self.requestRefresh(force: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard self.store != nil, self.usageProvider != nil else { return }
        self.syncActiveProfile()
        self.requestRefresh(activeOnly: true)
    }

    private func handleRefreshComplete() {
        guard self.store != nil, self.usageProvider != nil else { return }
        if self.hasPendingForcedRefresh {
            self.hasPendingForcedRefresh = false
            self.hasPendingActiveRefresh = false
            self.requestRefresh(force: true)
        } else if self.hasPendingActiveRefresh {
            self.hasPendingActiveRefresh = false
            self.requestRefresh(activeOnly: true)
        } else {
            self.refreshMenuItem?.setEnabled(true)
        }
        self.updateIcon()
        self.resetScheduler.checkDueSchedules(reason: "refresh_complete")
        guard self.isMenuOpen else { return }
        self.rebuildMenu()
    }

    private func scheduleOpenMenuRefreshRetry() {
        self.menuRefreshRetryTask?.cancel()
        self.menuRefreshRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            guard self.isMenuOpen else { return }
            guard !self.usageProvider.isRefreshing else { return }
            guard self.hasDisplayedStaleOrLoadingActiveProfile() else { return }
            AppLogger.info("Retrying menu-open usage refresh because stale data is still visible")
            self.requestRefresh(activeOnly: true)
        }
    }

    private func hasDisplayedStaleOrLoadingActiveProfile() -> Bool {
        guard let id = self.store.liveProfileId else { return false }
        switch self.store.statuses[id] ?? .notSetUp {
        case .loading, .stale:
            return true
        default:
            return false
        }
    }

    // MARK: - Icon

    func updateIcon(composite: Bool = true) {
        guard self.store != nil, self.statusItem != nil else { return }
        defer {
            if composite { self.updateCombinedIcon() }
        }
        let displayedId = self.store.liveProfileId
            ?? ((AppInfo.isPreview || AppInfo.isLocalBuild) ? self.store.config.activeProfile : nil)
        guard let displayedId else {
            self.codexMenuImage = IconRenderer.renderEmpty()
            self.codexMenuCountdownText = ""
            self.codexMenuTooltip = "Codex — usage unavailable"
            return
        }

        if let status = self.store.statuses[displayedId], let snap = status.snapshot {
            let now = Date()
            let cached = status.usageIsCached || UsageFreshness.isCached(
                fetchedAt: snap.fetchedAt, isActive: self.store.liveProfileId == displayedId, now: now)
            let weeklyOnly = !snap.hasPrimaryWindow && snap.hasSecondaryWindow && snap.secondaryWindowDurationMins == 10080
            let primaryRemaining: Int? = snap.hasPrimaryWindow && (snap.primaryResetAt.map { $0 > now } ?? true)
                ? max(0, min(100, 100 - snap.primaryUsedPercent)) : nil
            let secondaryRemaining: Int? = snap.hasSecondaryWindow && (snap.secondaryResetAt.map { $0 > now } ?? true)
                ? max(0, min(100, 100 - snap.secondaryUsedPercent)) : nil
            let showResetCountdown = MenuBarDisplayPreferences.showsWeeklyResetCountdown()
            self.codexMenuImage = IconRenderer.render(
                primaryRemainingPercent: primaryRemaining,
                secondaryRemainingPercent: secondaryRemaining,
                primaryShowsUsed: UserDefaults.standard.bool(forKey: QuotaDisplayPreferences.primaryKey),
                secondaryShowsUsed: UserDefaults.standard.bool(forKey: QuotaDisplayPreferences.secondaryKey), cached: cached,
                weeklyOnly: weeklyOnly, weeklyResetAt: snap.secondaryResetAt,
                showResetCountdown: showResetCountdown)
            self.codexMenuCountdownText = weeklyOnly
                ? Self.renderedResetCountdown(resetAt: snap.secondaryResetAt, now: now, show: showResetCountdown)
                : ""
            let profileLabel = self.store.config.profiles
                .first(where: { $0.id == displayedId })?.label ?? "Profile \(displayedId)"
            let profileState = self.store.liveProfileId == displayedId ? "Active" : "Selected"
            let primaryDescription = weeklyOnly ? "" : " · 5h: \(primaryRemaining.map { "\($0)% left" } ?? "Not reported or awaiting update")"
            let resetDescription = snap.secondaryResetAt.map { " · Weekly quota resets: \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
            self.codexMenuTooltip =
                "Codex · \(profileState) \(profileLabel) · \(cached ? "Cached observation" : "Current usage")\(primaryDescription) · Week: \(secondaryRemaining.map { "\($0)% left" } ?? "Not reported or awaiting update")\(resetDescription) · \(snap.fetchedAt.formatted(date: .abbreviated, time: .shortened))"
        } else {
            self.codexMenuImage = IconRenderer.renderEmpty()
            self.codexMenuCountdownText = ""
            self.codexMenuTooltip = "Codex Multi Switcher — usage unavailable"
        }
    }

    @objc private func quotaDisplayChanged() {
        self.handleProviderVisibilityChange()
        self.updateIcon()
        self.updateClaudeIcon()
        if self.isMenuOpen { self.rebuildMenu() }
    }

    /// Registers or removes the daily renewal LaunchAgent with the Codex provider's
    /// visibility. Both directions are no-ops for builds that cannot host the agent.
    /// Registration is serialized behind any in-flight removal: SMAppService only
    /// makes re-registration safe once the unregister completion has run.
    private func syncRenewalAgentRegistration() {
        let codexVisible = ProviderVisibility.isVisible(.codex)
        if self.renewalAgentUnregisterInFlight {
            self.renewalAgentSyncAfterUnregister = true
            return
        }

        if codexVisible {
            do {
                try RenewalAgent.register()
            } catch {
                AppLogger.warning("Failed to register renewal agent",
                                  metadata: ["error": error.localizedDescription])
            }
        } else {
            let started = RenewalAgent.unregister { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.renewalAgentUnregisterInFlight = false
                    let syncAfterUnregister = self.renewalAgentSyncAfterUnregister
                    self.renewalAgentSyncAfterUnregister = false
                    if syncAfterUnregister {
                        // Re-read visibility here rather than replaying the old request:
                        // an off→on→off sequence must end unregistered, while off→on
                        // must register only now that removal has completed.
                        self.syncRenewalAgentRegistration()
                    }
                    NotificationCenter.default.post(name: .renewalAgentRegistrationDidChange, object: nil)
                }
            }
            self.renewalAgentUnregisterInFlight = started
        }
    }

    /// Visibility is an opt-in switch for refresh and polling, not just a display
    /// filter: hiding a provider cancels its in-flight work, and re-enabling it
    /// starts a fresh read. Startup profile discovery may still read existing local
    /// profile state, but hidden providers do not gain new background work here.
    private func handleProviderVisibilityChange() {
        guard self.usageProvider != nil else { return }
        let current = ProviderVisibility.selection()
        let previous = self.lastVisibleProviders
        guard current != previous else { return }
        self.lastVisibleProviders = current

        for provider in ProviderID.allCases where previous.contains(provider) && !current.contains(provider) {
            AppLogger.info("Provider hidden; stopping its background work", metadata: ["provider": provider.rawValue])
            switch provider {
            case .codex:
                self.usageProvider.cancelRefreshes()
                self.liveAuthWarning = nil
                self.syncRenewalAgentRegistration()
            case .claude:
                self.claudeStore.cancelRefresh()
            case .antigravity, .glm:
                self.externalStore.cancel(provider)
            }
        }
        for provider in ProviderID.allCases where !previous.contains(provider) && current.contains(provider) {
            AppLogger.info("Provider enabled; refreshing its quota", metadata: ["provider": provider.rawValue])
            switch provider {
            case .codex:
                self.syncRenewalAgentRegistration()
                self.syncActiveProfile(force: true)
                self.requestRefresh(force: true)
            case .claude:
                self.claudeStore.refresh(force: true)
            case .antigravity, .glm:
                self.externalStore.refresh(provider, force: true)
            }
        }
    }

    private static func resetSummary(_ windows: [(String, Date?)], now: Date = Date()) -> String {
        let text = windows.compactMap { item -> String? in
            guard let resetAt = item.1, resetAt > now else { return nil }
            return "\(item.0) \(resetAt.formatted(date: .abbreviated, time: .shortened))"
        }.joined(separator: ", ")
        return text.isEmpty ? "" : " · Resets: \(text)"
    }

    private static func externalResetSummary(_ snapshot: ProviderUsageSnapshot?, now: Date = Date()) -> String {
        guard let snapshot else { return "" }
        let windows = ProviderQuotaPresentation.selectedBuckets(snapshot).map { bucket -> (String, Date?) in
            let title = snapshot.provider == .antigravity
                ? (bucket.group == .gemini ? "Gemini " : "Other ") + bucket.title
                : bucket.title
            return (title, bucket.resetAt)
        }
        return Self.resetSummary(windows, now: now)
    }

    private static func renderedResetCountdown(resetAt: Date?, now: Date, show: Bool) -> String {
        IconRenderer.menuBarResetCountdown(resetAt: resetAt, now: now, show: show)?.string ?? ""
    }

    private static func claudeRenderedResetCountdowns(
        snapshot: ClaudeUsageSnapshot?, showFable: Bool, showResetCountdown: Bool, now: Date
    ) -> [String] {
        let usable = snapshot.map { $0.accountVerified && now.timeIntervalSince($0.observedAt) <= 86400 } ?? false
        func current(_ window: ClaudeUsageWindow?) -> ClaudeUsageWindow? {
            guard usable, let window, window.usedPercentage.isFinite,
                  window.resetsAt.map({ $0 > now }) ?? true else { return nil }
            return window
        }
        let weekly = current(snapshot?.sevenDay)
        let fable = showFable ? current(snapshot?.fable) : nil
        return [
            Self.renderedResetCountdown(resetAt: weekly?.resetsAt, now: now, show: showResetCountdown),
            Self.renderedResetCountdown(resetAt: fable?.resetsAt, now: now, show: showResetCountdown),
        ]
    }

    private static func externalRenderedResetCountdowns(
        provider: ProviderID, snapshot: ProviderUsageSnapshot?, showResetCountdown: Bool, now: Date
    ) -> [String] {
        ProviderQuotaPresentation.selectedBuckets(snapshot).map { bucket in
            let title = bucket.title.lowercased()
            guard title.contains("week") || (provider == .glm && bucket.id == "monthly-tools") else { return "" }
            return Self.renderedResetCountdown(resetAt: bucket.resetAt, now: now, show: showResetCountdown)
        }
    }

    private func updateClaudeIcon(composite: Bool = true) {
        guard self.claudeStore != nil else { return }
        let defaults = UserDefaults.standard
        let status = self.claudeStore.statuses[self.claudeStore.selectedID]
        let now = Date()
        let showFable = MenuBarDisplayPreferences.showsClaudeFableInMenuBar(in: defaults)
        let showResetCountdown = MenuBarDisplayPreferences.showsWeeklyResetCountdown(in: defaults)
        self.claudeMenuImage = ClaudeIconRenderer.render(
            snapshot: status?.usage,
            primaryShowsUsed: defaults.bool(forKey: ClaudeQuotaPreferences.fiveHourKey),
            secondaryShowsUsed: defaults.bool(forKey: ClaudeQuotaPreferences.weekKey),
            fableShowsUsed: defaults.bool(forKey: ClaudeQuotaPreferences.fableKey),
            showFable: showFable,
            showResetCountdown: showResetCountdown,
            now: now)
        self.claudeMenuCountdownTexts = Self.claudeRenderedResetCountdowns(
            snapshot: status?.usage, showFable: showFable, showResetCountdown: showResetCountdown, now: now)
        let label = self.claudeStore.profiles.first(where: { $0.id == self.claudeStore.selectedID })?.label ?? "Claude Code"
        let usageResets: String
        if let usage = status?.usage {
            usageResets = Self.resetSummary([
                ("5-hour", usage.fiveHour?.resetsAt),
                ("weekly", usage.sevenDay?.resetsAt),
                ("Fable weekly", showFable ? usage.fable?.resetsAt : nil),
            ])
        } else {
            usageResets = ""
        }
        if let usage = status?.usage, !usage.isStale, usage.accountVerified {
            self.claudeMenuTooltip = "Claude Code · \(label) · Last observed usage · \(usage.observedAt.formatted(date: .abbreviated, time: .shortened))"
                + usageResets
        } else {
            let reason = status?.error ?? "Waiting for current quota."
            self.claudeMenuTooltip = "Claude Code · \(label) · \(reason) Open Settings → Claude Code for details." + usageResets
        }
        if composite { self.updateCombinedIcon() }
    }

    private func refreshMenuBarDisplay() {
        self.updateIcon(composite: false)
        self.updateClaudeIcon(composite: false)
        self.updateCombinedIcon()
    }

    private func updateCombinedIcon() {
        guard self.statusItem != nil else { return }
        guard let button = self.statusItem.button else {
            if !self.didLogMissingMenuBarButton {
                self.didLogMissingMenuBarButton = true
                AppLogger.error("Menu bar button unavailable", metadata: [:])
            }
            return
        }
        let now = Date()
        let showResetCountdown = MenuBarDisplayPreferences.showsWeeklyResetCountdown()
        let providers = ProviderVisibility.selection()
        let selected = providers.map { provider -> (NSImage, String) in
            switch provider {
            case .codex: return (self.codexMenuImage ?? IconRenderer.renderEmpty(), "Codex")
            case .claude: return (self.claudeMenuImage ?? ClaudeIconRenderer.render(snapshot: nil,
                primaryShowsUsed: false, secondaryShowsUsed: false), "Claude Code")
            case .antigravity, .glm:
                return (ExternalProviderIconRenderer.render(provider: provider,
                    snapshot: self.externalStore?.snapshots[provider],
                    showResetCountdown: showResetCountdown, now: now), provider.displayName)
            }
        }
        let image = MenuBarCompositeRenderer.render(selected: selected)
        let tooltip = providers.map { provider in
            switch provider {
            case .codex: return self.codexMenuTooltip
            case .claude: return self.claudeMenuTooltip
            case .antigravity, .glm:
                let snapshot = self.externalStore?.snapshots[provider]
                let message = ProviderQuotaPresentation.message(snapshot, provider: provider)
                return provider.displayName + " · " + (message.isEmpty ? "Current subscription quota" : message)
                    + (snapshot?.account?.displayName.map { " · " + $0 } ?? "")
                    + Self.externalResetSummary(snapshot)
            }
        }.joined(separator: "\n")
        let summary = image.accessibilityDescription ?? ""
        let countdownSignature = providers.map { provider -> String in
            let countdowns: [String]
            switch provider {
            case .codex:
                countdowns = [self.codexMenuCountdownText]
            case .claude:
                countdowns = self.claudeMenuCountdownTexts
            case .antigravity, .glm:
                countdowns = Self.externalRenderedResetCountdowns(
                    provider: provider, snapshot: self.externalStore?.snapshots[provider],
                    showResetCountdown: showResetCountdown, now: now)
            }
            return provider.rawValue + ":" + countdowns.joined(separator: "\u{1F}")
        }.joined(separator: "\u{1E}")
        let signature = "\(summary)|\(image.size.width)x\(image.size.height)|\(tooltip)|\(countdownSignature)"
        if signature == self.lastMenuBarSignature,
            let lastSetAt = self.lastMenuBarImageSetAt,
            now.timeIntervalSince(lastSetAt) < 300 {
            return
        }
        button.image = image
        button.toolTip = tooltip
        button.needsDisplay = true
        button.invalidateIntrinsicContentSize()
        if summary != self.lastLoggedMenuBarSummary {
            self.lastLoggedMenuBarSummary = summary
            AppLogger.info("Menu bar icon updated", metadata: ["summary": String(summary.prefix(200))])
        }
        self.lastMenuBarSignature = signature
        self.lastMenuBarImageSetAt = now
    }

    // MARK: - Menu Construction

    private func rebuildMenu() {
        self.menu.removeAllItems()

        if self.hasPendingRecoveryNotice {
            let noticeItem = NSMenuItem(
                title: "Startup repaired — saved profiles unchanged",
                action: nil,
                keyEquivalent: "")
            noticeItem.isEnabled = false
            noticeItem.image = NSImage(
                systemSymbolName: "checkmark.circle.fill",
                accessibilityDescription: nil)
            self.menu.addItem(noticeItem)
            self.menu.addItem(.separator())
            if self.isMenuOpen {
                self.hasShownRecoveryNotice = true
            }
        }

        if let warning = self.liveAuthWarning {
            let warningItem = NSMenuItem(title: warning.message, action: nil, keyEquivalent: "")
            warningItem.isEnabled = false
            warningItem.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: nil)
            self.menu.addItem(warningItem)
            self.menu.addItem(.separator())
        }

        let providers = ProviderVisibility.selection()
        if providers.contains(.codex) {
            let codexCollapsed = UserDefaults.standard.bool(forKey: "codexMenuSectionCollapsed")
            self.addProviderSectionHeader(title: "Codex", collapsed: codexCollapsed) { [weak self] in
                self?.toggleMenuSection("codexMenuSectionCollapsed")
            }
            if !codexCollapsed {
                self.addUsageHeader()
                self.menu.addItem(.separator())

                let healthRecords = ProfileHealth.build(
                    profiles: self.store.config.profiles,
                    statuses: self.store.statuses,
                    activeProfileId: self.store.liveProfileId,
                    canActivateAuth: { id in self.store.authCanBeActivated(for: id) })
                var addedProfileSection = false
                var addedRecommendation = false

                if let activeHealth = healthRecords.first(where: \.isActive) {
                    self.addProfileCard(for: activeHealth)
                    addedProfileSection = true
                }

                if let recommendation = ProfileHealth.recommendation(from: healthRecords) {
                    if addedProfileSection { self.menu.addItem(.separator()) }
                    self.addRecommendationItem(for: recommendation)
                    addedProfileSection = true
                    addedRecommendation = true
                }

                let inactiveProfiles = ProfileHealth.menuOrderedInactive(healthRecords)
                if !inactiveProfiles.isEmpty {
                    if addedProfileSection {
                        if addedRecommendation {
                            self.menu.addItem(.separator())
                        } else {
                            self.addProfileDivider()
                        }
                    }
                    for (index, health) in inactiveProfiles.enumerated() {
                        self.addProfileCard(for: health)
                        if index != inactiveProfiles.indices.last {
                            self.addProfileDivider()
                        }
                    }
                    addedProfileSection = true
                }

                if addedProfileSection {
                    self.menu.addItem(.separator())
                }
            } else {
                self.menu.addItem(.separator())
            }
        }

        if providers.contains(.claude) {
            let claudeCollapsed = UserDefaults.standard.bool(forKey: "claudeMenuSectionCollapsed")
            let claudeView = ClaudeMenuSectionView(store: self.claudeStore,
                isCollapsed: claudeCollapsed,
                onToggle: { [weak self] in self?.toggleMenuSection("claudeMenuSectionCollapsed") },
                onSettings: { [weak self] in self?.openClaudeSettings() },
                onOpen: { [weak self] id in self?.claudeStore.openSession(id: id) })
            let claudeHost = NSHostingView(rootView: claudeView)
            claudeHost.frame = NSRect(x: 0, y: 0, width: 290,
                height: ClaudeMenuSectionView.height(for: self.claudeStore, isCollapsed: claudeCollapsed))
            let claudeItem = NSMenuItem()
            claudeItem.view = claudeHost
            self.menu.addItem(claudeItem)
            self.menu.addItem(.separator())
        }

        for provider in [ProviderID.antigravity, .glm] where providers.contains(provider) {
            let key = "\(provider.rawValue)MenuSectionCollapsed"
            let collapsed = UserDefaults.standard.bool(forKey: key)
            let view = ExternalProviderMenuSection(store: self.externalStore, provider: provider,
                isCollapsed: collapsed,
                onToggle: { [weak self] in self?.toggleMenuSection(key) },
                onSettings: { [weak self] in self?.showSettings(tab: provider == .antigravity ? 4 : 5) })
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 290, height: ExternalProviderMenuSection.height(
                snapshot: self.externalStore.snapshots[provider], collapsed: collapsed))
            let item = NSMenuItem()
            item.view = host
            self.menu.addItem(item)
            self.menu.addItem(.separator())
        }

        let refreshItem = self.menu.makeRefreshItem()
        refreshItem.setEnabled(!self.usageProvider.isRefreshing)
        self.refreshMenuItem = refreshItem
        self.menu.addItem(refreshItem)

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(self.openSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settingsItem.image?.size = NSSize(width: 13, height: 13)
        self.menu.addItem(settingsItem)

        self.sparkleUpdater.addMenuItem(to: self.menu)

        self.menu.addItem(.separator())

        let quitItem = NSMenuItem()
        quitItem.title = "Quit"
        quitItem.action = #selector(NSApplication.terminate(_:))
        quitItem.keyEquivalent = "q"
        quitItem.target = NSApp
        quitItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
        quitItem.image?.size = NSSize(width: 13, height: 13)
        self.menu.addItem(quitItem)
    }

    private var visibleStatusButton: NSStatusBarButton? { self.statusItem?.button }

    @objc func showUsageMenu() {
        NSApp.mainMenu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            self?.visibleStatusButton?.performClick(nil)
        }
    }

    private func toggleMenuSection(_ key: String) {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        // Resize after the SwiftUI button action has returned to menu tracking.
        DispatchQueue.main.async { [weak self] in self?.rebuildMenu() }
    }

    private func addProviderSectionHeader(title: String, collapsed: Bool, onToggle: @escaping () -> Void) {
        let view = ProviderSectionHeaderView(title: title, isCollapsed: collapsed, onToggle: onToggle)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 290, height: ProviderSectionHeaderView.height)
        let item = NSMenuItem()
        item.view = host
        self.menu.addItem(item)
    }

    private func prepareRecoveryNoticeIfNeeded() {
        guard self.canHandleRecoveryNotices else { return }
        let launchedForRecovery = ProcessInfo.processInfo.arguments.contains(
            StartupIdentityGate.recoveryLaunchArgument)
        let recoveredRunningInstance = StartupIdentityGate.hasPendingRecoveryNotice
        guard launchedForRecovery || recoveredRunningInstance else {
            return
        }
        self.hasPendingRecoveryNotice = true
        DispatchQueue.main.async { [weak self] in
            self?.visibleStatusButton?.performClick(nil)
        }
    }

    private func registerRecoveryNoticeObserver() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(self.handleRecoveryNotice),
            name: StartupIdentityGate.recoveryNoticeName,
            object: nil)
    }

    @objc private func handleRecoveryNotice(_ notification: Notification) {
        guard self.canHandleRecoveryNotices, self.store != nil, self.usageProvider != nil else { return }
        self.hasPendingRecoveryNotice = true
        if self.isMenuOpen {
            self.rebuildMenu()
        } else {
            self.visibleStatusButton?.performClick(nil)
        }
    }

    private func scheduleRecoveryTermination() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350)) {
            AppLogger.info("Recovery process terminating after installed-app handoff")
            NSApp.terminate(nil)
        }
    }

    private func presentRecoveryFailure() {
        let alert = NSAlert()
        alert.messageText = "Codex Multi Switcher needs the installed app"
        alert.informativeText =
            "Install and open the signed Codex Multi Switcher from /Applications, then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func addProfileCard(for health: ProfileHealth) {
        let duplicateLine = self.duplicateSummary(for: health.profile.id)
        let cardView = ProfileCardView(
            profile: health.profile,
            status: health.status,
            isActive: health.isActive,
            duplicateLine: duplicateLine,
            onSwitch: { [weak self] in self?.switchToProfile(health.profile.id) })

        let hostView = NSHostingView(rootView: cardView)
        hostView.frame = NSRect(
            x: 0,
            y: 0,
            width: 290,
            height: self.cardHeight(for: health.status, hasDuplicate: duplicateLine != nil))

        let menuItem = NSMenuItem()
        menuItem.view = hostView
        self.menu.addItem(menuItem)
    }

    private func addUsageHeader() {
        // The header reports the displayed active account's observation. Other
        // accounts can use a slower cadence, so their errors are counted separately.
        let tracked = self.store.config.profiles.filter { profile in
            switch self.store.statuses[profile.id] ?? .notSetUp {
            case .notSetUp: return false
            default: return true
            }
        }
        let failing = tracked.filter { self.store.refreshDiagnostics[$0.id]?.lastError != nil }
        let activeSnapshot = self.store.liveProfileId.flatMap { self.store.statuses[$0]?.snapshot }
        let weeklyOnly = activeSnapshot.map { !$0.hasPrimaryWindow && $0.hasSecondaryWindow && $0.secondaryWindowDurationMins == 10080 } ?? false
        let header = UsageHeaderView(
            isRefreshing: self.usageProvider.isRefreshing,
            updatedAt: activeSnapshot?.fetchedAt,
            failingProfiles: failing.count,
            trackedProfiles: tracked.count,
            showsPrimaryControl: !weeklyOnly,
            updateSubject: "Active account",
            showsTitle: false)
        let hostView = NSHostingView(rootView: header)
        let height = (header.showsFailure ? UsageHeaderView.failureHeight : UsageHeaderView.baseHeight) - 16
        hostView.frame = NSRect(x: 0, y: 0, width: 290, height: height)

        let menuItem = NSMenuItem()
        menuItem.view = hostView
        self.menu.addItem(menuItem)
    }

    private func addProfileDivider() {
        let divider = Color(nsColor: .separatorColor)
            .frame(height: 1)
            .padding(.horizontal, 14)
        let hostView = NSHostingView(rootView: divider)
        hostView.frame = NSRect(x: 0, y: 0, width: 290, height: 5)

        let menuItem = NSMenuItem()
        menuItem.view = hostView
        self.menu.addItem(menuItem)
    }

    private func addRecommendationItem(for health: ProfileHealth) {
        let score = health.score ?? 0
        let title = "⚡ Switch to \"\(health.profile.label)\" — \(score)% used"
        let item = NSMenuItem(title: title, action: #selector(self.switchToRecommendedProfile(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = health.profile.id
        item.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)
        item.image?.size = NSSize(width: 13, height: 13)
        self.menu.addItem(item)
    }

    private func cardHeight(for status: ProfileStatus, hasDuplicate: Bool) -> CGFloat {
        var height: CGFloat
        switch status {
        case .available(let snap):
            height = snap.hasPrimaryWindow && snap.hasSecondaryWindow ? 54 : 42
        case .stale(let snap) where snap != nil:
            height = snap!.hasPrimaryWindow && snap!.hasSecondaryWindow ? 54 : 42
        case .reloginNeeded(let snap) where snap != nil:
            height = (snap!.hasPrimaryWindow && snap!.hasSecondaryWindow ? 54 : 42) + 15
        default:
            height = 36
        }

        if hasDuplicate { height += 14 }
        height += BankedResetSummaryView.extraHeight(for: status.snapshot)
        return height
    }

    private func duplicateSummary(for profileId: String) -> String? {
        let duplicates = self.store.duplicateProfileIDs(for: profileId)
        guard !duplicates.isEmpty else { return nil }
        let names = duplicates.map { duplicateId in
            self.store.config.profiles.first(where: { $0.id == duplicateId })?.label ?? "Profile \(duplicateId)"
        }
        if names.count == 1, let name = names.first {
            return "Same account as \(name)"
        }
        return "Same account as \(names.joined(separator: ", "))"
    }

    // MARK: - Profile Sync

    private func syncActiveProfile(force: Bool = false) {
        // Reads the live auth file as part of background polling; a hidden
        // provider stays untouched. Re-enabling forces a sync.
        guard ProviderVisibility.isVisible(.codex) else { return }
        guard !self.store.isAuthMutationInProgress() else { return }

        if !force {
            let mtime = self.store.liveAuthModificationDate()
            if mtime == self.lastLiveAuthMtime { return }
            self.lastLiveAuthMtime = mtime
        } else {
            self.lastLiveAuthMtime = nil
        }

        let matches = self.store.matchingProfilesForLiveAuth()
        if matches.count == 1, let match = matches.first {
            self.store.setLiveProfileId(match)
            self.liveAuthWarning = nil
            if self.store.config.activeProfile != match {
                self.store.setActiveProfile(match)
            }
            return
        }

        if matches.count > 1 {
            let preferred = self.store.liveProfileId ?? self.store.config.activeProfile
            if !preferred.isEmpty, matches.contains(preferred) {
                self.store.setLiveProfileId(preferred)
                self.liveAuthWarning = nil
            } else {
                self.store.setLiveProfileId(nil)
                self.liveAuthWarning = .ambiguous
                AppLogger.warning("Live auth matched multiple saved profiles",
                                  metadata: ["matches": matches.joined(separator: ",")])
            }
            return
        }

        self.store.setLiveProfileId(nil)
        let allNotSetUp = self.store.statuses.values.allSatisfy {
            switch $0 {
            case .notSetUp: return true
            default: return false
            }
        }
        self.liveAuthWarning = self.store.liveAuthExists() && !allNotSetUp ? .unmanaged : nil
        if self.liveAuthWarning == .unmanaged {
            AppLogger.warning("Live auth does not match any saved profile")
        }
    }

    // MARK: - Actions

    @objc private func switchToRecommendedProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        self.switchToProfile(id)
    }

    private func switchToProfile(_ id: String) {
        guard !self.resetScheduler.isRunning else {
            self.presentBridgeError(title: "Reset in progress", message: "Wait for the reset request to finish before switching profiles.")
            return
        }
        guard !AppInfo.isPreview else {
            self.presentBridgeError(
                title: "Preview mode",
                message: "You can add accounts and view their usage here. Use the original switcher to change the account in your running Codex app.")
            return
        }
        self.menu.cancelTracking()
        AppLogger.info("Profile selected", metadata: ["profile": id])

        let isActive = id == self.store.liveProfileId
        let status = self.store.statuses[id]

        func startLogin() {
            self.startLogin(for: id, presentFailureAlert: true) { _ in
            }
        }

        switch status {
        case .notSetUp:
            startLogin()
            return
        case .reloginNeeded:
            if !self.store.authCanBeActivated(for: id) {
                AppLogger.warning("Profile requires login and has no saved auth; starting login",
                                  metadata: ["profile": id])
                startLogin()
                return
            }
        default:
            if isActive { return }
            if !self.store.authCanBeActivated(for: id) {
                AppLogger.warning("Profile has cached usage but no saved auth; starting login",
                                  metadata: ["profile": id])
                startLogin()
                return
            }
        }

        let profileLabel = self.store.config.profiles.first { $0.id == id }?.label ?? "Profile \(id)"
        let alert = NSAlert()
        alert.messageText = "Switch to \(profileLabel)?"
        alert.informativeText = "This will quit the current Codex instance and relaunch with the selected profile."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Switch")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let storeRef = self.store!
        let workspacePath = self.store.relaunchWorkspacePath()
        storeRef.beginAuthMutation()
        Task { @MainActor [weak self] in
            let result = await CodexBridge.switchToProfile(id, workspacePath: workspacePath) {
                try storeRef.prepareProfileSwitch(
                    to: id,
                    isCodexDesktopRunning: CodexBridge.isCodexDesktopRunning)
            }
            storeRef.endAuthMutation()
            guard let self else { return }
            switch result {
            case .success:
                AppLogger.info("Profile switch succeeded", metadata: ["profile": id])
                self.store.setActiveProfile(id)
                self.store.setLiveProfileId(id)
                self.liveAuthWarning = nil
                self.requestRefresh(force: true)
                self.updateIcon()
                self.rebuildMenu()
            case .failure(let error):
                self.syncActiveProfile(force: true)
                self.updateIcon()
                switch error {
                case .switchCommittedButLaunchFailed:
                    self.presentBridgeError(title: "Profile switched", message: error.localizedDescription)
                default:
                    self.presentBridgeError(title: "Switch failed", message: error.localizedDescription)
                }
            }
        }
    }

    @objc private func refreshAll() {
        // The global Refresh is explicitly covered by the visibility rule: a
        // hidden provider is not polled even when the user clicks Refresh.
        self.externalStore.refresh(force: true, respectingVisibility: true)
        self.claudeStore.refresh(force: true, respectingVisibility: true)
        self.syncActiveProfile(force: true)
        self.requestRefresh(force: true)
    }

    private func requestRefresh(force: Bool = false, activeOnly: Bool = false) {
        // Usage queries read credentials and hit the network, so a hidden Codex
        // provider never starts one. Re-enabling the provider forces a refresh.
        guard ProviderVisibility.isVisible(.codex) else {
            self.refreshMenuItem?.setEnabled(true)
            return
        }
        if self.resetScheduler?.isRunning == true || self.isRenewing || self.store.isAuthMutationInProgress() {
            if force { self.hasPendingForcedRefresh = true }
            if activeOnly { self.hasPendingActiveRefresh = true }
            return
        }
        if self.usageProvider.isRefreshing {
            if force {
                self.hasPendingForcedRefresh = true
            }
            if activeOnly { self.hasPendingActiveRefresh = true }
            self.refreshMenuItem?.setEnabled(false)
            return
        }
        self.refreshMenuItem?.setEnabled(false)
        if activeOnly {
            self.usageProvider.refreshActive(force: force)
        } else {
            self.usageProvider.refreshAll(force: force)
            if self.usageProvider.isRefreshing {
                self.hasPendingActiveRefresh = false
                self.hasPendingForcedRefresh = false
            } else if self.hasPendingActiveRefresh {
                self.hasPendingActiveRefresh = false
                self.usageProvider.refreshActive()
            }
        }
        self.refreshMenuItem?.setEnabled(!self.usageProvider.isRefreshing)
        if self.isMenuOpen {
            self.rebuildMenu()
        }
    }

    @objc private func openSettings() { self.showSettings(tab: 0) }

    private func openClaudeSettings() { self.showSettings(tab: 3) }

    private func showSettings(tab: Int) {
        self.menu.cancelTracking()
        SettingsWindow.show(
            store: self.store,
            resetScheduler: self.resetScheduler,
            claudeStore: self.claudeStore,
            externalStore: self.externalStore,
            initialTab: tab,
            refreshPreferences: self.refreshPreferences,
            actions: SettingsActions(
                reauthenticateProfile: { [weak self] (id: String, completion: @escaping (Result<Void, SettingsActionError>) -> Void) in
                    self?.startLogin(for: id, presentFailureAlert: false) { result in
                        completion(result.mapError { SettingsActionError(message: $0.localizedDescription) })
                    }
                },
                cancelLogin: { id in
                    CodexBridge.cancelLogin(profileId: id)
                },
                clearSavedAuth: { [weak self] (id: String) in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    return self.clearSavedAuth(for: id)
                },
                refreshScheduleChanged: { [weak self] in
                    self?.startPeriodicRefreshTimer()
                },
                reviewLegacyKeychainMigration: { [weak self] in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        return .success(try self.store.reviewLegacyKeychainMigration())
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                },
                confirmLegacyKeychainMigration: { [weak self] preview, approvedCount in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        try self.store.confirmLegacyKeychainMigration(preview, approvedCount: approvedCount)
                        return .success(())
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                },
                completePendingKeychainMigration: { [weak self] preview, approvedCount in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        try self.store.completePendingKeychainMigration(preview, approvedCount: approvedCount)
                        return .success(())
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                },
                cancelLegacyKeychainMigrationReview: { [weak self] preview in
                    self?.store.cancelLegacyKeychainMigrationReview(preview)
                },
                reviewLegacyProfileImport: { [weak self] in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        return .success(try self.store.reviewLegacyProfileImport(
                            sourceHome: (AppInfo.isPreview || AppInfo.isLocalBuild)
                                ? FileManager.default.homeDirectoryForCurrentUser : nil,
                            includeCredentials: !AppInfo.isPreview && !AppInfo.isLocalBuild))
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                },
                importLegacyProfiles: { [weak self] preview in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        return .success(try self.store.importLegacyProfiles(preview))
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                },
                cancelLegacyProfileImport: { [weak self] in
                    self?.store.cancelLegacyProfileImportReview()
                },
                undoLatestLegacyProfileImport: { [weak self] in
                    guard let self else {
                        return .failure(SettingsActionError(message: "Settings window is unavailable."))
                    }
                    do {
                        return .success(try self.store.undoLatestLegacyProfileImport())
                    } catch {
                        return .failure(SettingsActionError(message: error.localizedDescription))
                    }
                }))
    }

    private func presentBridgeError(title: String, message: String?) {
        AppLogger.error(title, metadata: ["message": message ?? "Unknown error"])
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message ?? "Unknown error"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func startLogin(
        for profileId: String,
        presentFailureAlert: Bool,
        completion: ((Result<Void, CodexBridgeError>) -> Void)? = nil
    ) {
        guard !self.resetScheduler.isRunning else {
            let error = CodexBridgeError.stateUpdateFailed("Wait for the reset request to finish before signing in.")
            completion?(.failure(error))
            return
        }
        let store = self.store!
        store.beginAuthMutation()
        store.startLogin(for: profileId, launch: CodexBridge.startLogin) { [weak self] result, start in
            guard let self else {
                store.endAuthMutation()
                return
            }

            let finalResult: Result<Void, CodexBridgeError>

            switch result {
            case .success:
                AppLogger.info("Login succeeded", metadata: ["profile": profileId])
                // An in-flight refresh may still hold the old quota or a stale fallback.
                self.usageProvider.cancelRefreshes()
                store.clearRenewalState(for: profileId)
                store.discardUsageIfAccountChanged(for: profileId, previousFingerprint: start.fingerprint)
                var liveUpdateFailure: CodexBridgeError?
                do {
                    if try store.syncSavedAuthAfterLogin(start) == false {
                        AppLogger.info("Live auth does not match the sign-in's starting profile or bytes",
                                       metadata: ["profile": profileId])
                    }
                } catch {
                    AppLogger.error("Failed to update live auth after login",
                                    metadata: ["profile": profileId, "error": error.localizedDescription])
                    liveUpdateFailure = .stateUpdateFailed(
                        "Login succeeded but the active profile could not update live auth: \(error.localizedDescription)")
                }
                store.endAuthMutation()
                self.syncActiveProfile(force: true)
                self.requestRefresh(force: true)
                self.updateIcon()
                if let failure = liveUpdateFailure {
                    if presentFailureAlert {
                        self.presentBridgeError(title: "Login failed", message: failure.localizedDescription)
                    }
                    finalResult = .failure(failure)
                } else {
                    finalResult = .success(())
                }
            case .failure(let error):
                store.endAuthMutation()
                if self.hasPendingForcedRefresh, !store.isAuthMutationInProgress() {
                    self.syncActiveProfile(force: true)
                    self.requestRefresh(force: true)
                }
                if presentFailureAlert && !error.isUserCancelled {
                    self.presentBridgeError(title: "Login failed", message: error.localizedDescription)
                }
                finalResult = .failure(error)
            }

            completion?(finalResult)
        }
    }

    private func clearSavedAuth(for profileId: String) -> Result<Void, SettingsActionError> {
        guard !self.resetScheduler.isRunning else {
            return .failure(SettingsActionError(message: "Wait for the reset request to finish before changing saved sign-ins."))
        }
        do {
            self.hasPendingForcedRefresh = false
            self.usageProvider.cancelRefreshes()
            try self.store.clearSavedAuth(for: profileId)
            self.syncActiveProfile(force: true)
            self.requestRefresh(force: true)
            self.updateIcon()
            return .success(())
        } catch {
            return .failure(SettingsActionError(message: error.localizedDescription))
        }
    }
}

// MARK: - Settings Window
