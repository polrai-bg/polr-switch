import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct InlineNotice: Equatable, Identifiable {
    enum Tone: Equatable {
        case warning
        case info
        case danger
    }
    let id = UUID()
    let message: String
    let tone: Tone
    let dedupeKey: String

    init(message: String, tone: Tone, dedupeKey: String? = nil) {
        self.message = message
        self.tone = tone
        self.dedupeKey = dedupeKey ?? "inline-\(message)"
    }
}

// MARK: - Window Coordinator

@MainActor
final class WindowCoordinator {
    static let shared = WindowCoordinator()
    private var openProfilesWindowHandler: (() -> Void)?

    func registerOpenProfilesWindow(_ handler: @escaping () -> Void) {
        openProfilesWindowHandler = handler
    }

    private func regularWindows() -> [NSWindow] {
        NSApp.windows.filter { window in
            let name = String(describing: type(of: window))
            return !name.contains("StatusBar") && window.canBecomeMain
        }
    }

    var hasVisibleProfilesWindow: Bool {
        regularWindows().contains(where: { $0.isVisible })
    }

    func showProfilesWindow() {
        if let existing = regularWindows().first(where: { $0.isVisible || $0.isMiniaturized }) {
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        if let openProfilesWindowHandler {
            openProfilesWindowHandler()
        } else {
            ProfilesModel.shared.requestToggleWindow = true
        }
        NSApp.activate()
    }

    func toggleProfilesWindow() {
        if NSApp.isActive, let visible = regularWindows().first(where: { $0.isVisible && $0.isKeyWindow }) {
            visible.orderOut(nil)
        } else {
            showProfilesWindow()
        }
    }

    func presentFallbackAlert(for presented: PresentedError, model: ProfilesModel) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = presented.title
        alert.informativeText = presented.summary
        let hasRestore = presented.recoveryActions.contains(.restoreBackup) && model.hasValidBackup
        let hasRetry = presented.recoveryActions.contains(.retry) && model.errorRetryAction != nil
        if hasRetry {
            alert.addButton(withTitle: AppCopy.retry)
        }
        if hasRestore {
            alert.addButton(withTitle: AppCopy.restoreBackup)
        }
        alert.addButton(withTitle: "Copy Details")
        alert.addButton(withTitle: "OK")

        let response = alert.runModal()
        var buttonIndex = 0
        if hasRetry {
            if response == NSApplication.ModalResponse(rawValue: 1000 + buttonIndex) {
                model.runErrorRetry()
                return
            }
            buttonIndex += 1
        }
        if hasRestore {
            if response == NSApplication.ModalResponse(rawValue: 1000 + buttonIndex) {
                model.restoreLatestBackup()
                return
            }
            buttonIndex += 1
        }
        if response == NSApplication.ModalResponse(rawValue: 1000 + buttonIndex) {
            model.copyErrorDetails(presented)
        }
    }
}

// MARK: - Profiles Model

@MainActor
final class ProfilesModel: ObservableObject {
    static let shared = ProfilesModel()
    let store = ProfileStore.standard
    private let loginItemManager = LoginItemManager()
    private let hotKeyManager = GlobalHotKeyManager()
    private let usageTracker = LocalUsageTracker()
    let notificationRouter = NotificationClickRouter()

    private static let globalHotKeysKey = "GlobalHotKeysEnabled"
    private static let persistentRelayKey = "PersistentRelayEnabled"
    private static let quitProfilesWithAppKey = "QuitProfilesWithApp"
    private static let showActiveProfileInMenuBarKey = "ShowActiveProfileInMenuBar"
    private static let notificationRoutingKey = "NotificationRoutingEnabled"

    @Published var profiles: [Profile] = []
    @Published var selected: UUID?
    @Published var running: Set<UUID> = []
    @Published var profileByPID: [pid_t: UUID] = [:]
    @Published var activeProfileID: UUID?
    @Published var opening: Set<UUID> = []
    @Published var quitting: Set<UUID> = []
    @Published var exporting: Set<UUID> = []
    @Published var updating: Set<UUID> = []
    @Published var relaunching: Set<UUID> = []
    @Published var pendingRelaunch: Set<UUID> = []
    @Published var staleProfiles: Set<UUID> = []
    @Published var cloneVersions: [UUID: String] = [:]
    @Published var updatingAllStale = false
    @Published var installingAppUpdate = false

    @Published var presentedError: PresentedError?
    @Published var lastErrorSummary: String?
    @Published var startupError: String?
    @Published var statusError: String?
    @Published var inlineNotice: InlineNotice?
    @Published var toastMessage: String?

    @Published var available = false
    @Published var isCorruptRegistry = false
    @Published var hasValidBackup = false
    @Published var claudeInstalled = ClaudeLauncher.isInstalled
    @Published var customClaudePath: String?
    @Published var version = ClaudeLauncher.version

    @Published var showArchived = false {
        didSet { ensureValidSelection() }
    }
    @Published var searchText = ""
    @Published var filterRunningOnly = false
    @Published var outdatedLaunchers: [(profile: Profile, url: URL)] = []
    @Published var updatingLaunchers = false

    @Published var launchAtLogin = false
    @Published var launchAtLoginRequiresApproval = false
    @Published var globalHotKeysEnabled = UserDefaults.standard.object(forKey: ProfilesModel.globalHotKeysKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(globalHotKeysEnabled, forKey: ProfilesModel.globalHotKeysKey)
            reconfigureHotKeys()
        }
    }
    @Published var quitProfilesWithApp = UserDefaults.standard.bool(forKey: ProfilesModel.quitProfilesWithAppKey) {
        didSet { UserDefaults.standard.set(quitProfilesWithApp, forKey: ProfilesModel.quitProfilesWithAppKey) }
    }
    @Published var showActiveProfileInMenuBar = UserDefaults.standard.object(forKey: ProfilesModel.showActiveProfileInMenuBarKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showActiveProfileInMenuBar, forKey: ProfilesModel.showActiveProfileInMenuBarKey) }
    }
    @Published var notificationRoutingEnabled = UserDefaults.standard.object(forKey: ProfilesModel.notificationRoutingKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(notificationRoutingEnabled, forKey: ProfilesModel.notificationRoutingKey)
            notificationRouter.update(enabled: notificationRoutingEnabled, runningProfileCount: running.count)
        }
    }

    // OAuth Sign-In Relay state
    @Published var armedRelayProfileID: UUID?
    @Published var persistentRelayEnabled = UserDefaults.standard.bool(forKey: ProfilesModel.persistentRelayKey)
    @Published var isRelayDefaultHandler = false
    @Published var pendingRelayURL: URL?
    @Published var pendingRelayCandidates: [Profile] = []

    // App Updater state
    @Published var updateMode: UpdateMode = AppUpdater.mode {
        didSet { AppUpdater.mode = updateMode }
    }
    @Published var availableAppRelease: ReleaseInfo?
    @Published var checkingForAppUpdate = false

    // Usage, Disk Sizes, Imports, Health Check
    @Published var usageSummaries: [UUID: ProfileUsageSummary] = [:]
    @Published var profileSizes: [UUID: Int64] = [:]
    @Published var discoveredImportFolders: [ImportableFolder] = []
    @Published var healthReport: HealthReport?
    @Published var runningHealthCheck = false

    // UI Sheet / Command triggers
    @Published var requestNewProfile = false
    @Published var requestEditSelected = false
    @Published var requestToggleWindow = false
    @Published var requestHealthCheck = false
    @Published var requestImportSheet = false
    @Published var requestUninstallSheet = false

    var errorRetryAction: (() -> Void)?

    private var lastDriftRecovery: [UUID: Date] = [:]
    private var driftWarned: Set<UUID> = []
    private var timer: Timer?
    private var usageTimer: Timer?
    private var isRefreshing = false
    private var needsAnotherRefresh = false
    private var didCompleteInitialRefresh = false
    private var didOpenStartupProfiles = false
    private var pendingIncomingURLs: [URL] = []
    private var toastTask: Task<Void, Never>?
    private var relayTimeoutTask: Task<Void, Never>?

    var visibleProfiles: [Profile] {
        profiles.filter { showArchived || !$0.archived }
    }

    var filteredProfiles: [Profile] {
        let base = visibleProfiles
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.filter { profile in
            if filterRunningOnly && !running.contains(profile.id) { return false }
            if !query.isEmpty && !profile.name.localizedCaseInsensitiveContains(query) { return false }
            return true
        }
    }

    var isFiltering: Bool {
        filterRunningOnly || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || showArchived
    }

    var activeProfiles: [Profile] {
        profiles.filter { !$0.archived }
    }

    var selectedProfile: Profile? {
        visibleProfiles.first(where: { $0.id == selected })
    }

    var activeFrontmostProfile: Profile? {
        guard let activeProfileID else { return nil }
        return activeProfiles.first(where: { $0.id == activeProfileID })
    }

    var totalTodayTokens: Int {
        usageSummaries.values.reduce(0) { $0 + $1.today.totalTokens }
    }

    var totalTodayCostUSD: Double {
        usageSummaries.values.reduce(0) { $0 + $1.today.estimatedCostUSD }
    }

    private func ensureValidSelection() {
        if !visibleProfiles.contains(where: { $0.id == selected }) {
            selected = visibleProfiles.first?.id
        }
    }

    private func setRegistryState(available: Bool, startupError: String?, isCorruptRegistry: Bool, checkBackup: Bool) {
        self.available = available
        self.startupError = startupError
        self.isCorruptRegistry = isCorruptRegistry
        if checkBackup {
            let currentStore = store
            Task.detached(priority: .utility) {
                let valid = currentStore.hasValidBackup()
                await MainActor.run {
                    self.hasValidBackup = valid
                }
            }
        }
    }

    private func syncAfterRegistryAvailable(openStartup: Bool, refreshStaleLaunchers: Bool) {
        reconfigureHotKeys()
        findOutdatedLaunchers()
        if available {
            if openStartup && didCompleteInitialRefresh {
                openStartupProfilesOnce()
            }
            if refreshStaleLaunchers {
                refreshStaleLaunchersInBackground()
            }
            refreshUsage()
            refreshProfileSizes()
            scanImportableFolders()
        }
    }

    func start() {
        customClaudePath = ClaudeLauncher.customAppPath(store: store)
        refreshLoginItemStatus()
        attemptStartupLoad()
        reconcilePersistentRelayOnLaunch()
        refresh()
        syncAfterRegistryAvailable(openStartup: false, refreshStaleLaunchers: true)

        if AppUpdater.shouldRunDailyCheck {
            checkForAppUpdates(userInitiated: false)
        }
        guard timer == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == ClaudeLauncher.bundleIdentifier else {
                    return
                }
                Task { @MainActor in self.refresh() }
            }
        }
        _ = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor in
                if app.bundleIdentifier == ClaudeLauncher.bundleIdentifier {
                    if let matched = self.profileByPID[app.processIdentifier] {
                        if self.activeProfileID != matched { self.activeProfileID = matched }
                    } else {
                        self.refresh()
                    }
                } else {
                    if self.activeProfileID != nil { self.activeProfileID = nil }
                }
            }
        }

        let refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in self.refresh() }
        }
        refreshTimer.tolerance = 0.5
        timer = refreshTimer

        let uTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in self.refreshUsage() }
        }
        uTimer.tolerance = 5.0
        usageTimer = uTimer
    }

    private func reconcilePersistentRelayOnLaunch() {
        let shouldBePersistent = persistentRelayEnabled
        Task.detached(priority: .utility) {
            let isDefault = OAuthRelayController.isPOLRSwitchDefaultHandler()
            await MainActor.run {
                self.isRelayDefaultHandler = isDefault
                if shouldBePersistent && !isDefault {
                    self.setPersistentRelay(true)
                }
            }
        }
    }

    private func attemptStartupLoad() {
        do {
            try store.seed()
            try reload()
            setRegistryState(available: true, startupError: nil, isCorruptRegistry: false, checkBackup: false)
        } catch let profileError as ProfileError {
            setRegistryState(available: false, startupError: profileError.localizedDescription, isCorruptRegistry: profileError.isCorruptRegistry, checkBackup: true)
        } catch {
            setRegistryState(available: false, startupError: error.localizedDescription, isCorruptRegistry: false, checkBackup: true)
        }
    }

    private func findOutdatedLaunchers() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let active = profiles.filter { !$0.archived }
        Task.detached(priority: .utility) {
            let found = active.flatMap { profile in
                LauncherBundle.outdated(for: profile, identifier: identifier).map { (profile, $0) }
            }
            await MainActor.run {
                self.outdatedLaunchers = found
            }
        }
    }

    func updateLaunchers() {
        guard !updatingLaunchers else { return }
        let items = outdatedLaunchers
        guard !items.isEmpty else { return }
        updatingLaunchers = true
        let currentStore = store
        Task {
            defer {
                updatingLaunchers = false
                findOutdatedLaunchers()
            }
            var failures: [String] = []
            var updatedCount = 0
            let cap = 3
            await withTaskGroup(of: String?.self) { group in
                var idx = 0
                func enqueue() {
                    guard idx < items.count else { return }
                    let item = items[idx]
                    idx += 1
                    group.addTask {
                        do {
                            try await LauncherBundle.export(item.profile, to: item.url, store: currentStore)
                            return nil
                        } catch {
                            return "\(item.profile.name): \(error.localizedDescription)"
                        }
                    }
                }
                for _ in 0..<min(cap, items.count) { enqueue() }
                for await failure in group {
                    if let failure { failures.append(failure) } else { updatedCount += 1 }
                    enqueue()
                }
            }
            if failures.isEmpty {
                showToast("Updated \(updatedCount) launcher\(updatedCount == 1 ? "" : "s").")
            } else {
                inlineNotice = InlineNotice(message: failures.joined(separator: " "), tone: .warning, dedupeKey: "launcher-update-fail")
            }
        }
    }

    func retryStartup() {
        attemptStartupLoad()
        refresh()
        syncAfterRegistryAvailable(openStartup: true, refreshStaleLaunchers: true)
        if available {
            showToast("Profiles loaded.")
        }
    }

    func restoreLatestBackup() {
        do {
            _ = try store.restoreLatestBackup()
            try reload()
            setRegistryState(available: true, startupError: nil, isCorruptRegistry: false, checkBackup: true)
            refresh()
            syncAfterRegistryAvailable(openStartup: false, refreshStaleLaunchers: true)
            showToast("Restored profiles from latest backup.")
        } catch {
            presentError(error, title: "Could not restore backup")
        }
    }

    func reload() throws {
        profiles = try store.load()
        ensureValidSelection()
        reconfigureHotKeys()
    }

    func refresh() {
        if isRefreshing {
            needsAnotherRefresh = true
            return
        }
        isRefreshing = true
        let currentProfiles = profiles
        let currentStore = store
        let excluded = opening.union(quitting).union(updating).union(relaunching)

        Task.detached(priority: .utility) {
            let snap = ClaudeLauncher.snapshot(profiles: currentProfiles, store: currentStore)
            ClaudeLauncher.protectCopies(profiles: currentProfiles, store: currentStore, except: excluded)
            let relayStatus = OAuthRelayController.isPOLRSwitchDefaultHandler()
            await MainActor.run {
                self.applyRefreshSnapshot(snap, relayStatus: relayStatus)
                self.isRefreshing = false
                if self.needsAnotherRefresh {
                    self.needsAnotherRefresh = false
                    self.refresh()
                }
            }
        }
    }

    private func applyRefreshSnapshot(_ snap: RefreshSnapshot, relayStatus: Bool) {
        if version != snap.installedVersion { version = snap.installedVersion }
        if claudeInstalled != snap.claudeInstalled { claudeInstalled = snap.claudeInstalled }
        if running != snap.running { running = snap.running }
        if profileByPID != snap.profileByPID { profileByPID = snap.profileByPID }
        if activeProfileID != snap.activeProfileID { activeProfileID = snap.activeProfileID }
        if statusError != snap.statusError { statusError = snap.statusError }
        if cloneVersions != snap.cloneVersions { cloneVersions = snap.cloneVersions }
        if staleProfiles != snap.staleProfiles { staleProfiles = snap.staleProfiles }
        if isRelayDefaultHandler != relayStatus { isRelayDefaultHandler = relayStatus }

        let stoppedRelaunch = pendingRelaunch.subtracting(snap.running)
        if !stoppedRelaunch.isEmpty {
            pendingRelaunch.subtract(stoppedRelaunch)
        }

        notificationRouter.update(enabled: notificationRoutingEnabled, runningProfileCount: snap.running.count)

        if !didCompleteInitialRefresh {
            didCompleteInitialRefresh = true
            if available {
                openStartupProfilesOnce()
            }
            if !pendingIncomingURLs.isEmpty {
                let queued = pendingIncomingURLs
                pendingIncomingURLs = []
                for url in queued {
                    handleIncomingURL(url)
                }
            }
        }

        if !snap.drifted.isEmpty {
            recoverDrifted(driftedIDs: snap.drifted)
        }
    }

    private func recoverDrifted(driftedIDs: Set<UUID>) {
        let now = Date()
        for profile in profiles where driftedIDs.contains(profile.id) && !profile.isMain && !profile.archived && canOpen(profile) {
            if let previous = lastDriftRecovery[profile.id], now.timeIntervalSince(previous) < 45 {
                if !driftWarned.contains(profile.id) {
                    driftWarned.insert(profile.id)
                    inlineNotice = InlineNotice(
                        message: "\(profile.name) restarted without its account and did it again. Quit that Claude window, then open the profile from the manager.",
                        tone: .warning,
                        dedupeKey: "drift-\(profile.id.uuidString)"
                    )
                }
                continue
            }
            driftWarned.remove(profile.id)
            lastDriftRecovery[profile.id] = now
            open(profile, isBackgroundRecovery: true)
        }
    }

    private func openStartupProfilesOnce() {
        guard !didOpenStartupProfiles, claudeInstalled else { return }
        didOpenStartupProfiles = true
        for profile in activeProfiles where profile.shouldOpenAtStartup && !running.contains(profile.id) {
            open(profile)
        }
    }

    private func refreshStaleLaunchersInBackground() {
        guard let info = Bundle.main.infoDictionary,
              let metadata = try? AppMetadata(info: info),
              let execURL = Bundle.main.executableURL else { return }
        let trackedProfiles = profiles.filter { !$0.trackedLauncherPaths.isEmpty }
        guard !trackedProfiles.isEmpty else { return }
        let currentStore = store

        Task.detached(priority: .utility) {
            var missingUpdates: [UUID: [String]] = [:]
            for profile in trackedProfiles {
                let hasStale = profile.trackedLauncherPaths.contains { path in
                    LauncherBundle.isStale(at: URL(fileURLWithPath: path), comparedTo: metadata)
                }
                guard hasStale else { continue }
                let report = await LauncherBundle.refreshAll(for: profile, store: currentStore, executableURL: execURL, info: info)
                if !report.missing.isEmpty {
                    let missingSet = Set(report.missing)
                    missingUpdates[profile.id] = profile.trackedLauncherPaths.filter { !missingSet.contains($0) }
                }
            }
            if !missingUpdates.isEmpty {
                try? currentStore.setLauncherPathsBatch(missingUpdates)
                await MainActor.run {
                    try? self.reload()
                }
            }
        }
    }

    // MARK: - Profile Actions

    func canOpen(_ profile: Profile) -> Bool {
        available && claudeInstalled && !profile.archived
            && !opening.contains(profile.id)
            && !quitting.contains(profile.id)
            && !updating.contains(profile.id)
            && !relaunching.contains(profile.id)
    }

    func canQuit(_ profile: Profile) -> Bool {
        !profile.archived && running.contains(profile.id)
            && !opening.contains(profile.id)
            && !quitting.contains(profile.id)
            && !updating.contains(profile.id)
            && !relaunching.contains(profile.id)
    }

    func open(_ profile: Profile, isBackgroundRecovery: Bool = false) {
        guard canOpen(profile) else { return }
        opening.insert(profile.id)
        let id = profile.id
        Task {
            defer { opening.remove(id); refresh() }
            do {
                _ = try await ClaudeLauncher.open(id, store: store)
            } catch {
                if isBackgroundRecovery {
                    inlineNotice = InlineNotice(message: error.localizedDescription, tone: .warning, dedupeKey: "open-bg-\(id.uuidString)")
                } else {
                    presentError(error, title: "Could not open \(profile.name)") { [weak self] in
                        self?.open(profile)
                    }
                }
            }
        }
    }

    func quit(_ profile: Profile) {
        guard canQuit(profile) else { return }
        quitting.insert(profile.id)
        let id = profile.id
        Task {
            defer { quitting.remove(id); refresh() }
            do {
                try await ClaudeLauncher.quit(id, store: store)
            } catch {
                presentError(error, title: "Could not quit \(profile.name)") { [weak self] in
                    self?.quit(profile)
                }
            }
        }
    }

    func openAll() {
        let targets = activeProfiles.filter { !running.contains($0.id) && canOpen($0) }
        guard !targets.isEmpty else { return }
        for profile in targets {
            open(profile)
        }
    }

    func quitAll() {
        let targets = activeProfiles.filter { canQuit($0) }
        guard !targets.isEmpty else { return }
        for profile in targets {
            quit(profile)
        }
    }

    func relaunch(_ profile: Profile) {
        guard !profile.isMain, !relaunching.contains(profile.id), canQuit(profile) else { return }
        relaunching.insert(profile.id)
        quitting.insert(profile.id)
        let id = profile.id
        Task {
            defer {
                relaunching.remove(id)
                quitting.remove(id)
                opening.remove(id)
                refresh()
            }
            do {
                try await ClaudeLauncher.quit(id, store: store)
                quitting.remove(id)
                opening.insert(id)
                _ = try await ClaudeLauncher.open(id, store: store)
                pendingRelaunch.remove(id)
                showToast("Relaunched \(profile.name) with updated icon.")
            } catch {
                presentError(error, title: "Could not relaunch \(profile.name)")
            }
        }
    }

    func relaunchAndUpdate(_ profile: Profile) {
        guard !profile.isMain, !updating.contains(profile.id), !relaunching.contains(profile.id), claudeInstalled else { return }
        updating.insert(profile.id)
        let id = profile.id
        let wasRunning = running.contains(id)
        Task {
            defer { updating.remove(id); refresh() }
            do {
                _ = try await ClaudeLauncher.relaunchAndUpdate(id, store: store, reopen: wasRunning)
                pendingRelaunch.remove(id)
                showToast("Updated \(profile.name) to Claude \(version).")
            } catch {
                presentError(error, title: "Could not update \(profile.name)") { [weak self] in
                    self?.relaunchAndUpdate(profile)
                }
            }
        }
    }

    func updateAllStale() {
        guard !updatingAllStale else { return }
        let targets = activeProfiles.filter { staleProfiles.contains($0.id) && !$0.isMain && !updating.contains($0.id) }
        guard !targets.isEmpty else { return }
        updatingAllStale = true
        let runningSnapshot = running
        let currentStore = store

        for profile in targets { updating.insert(profile.id) }

        Task {
            defer {
                for profile in targets { updating.remove(profile.id) }
                updatingAllStale = false
                refresh()
            }
            var failures: [String] = []
            var updatedCount = 0
            let cap = 3
            await withTaskGroup(of: (UUID, String?).self) { group in
                var idx = 0
                func enqueue() {
                    guard idx < targets.count else { return }
                    let profile = targets[idx]
                    let reopen = runningSnapshot.contains(profile.id)
                    idx += 1
                    group.addTask {
                        do {
                            _ = try await ClaudeLauncher.relaunchAndUpdate(profile.id, store: currentStore, reopen: reopen)
                            return (profile.id, nil)
                        } catch {
                            return (profile.id, "\(profile.name): \(error.localizedDescription)")
                        }
                    }
                }
                for _ in 0..<min(cap, targets.count) { enqueue() }
                for await (id, failure) in group {
                    if let failure {
                        failures.append(failure)
                    } else {
                        pendingRelaunch.remove(id)
                        updatedCount += 1
                    }
                    enqueue()
                }
            }
            if failures.isEmpty {
                showToast("Updated \(updatedCount) profile\(updatedCount == 1 ? "" : "s") to Claude \(version).")
            } else {
                inlineNotice = InlineNotice(message: failures.joined(separator: " "), tone: .warning, dedupeKey: "update-all-fail")
            }
        }
    }

    func save(
        _ profile: Profile?,
        name: String,
        color: ProfileColor,
        icon: ProfileIconUpdate,
        openAtStartup: Bool? = nil,
        shortcut: ProfileShortcut?? = nil,
        claudeCodeIsolation: ClaudeCodeIsolation? = nil
    ) -> Profile? {
        do {
            let previousVisualChanged: Bool = {
                guard let profile, !profile.isMain else { return false }
                let nextText = icon.text
                let nextPos: IconTextPosition? = icon.position == .center ? nil : icon.position
                let imageChanged: Bool
                switch icon.image {
                case .keep: imageChanged = false
                case .set, .remove: imageChanged = true
                }
                return profile.name != name.trimmingCharacters(in: .whitespacesAndNewlines)
                    || profile.color != color
                    || profile.iconText != nextText
                    || profile.iconTextPosition != nextPos
                    || imageChanged
            }()
            let id = try store.save(
                id: profile?.id,
                name: name,
                color: color,
                icon: icon,
                openAtStartup: openAtStartup,
                shortcut: shortcut,
                claudeCodeIsolation: claudeCodeIsolation
            )
            selected = id
            try reload()
            guard let saved = profiles.first(where: { $0.id == id }) else { return nil }
            if previousVisualChanged && running.contains(id) {
                pendingRelaunch.insert(id)
            }
            if profile != nil && !saved.trackedLauncherPaths.isEmpty {
                let currentStore = store
                Task {
                    let report = await LauncherBundle.refreshAll(for: saved, store: currentStore)
                    if !report.missing.isEmpty {
                        let missingSet = Set(report.missing)
                        let remaining = saved.trackedLauncherPaths.filter { !missingSet.contains($0) }
                        try? currentStore.setLauncherPathsBatch([saved.id: remaining])
                        try? reload()
                    }
                    if !report.failed.isEmpty {
                        let first = report.failed[0].reason
                        inlineNotice = InlineNotice(message: "Could not refresh exported launcher: \(first)", tone: .warning, dedupeKey: "launcher-refresh-fail")
                    } else if !report.refreshed.isEmpty {
                        showToast("Updated \(report.refreshed.count) exported launcher\(report.refreshed.count == 1 ? "" : "s").")
                    }
                }
            }
            refreshProfileSizes()
            return saved
        } catch {
            presentError(error, title: "Could not save profile")
            return nil
        }
    }

    func reorderProfiles(fromOffsets source: IndexSet, toOffset destination: Int) {
        var active = activeProfiles
        active.move(fromOffsets: source, toOffset: destination)
        do {
            try store.reorder(active.map(\.id))
            try reload()
        } catch {
            presentError(error, title: "Could not reorder profiles")
        }
    }

    func moveProfile(_ profile: Profile, direction: Int) {
        var active = activeProfiles
        guard let idx = active.firstIndex(where: { $0.id == profile.id }) else { return }
        let target = idx + direction
        guard target >= 0 && target < active.count else { return }
        active.swapAt(idx, target)
        do {
            try store.reorder(active.map(\.id))
            try reload()
            announce("Moved \(profile.name) to position \(target + 1).")
        } catch {
            presentError(error, title: "Could not move profile")
        }
    }

    func archive(_ profile: Profile) {
        do {
            try ClaudeLauncher.setArchived(profile.id, !profile.archived, store: store)
            try reload()
            showToast(profile.archived ? "Restored \(profile.name)." : "Archived \(profile.name).")
        } catch {
            presentError(error, title: profile.archived ? "Could not restore profile" : "Could not archive profile")
        }
    }

    func quitAndArchive(_ profile: Profile) {
        guard !profile.isMain else { return }
        quitting.insert(profile.id)
        let id = profile.id
        Task {
            defer { quitting.remove(id); refresh() }
            do {
                try await ClaudeLauncher.quit(id, store: store)
                try ClaudeLauncher.setArchived(id, true, store: store)
                try reload()
                showToast("Quit and archived \(profile.name).")
            } catch {
                presentError(error, title: "Could not quit and archive \(profile.name)")
            }
        }
    }

    func moveToTrash(_ profile: Profile) {
        guard !profile.isMain else { return }
        Task {
            do {
                try await ClaudeLauncher.moveProfileToTrash(profile.id, store: store)
                try reload()
                refreshProfileSizes()
                showToast("Moved \(profile.name) to Trash.")
            } catch {
                presentError(error, title: "Could not move \(profile.name) to Trash")
            }
        }
    }

    func reveal(_ profile: Profile) {
        do {
            let url = profile.isMain
                ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude")
                : (profile.archived ? store.profileFolderURL(profile.id) : try store.prepare(profile.id))
            openExternalURL(url, failureContext: "Could not reveal \(profile.name)'s data folder in Finder.")
        } catch {
            presentError(error, title: "Could not open data folder")
        }
    }

    func revealFileInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            inlineNotice = InlineNotice(message: "That file no longer exists at \(url.lastPathComponent).", tone: .warning)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openDataRootFolder() {
        openExternalURL(store.root, failureContext: "Could not open the POLR Switch data folder in Finder.")
    }

    func openExternalURL(_ url: URL, failureContext: String) {
        if !NSWorkspace.shared.open(url) {
            inlineNotice = InlineNotice(message: failureContext, tone: .warning)
        }
    }

    func defaultLauncherURL(for profile: Profile) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("\(AppMetadata.displayName) \(profile.name.replacingOccurrences(of: "/", with: "-")).app")
    }

    func export(_ profile: Profile, to destination: URL? = nil, revealInFinder: Bool = true) {
        guard !exporting.contains(profile.id) else { return }
        let url: URL
        if let destination {
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                presentError(error, title: "Could not create launcher folder")
                return
            }
            url = destination
        } else {
            let defaultURL = defaultLauncherURL(for: profile)
            let panel = NSSavePanel()
            panel.title = "Save profile launcher"
            panel.prompt = "Create Launcher"
            panel.nameFieldStringValue = defaultURL.lastPathComponent
            panel.allowedContentTypes = [.applicationBundle]
            panel.canCreateDirectories = true
            panel.directoryURL = defaultURL.deletingLastPathComponent()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        }
        exporting.insert(profile.id)
        let id = profile.id
        Task {
            defer { exporting.remove(id) }
            do {
                try await LauncherBundle.export(profile, to: url, store: store)
                do {
                    try store.recordLauncherPath(url.path, for: id)
                    try reload()
                } catch {
                    inlineNotice = InlineNotice(
                        message: "Launcher created at \(url.lastPathComponent), but could not record its path for automatic future updates.",
                        tone: .warning,
                        dedupeKey: "launcher-track-warn"
                    )
                }
                if revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                showToast("Created launcher \(url.lastPathComponent).")
            } catch {
                presentError(error, title: "Could not create launcher")
            }
        }
    }

    func copyMCPAndExtensions(
        from source: Profile,
        to target: Profile,
        mode: MCPCopyMode,
        selectedServers: Set<String>?,
        selectedExtensions: Set<String>,
        quitTargetFirst: Bool = false
    ) async throws -> (servers: Int, extensions: Int, backupFilename: String?) {
        if quitTargetFirst && running.contains(target.id) {
            try await ClaudeLauncher.quit(target.id, store: store)
            refresh()
        }
        var copiedServers = 0
        var backupFilename: String?
        if selectedServers == nil || !(selectedServers?.isEmpty ?? true) {
            let res = try store.copyMCPServers(from: source, to: target, mode: mode, selectedServers: selectedServers)
            copiedServers = res.copiedCount
            backupFilename = res.backupFilename
        }
        var copiedExtensions = 0
        if !selectedExtensions.isEmpty {
            copiedExtensions = try store.copyDesktopExtensions(from: source, to: target, extensionIDs: selectedExtensions)
        }
        let backupNote = backupFilename.map { " Backup saved as \($0)." } ?? ""
        let runningNote = (!quitTargetFirst && running.contains(target.id)) ? " Restart \(target.name) to load changes." : ""
        inlineNotice = InlineNotice(
            message: "Copied \(copiedServers) MCP server\(copiedServers == 1 ? "" : "s") and \(copiedExtensions) extension\(copiedExtensions == 1 ? "" : "s") from \(source.name) to \(target.name).\(backupNote)\(runningNote)",
            tone: .info,
            dedupeKey: "mcp-copy-done"
        )
        showToast("Copied \(copiedServers) server\(copiedServers == 1 ? "" : "s")\(copiedExtensions > 0 ? " & \(copiedExtensions) ext" : "").")
        return (copiedServers, copiedExtensions, backupFilename)
    }

    func locateClaudeApp() {
        let panel = NSOpenPanel()
        panel.title = "Locate Claude.app"
        panel.prompt = "Select"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        do {
            try ClaudeLauncher.setCustomAppURL(chosen, store: store)
            customClaudePath = ClaudeLauncher.customAppPath(store: store)
            refresh()
            showToast("Using Claude Desktop at \(chosen.lastPathComponent).")
        } catch {
            presentError(error, title: "Could not use selected Claude.app")
        }
    }

    func resetClaudeAppPath() {
        do {
            try ClaudeLauncher.setCustomAppURL(nil, store: store)
            customClaudePath = nil
            refresh()
            showToast("Reset to default Claude Desktop location.")
        } catch {
            presentError(error, title: "Could not reset Claude path")
        }
    }

    // MARK: - Import, Duplicate, Usage, Disk Size, Health Check, CLI, Uninstall

    func refreshUsage() {
        let active = activeProfiles
        let currentStore = store
        let tracker = usageTracker
        Task.detached(priority: .utility) {
            let summaries = tracker.scan(profiles: active, store: currentStore, days: 30)
            await MainActor.run {
                self.usageSummaries = summaries
            }
        }
    }

    func refreshProfileSizes() {
        let current = profiles
        let currentStore = store
        Task.detached(priority: .utility) {
            var sizes: [UUID: Int64] = [:]
            for profile in current where !profile.isMain {
                sizes[profile.id] = currentStore.profileStorageBytes(profile.id)
            }
            await MainActor.run {
                self.profileSizes = sizes
            }
        }
    }

    func scanImportableFolders() {
        let currentStore = store
        Task.detached(priority: .utility) {
            let found = currentStore.discoverImportableFolders()
            await MainActor.run {
                self.discoveredImportFolders = found
            }
        }
    }

    func importFolder(_ sourceURL: URL, name: String, color: ProfileColor) async throws {
        let id = try store.save(id: nil, name: name, color: color)
        do {
            let dest = try store.prepare(id)
            try FileManager.default.removeItem(at: dest)
            try await ClaudeLauncher.copyFolderAPFS(from: sourceURL, to: dest, store: store)
            selected = id
            try reload()
            refreshProfileSizes()
            scanImportableFolders()
            showToast("Imported \"\(name)\".")
        } catch {
            _ = try? store.removeProfile(id)
            throw error
        }
    }

    func duplicateProfile(_ source: Profile, name: String, color: ProfileColor) async throws {
        guard !running.contains(source.id) else {
            throw ProfileError.message("Quit \(source.name) before duplicating it to avoid copying active database locks.")
        }
        let sourceData = store.dataRootURL(for: source)
        let id = try store.save(id: nil, name: name, color: color, claudeCodeIsolation: source.resolvedClaudeCodeIsolation)
        do {
            let dest = try store.prepare(id)
            if FileManager.default.fileExists(atPath: sourceData.path) {
                try FileManager.default.removeItem(at: dest)
                try await ClaudeLauncher.copyFolderAPFS(from: sourceData, to: dest, store: store)
            }
            selected = id
            try reload()
            refreshProfileSizes()
            showToast("Duplicated \(source.name) to \(name).")
        } catch {
            _ = try? store.removeProfile(id)
            throw error
        }
    }

    func runHealthCheck() {
        guard !runningHealthCheck else { return }
        runningHealthCheck = true
        let currentStore = store
        Task.detached(priority: .userInitiated) {
            let report = HealthChecker.run(store: currentStore)
            await MainActor.run {
                self.healthReport = report
                self.runningHealthCheck = false
            }
        }
    }

    func repairHealthCheck(_ checkID: HealthCheckID) {
        guard !runningHealthCheck else { return }
        runningHealthCheck = true
        let currentStore = store
        Task {
            do {
                let note = try await HealthChecker.repair(checkID: checkID, store: currentStore)
                try? reload()
                refresh()
                showToast(note)
            } catch {
                presentError(error, title: "Health repair failed")
            }
            let report = await Task.detached(priority: .userInitiated) {
                HealthChecker.run(store: currentStore)
            }.value
            healthReport = report
            runningHealthCheck = false
        }
    }

    func repairAllHealthChecks() {
        guard !runningHealthCheck else { return }
        runningHealthCheck = true
        let currentStore = store
        Task {
            let notes = await HealthChecker.repairAllSafe(store: currentStore)
            try? reload()
            refresh()
            let report = await Task.detached(priority: .userInitiated) {
                HealthChecker.run(store: currentStore)
            }.value
            healthReport = report
            runningHealthCheck = false
            if !notes.isEmpty {
                showToast(notes.joined(separator: " "))
            }
        }
    }

    func installCLI() {
        do {
            let installedURL = try CLISymlinkInstaller.install()
            showToast("Installed CLI symlink at \(installedURL.path).")
        } catch {
            presentError(error, title: "Could not install command-line tool")
        }
    }

    func uninstallApp() async throws {
        try await UninstallController.uninstall(store: store, loginItemManager: loginItemManager, restoreClaudeHandler: true)
        showToast("Cleanup complete. You can now drag POLR Switch.app to Trash.")
    }

    // MARK: - Login Item

    func refreshLoginItemStatus() {
        launchAtLogin = loginItemManager.isEnabled
        launchAtLoginRequiresApproval = loginItemManager.requiresApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            let status = try loginItemManager.setEnabled(enabled)
            launchAtLogin = status == .enabled
            launchAtLoginRequiresApproval = status == .requiresApproval
            if status == .requiresApproval {
                inlineNotice = InlineNotice(
                    message: "Approve POLR Switch in System Settings > General > Login Items to finish enabling Launch at Login.",
                    tone: .info,
                    dedupeKey: "login-item-approval"
                )
            }
        } catch {
            refreshLoginItemStatus()
            presentError(error, title: "Could not update Launch at Login")
        }
    }

    func openLoginItemsSettings() {
        loginItemManager.openSystemSettings()
    }

    // MARK: - Sign-In Relay & URL Handling

    func armSignInRelay(for profile: Profile) {
        Task {
            do {
                try await OAuthRelayController.claimScheme()
                armedRelayProfileID = profile.id
                let isDefault = await Task.detached(priority: .utility) {
                    OAuthRelayController.isPOLRSwitchDefaultHandler()
                }.value
                isRelayDefaultHandler = isDefault
                relayTimeoutTask?.cancel()
                relayTimeoutTask = Task {
                    try? await Task.sleep(for: .seconds(300))
                    guard !Task.isCancelled else { return }
                    if armedRelayProfileID == profile.id && !persistentRelayEnabled {
                        await disarmSignInRelay(silent: true)
                    }
                }
                open(profile)
                showToast("Sign-In Relay armed for \(profile.name).")
            } catch {
                presentError(error, title: "Could not arm Sign-In Relay")
            }
        }
    }

    func disarmSignInRelay(silent: Bool = false) async {
        armedRelayProfileID = nil
        relayTimeoutTask?.cancel()
        relayTimeoutTask = nil
        if !persistentRelayEnabled {
            try? await OAuthRelayController.restoreClaudeHandler(store: store)
            let isDefault = await Task.detached(priority: .utility) {
                OAuthRelayController.isPOLRSwitchDefaultHandler()
            }.value
            isRelayDefaultHandler = isDefault
        }
        if !silent {
            showToast("Sign-In Relay disarmed.")
        }
    }

    func setPersistentRelay(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.persistentRelayKey)
        Task {
            do {
                if enabled {
                    try await OAuthRelayController.claimScheme()
                    persistentRelayEnabled = true
                } else {
                    persistentRelayEnabled = false
                    armedRelayProfileID = nil
                    relayTimeoutTask?.cancel()
                    try await OAuthRelayController.restoreClaudeHandler(store: store)
                }
                let isDefault = await Task.detached(priority: .utility) {
                    OAuthRelayController.isPOLRSwitchDefaultHandler()
                }.value
                isRelayDefaultHandler = isDefault
            } catch {
                persistentRelayEnabled = !enabled
                UserDefaults.standard.set(persistentRelayEnabled, forKey: Self.persistentRelayKey)
                presentError(error, title: "Could not update Sign-In Relay")
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
        if !didCompleteInitialRefresh {
            pendingIncomingURLs.append(url)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "polr-switch" {
            handleSwitchURL(url)
        } else if scheme == "claude" {
            handleClaudeRelayURL(url)
        }
    }

    private func handleSwitchURL(_ url: URL) {
        do {
            let command = try SwitchURLCommand.parse(url)
            switch command {
            case .show:
                WindowCoordinator.shared.showProfilesWindow()
            case .open(let query):
                let profile = try store.resolveProfile(query: query)
                selected = profile.id
                open(profile)
            case .quit(let query):
                let profile = try store.resolveProfile(query: query)
                quit(profile)
            }
        } catch {
            inlineNotice = InlineNotice(message: error.localizedDescription, tone: .warning, dedupeKey: "url-error")
        }
    }

    private func handleClaudeRelayURL(_ url: URL) {
        let runningActive = activeProfiles.filter { running.contains($0.id) }
        let decision = ClaudeRelayRouter.decide(
            armedProfileID: armedRelayProfileID,
            runningProfileIDs: runningActive.map(\.id)
        )
        switch decision {
        case .forward(let targetID):
            guard let target = profiles.first(where: { $0.id == targetID && !$0.archived }) else {
                inlineNotice = InlineNotice(message: "Target profile for sign-in callback is unavailable.", tone: .warning)
                return
            }
            forwardRelay(url: url, to: target)
        case .choose(let candidateIDs):
            pendingRelayURL = url
            pendingRelayCandidates = candidateIDs.compactMap { id in profiles.first(where: { $0.id == id }) }
            WindowCoordinator.shared.showProfilesWindow()
        case .noRunningProfiles:
            inlineNotice = InlineNotice(
                message: "Received a claude:// callback (\(ClaudeRelayRouter.redactedURLDescription(url))), but no Claude profile is running.",
                tone: .warning,
                dedupeKey: "relay-no-running"
            )
        }
    }

    func forwardPendingRelay(to profile: Profile) {
        guard let url = pendingRelayURL else { return }
        pendingRelayURL = nil
        pendingRelayCandidates = []
        forwardRelay(url: url, to: profile)
    }

    func cancelPendingRelay() {
        pendingRelayURL = nil
        pendingRelayCandidates = []
    }

    private func forwardRelay(url: URL, to profile: Profile) {
        let shouldRestore = !persistentRelayEnabled
        armedRelayProfileID = nil
        relayTimeoutTask?.cancel()
        Task {
            do {
                try await OAuthRelayController.forward(url, to: profile, store: store)
                showToast("Forwarded sign-in callback to \(profile.name).")
                if shouldRestore {
                    try? await OAuthRelayController.restoreClaudeHandler(store: store)
                    let isDefault = await Task.detached(priority: .utility) {
                        OAuthRelayController.isPOLRSwitchDefaultHandler()
                    }.value
                    isRelayDefaultHandler = isDefault
                }
            } catch {
                presentError(error, title: "Could not forward sign-in callback")
            }
        }
    }

    // MARK: - Global HotKeys

    func reconfigureHotKeys() {
        let conflicts = hotKeyManager.configure(enabled: globalHotKeysEnabled, profiles: profiles) { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleManager:
                WindowCoordinator.shared.toggleProfilesWindow()
            case .openSlot(let index):
                let active = self.activeProfiles
                guard index >= 0 && index < active.count else { return }
                self.selected = active[index].id
                self.open(active[index])
            case .openProfile(let id):
                guard let profile = self.activeProfiles.first(where: { $0.id == id }) else { return }
                self.selected = profile.id
                self.open(profile)
            }
        }
        if !conflicts.isEmpty && globalHotKeysEnabled {
            inlineNotice = InlineNotice(
                message: "Some global shortcuts could not be registered because another app already uses them: \(conflicts.joined(separator: ", ")).",
                tone: .warning,
                dedupeKey: "hotkey-conflicts"
            )
        }
    }

    // MARK: - Error Presentation & Diagnostics

    func presentError(_ error: Error, title: String = "Could not complete this action", releasePageURL: URL? = nil, retry: (() -> Void)? = nil) {
        errorRetryAction = retry
        let mapped = ErrorMapper.map(
            error,
            title: title,
            canRetry: retry != nil,
            canRestoreBackup: hasValidBackup && isCorruptRegistry,
            releasePageURL: releasePageURL
        )
        lastErrorSummary = mapped.summary
        if WindowCoordinator.shared.hasVisibleProfilesWindow {
            presentedError = mapped
        } else {
            WindowCoordinator.shared.presentFallbackAlert(for: mapped, model: self)
        }
    }

    func runErrorRetry() {
        let action = errorRetryAction
        presentedError = nil
        errorRetryAction = nil
        action?()
    }

    func copyErrorDetails(_ presented: PresentedError) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let names = profiles.map(\.name)
        var lines = [presented.title, presented.summary]
        if let tech = presented.technicalDetails {
            lines.append("")
            lines.append(tech)
        }
        let redacted = DiagnosticsRedactor.redact(lines.joined(separator: "\n"), homePath: home, profileNames: names)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(redacted, forType: .string)
        showToast("Copied redacted error details.")
    }

    func copyDiagnostics() {
        let currentStore = store
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let activeCount = activeProfiles.count
        let archivedCount = profiles.filter(\.archived).count
        let runningCount = running.count
        let staleCount = staleProfiles.count
        let customPathStatus = customClaudePath != nil ? "custom" : "default"
        let rawLastErr = startupError ?? statusError ?? presentedError?.summary ?? lastErrorSummary ?? "none"
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let names = profiles.map(\.name)
        let redactedErr = DiagnosticsRedactor.redact(rawLastErr, homePath: homePath, profileNames: names)
        let claudeOK = claudeInstalled
        let claudeVer = version
        let regAvail = available
        let corrupt = isCorruptRegistry
        let relayDefault = isRelayDefaultHandler
        let loginState = launchAtLogin ? "enabled" : (launchAtLoginRequiresApproval ? "requires approval" : "off")

        Task.detached(priority: .utility) {
            let backupCount = currentStore.backupFiles().count
            let backupValid = currentStore.hasValidBackup()
            let summary = """
            POLR Switch Diagnostics
            App Version: \(AppMetadata.displayVersion) (build \(AppMetadata.buildVersion))
            macOS: \(osVersion)
            Claude.app Installed: \(claudeOK ? "yes" : "no") (\(customPathStatus) path)
            Claude Version: \(claudeVer)
            Registry Available: \(regAvail ? "yes" : "no")
            Corrupt Registry Flag: \(corrupt ? "yes" : "no")
            Backups Available: \(backupCount) (valid: \(backupValid ? "yes" : "no"))
            Profiles: \(activeCount) active, \(archivedCount) archived, \(runningCount) running, \(staleCount) stale
            Sign-In Relay Default Handler: \(relayDefault ? "yes" : "no")
            Launch at Login: \(loginState)
            Last Error: \(redactedErr)
            """
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary, forType: .string)
                self.showToast("Copied diagnostics to clipboard.")
            }
        }
    }

    func openHelp() {
        openExternalURL(AppCopy.helpURL, failureContext: "Could not open the help guide in your browser.")
    }

    // MARK: - App Updater

    func checkForAppUpdates(userInitiated: Bool) {
        guard !checkingForAppUpdate else { return }
        checkingForAppUpdate = true
        Task {
            defer { checkingForAppUpdate = false }
            do {
                if let release = try await AppUpdater.checkLatestRelease() {
                    availableAppRelease = release
                    if !userInitiated && updateMode == .automatic {
                        installAvailableAppUpdate()
                    }
                } else if userInitiated {
                    showToast("POLR Switch \(AppMetadata.displayVersion) is up to date.")
                }
            } catch {
                if userInitiated {
                    presentError(error, title: "Could not check for updates") { [weak self] in
                        self?.checkForAppUpdates(userInitiated: true)
                    }
                }
            }
        }
    }

    func installAvailableAppUpdate() {
        guard !installingAppUpdate, let release = availableAppRelease else { return }
        installingAppUpdate = true
        Task {
            defer { installingAppUpdate = false }
            do {
                try await AppUpdater.downloadAndInstall(release)
            } catch {
                presentError(error, title: "Could not install update", releasePageURL: release.releasePageURL)
            }
        }
    }

    // MARK: - Toast & Accessibility

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        announce(message)
        toastTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    // MARK: - Termination Cleanup

    func performTerminationCleanup() async {
        notificationRouter.stop()
        let shouldDisarmRelay = armedRelayProfileID != nil && !persistentRelayEnabled
        let shouldQuitProfiles = quitProfilesWithApp
        let runningTargets = shouldQuitProfiles ? activeProfiles.filter { running.contains($0.id) } : []

        if shouldDisarmRelay {
            armedRelayProfileID = nil
            relayTimeoutTask?.cancel()
            try? await OAuthRelayController.restoreClaudeHandler(store: store)
        }
        for profile in runningTargets {
            try? await ClaudeLauncher.quit(profile.id, store: store)
        }
    }
}

// MARK: - AppDelegate & Entry

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let isLauncher = Bundle.main.object(forInfoDictionaryKey: "ProfileID") != nil
    private var isFinishingTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let text = Bundle.main.object(forInfoDictionaryKey: "ProfileID") as? String {
            Task {
                do {
                    guard let id = UUID(uuidString: text) else { throw ProfileError.message("This launcher has an invalid profile ID.") }
                    try await LauncherBundle.openThroughManager(id)
                } catch {
                    NSApp.activate()
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Could not open Claude profile"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "Open POLR Switch")
                    alert.addButton(withTitle: "Copy Details")
                    alert.addButton(withTitle: "OK")
                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        if let managerURL = LauncherBundle.findManagerApp() {
                            NSWorkspace.shared.open(managerURL)
                        }
                    } else if response == .alertSecondButtonReturn {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(error.localizedDescription, forType: .string)
                    }
                }
                NSApp.terminate(nil)
            }
        } else {
            ProfilesModel.shared.start()
            NSApp.activate()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isLauncher else { return false }
        if !flag {
            WindowCoordinator.shared.showProfilesWindow()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !isLauncher else { return }
        for url in urls {
            ProfilesModel.shared.handleIncomingURL(url)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isLauncher, !isFinishingTermination else { return .terminateNow }
        let model = ProfilesModel.shared
        let needsRelayCleanup = model.armedRelayProfileID != nil && !model.persistentRelayEnabled
        let needsQuitCleanup = model.quitProfilesWithApp && !model.running.isEmpty
        guard needsRelayCleanup || needsQuitCleanup else {
            model.notificationRouter.stop()
            return .terminateNow
        }
        isFinishingTermination = true
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await model.performTerminationCleanup() }
                group.addTask { try? await Task.sleep(for: .seconds(5)) }
                _ = await group.next()
                group.cancelAll()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
enum Entry {
    /// Launchers run the installed manager with --open-profile. That path opens one profile and shows no interface.
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == LauncherBundle.openArgument else { return POLRSwitchApp.main() }
        Task { @MainActor in
            do {
                guard let id = UUID(uuidString: arguments[2]) else { throw ProfileError.message("This launcher has an invalid profile ID.") }
                _ = try await ClaudeLauncher.open(id, store: .standard)
                exit(0)
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
        }
        RunLoop.main.run()
    }
}

// MARK: - App Scene & Menus

struct POLRSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = ProfilesModel.shared
    @AppStorage(ProfileViewMode.storageKey) private var profileViewMode = ProfileViewMode.list.rawValue
    private let isLauncher = Bundle.main.object(forInfoDictionaryKey: "ProfileID") != nil

    var body: some Scene {
        Window(AppMetadata.displayName, id: "profiles") {
            if !isLauncher { ProfilesView(model: model) }
        }
        .defaultSize(width: 860, height: 620)
        .defaultLaunchBehavior(isLauncher ? .suppressed : .presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(AppCopy.newProfile) {
                    model.requestNewProfile = true
                    WindowCoordinator.shared.showProfilesWindow()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!model.available)

                if let selected = model.selectedProfile {
                    Button(model.running.contains(selected.id) ? AppCopy.focusClaude : AppCopy.openClaude) {
                        model.open(selected)
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canOpen(selected))

                    Button(AppCopy.editProfile) {
                        model.requestEditSelected = true
                        WindowCoordinator.shared.showProfilesWindow()
                    }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(!model.available)

                    if !selected.archived {
                        Button(AppCopy.moveProfileUp) {
                            model.moveProfile(selected, direction: -1)
                        }
                        .keyboardShortcut(.upArrow, modifiers: [.command, .option])

                        Button(AppCopy.moveProfileDown) {
                            model.moveProfile(selected, direction: 1)
                        }
                        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    }
                }

                Divider()

                Button(AppCopy.refreshStatus) {
                    model.refresh()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button(AppCopy.healthCheck) {
                    model.requestHealthCheck = true
                    WindowCoordinator.shared.showProfilesWindow()
                }

                Divider()

                ForEach(Array(model.activeProfiles.prefix(9).enumerated()), id: \.element.id) { index, profile in
                    Button(profile.name) {
                        model.selected = profile.id
                        model.open(profile)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    .disabled(!model.canOpen(profile))
                }
            }
            CommandGroup(after: .sidebar) {
                Button {
                    profileViewMode = ProfileViewMode.list.rawValue
                } label: {
                    if profileViewMode != ProfileViewMode.cards.rawValue {
                        Label("as List", systemImage: "checkmark")
                    } else {
                        Text("as List")
                    }
                }
                .keyboardShortcut("1", modifiers: [.command, .option])

                Button {
                    profileViewMode = ProfileViewMode.cards.rawValue
                } label: {
                    if profileViewMode == ProfileViewMode.cards.rawValue {
                        Label("as Cards", systemImage: "checkmark")
                    } else {
                        Text("as Cards")
                    }
                }
                .keyboardShortcut("2", modifiers: [.command, .option])

                Divider()

                Toggle(AppCopy.showArchived, isOn: $model.showArchived)
            }
            CommandGroup(after: .appInfo) {
                Button(model.checkingForAppUpdate ? "Checking for Updates..." : AppCopy.checkForUpdates) {
                    model.checkForAppUpdates(userInitiated: true)
                }
                .disabled(model.checkingForAppUpdate)

                Button(AppCopy.installCLI) {
                    model.installCLI()
                }
            }
            CommandGroup(replacing: .help) {
                Button(AppCopy.help) {
                    model.openHelp()
                }
                Button(AppCopy.copyDiagnostics) {
                    model.copyDiagnostics()
                }
            }
        }

        Settings {
            if !isLauncher {
                SettingsView(model: model)
            }
        }

        MenuBarExtra(isInserted: .constant(!isLauncher)) {
            menuBarContent
        } label: {
            if model.showActiveProfileInMenuBar, let active = model.activeFrontmostProfile {
                HStack(spacing: 4) {
                    Image(nsImage: ProfileArtwork.menuBarDotImage(for: active.color))
                    Text(AppCopy.menuBarActiveProfileLabel(active.name))
                }
            } else {
                Label(AppMetadata.displayName, systemImage: "square.stack.3d.up")
            }
        }
    }

    @ViewBuilder
    private var menuBarContent: some View {
        if let startupError = model.startupError {
            Text(startupError)
            Button(AppCopy.retryStartup) { model.retryStartup() }
            if model.hasValidBackup {
                Button(AppCopy.restoreBackup) { model.restoreLatestBackup() }
            }
            Divider()
        }
        if !model.claudeInstalled {
            Text("Claude Desktop is not installed")
            Button(AppCopy.installClaudeDesktop) {
                model.openExternalURL(AppCopy.claudeDownloadURL, failureContext: "Could not open Claude download page.")
            }
            Button(AppCopy.locateClaude) { model.locateClaudeApp() }
            Button(AppCopy.recheck) { model.refresh() }
            Divider()
        }
        if model.totalTodayTokens > 0 {
            Text(String(format: "Today: %@ tokens (~$%.2f est.)", formatCompactTokens(model.totalTodayTokens), model.totalTodayCostUSD))
            Divider()
        }
        ForEach(model.activeProfiles) { profile in
            let isRunning = model.running.contains(profile.id)
            let isOpening = model.opening.contains(profile.id)
            let isStale = model.staleProfiles.contains(profile.id)
            Button { model.open(profile) } label: {
                let suffix = isStale ? " (\(AppCopy.updateAvailable))" : ""
                Label(
                    AppCopy.menuBarOpenLabel(name: profile.name, running: isRunning, opening: isOpening) + suffix,
                    systemImage: isRunning ? "circle.fill" : "circle"
                )
            }
            .disabled(!model.canOpen(profile))
            if isRunning || model.quitting.contains(profile.id) {
                Button(AppCopy.menuBarQuitLabel(name: profile.name, quitting: model.quitting.contains(profile.id))) {
                    model.quit(profile)
                }
                .disabled(!model.canQuit(profile))
            }
            if isStale && !profile.isMain {
                Button("\(AppCopy.relaunchAndUpdate) \(profile.name)") {
                    model.relaunchAndUpdate(profile)
                }
                .disabled(model.updating.contains(profile.id))
            }
        }
        if !model.activeProfiles.isEmpty {
            Divider()
            Button(AppCopy.openAll) { model.openAll() }
                .disabled(!model.claudeInstalled || model.activeProfiles.allSatisfy { model.running.contains($0.id) })
            Button(AppCopy.quitAll) { model.quitAll() }
                .disabled(model.running.isEmpty)
        }
        if !model.staleProfiles.isEmpty {
            Divider()
            Button("\(AppCopy.updateAll) (\(model.staleProfiles.count))") {
                model.updateAllStale()
            }
            .disabled(model.updatingAllStale)
        }
        if let statusError = model.statusError {
            Divider()
            Text(statusError)
            Button(AppCopy.retry) { model.refresh() }
        }
        Divider()
        SettingsLink {
            Text(AppCopy.settings)
        }
        Button(AppCopy.healthCheck) {
            model.requestHealthCheck = true
            WindowCoordinator.shared.showProfilesWindow()
        }
        Button(AppCopy.installCLI) { model.installCLI() }
        Button(AppCopy.uninstallApp) {
            model.requestUninstallSheet = true
            WindowCoordinator.shared.showProfilesWindow()
        }
        Divider()
        ShowManagerButton()
        Button("Quit \(AppMetadata.displayName)") { NSApp.terminate(nil) }
    }
}

struct ShowManagerButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(AppCopy.showProfiles) {
            WindowCoordinator.shared.registerOpenProfilesWindow { openWindow(id: "profiles") }
            WindowCoordinator.shared.showProfilesWindow()
        }
    }
}

private func formatCompactTokens(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000.0)
    }
    if count >= 1_000 {
        return String(format: "%.1fK", Double(count) / 1_000.0)
    }
    return "\(count)"
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

// MARK: - Adaptive Accessible Nebula Design System

struct NebulaTheme: Equatable {
    let palette: NebulaPalette

    var isDark: Bool { palette.isDark }
    var isHighContrast: Bool { palette.isHighContrast }
    var reduceTransparency: Bool { palette.reduceTransparency }

    var void: Color { Color(rgb: palette.void) }
    var deck: Color { Color(rgb: palette.deck) }
    var card: Color { Color(rgb: palette.card) }
    var line: Color { Color(rgb: palette.line) }
    var star: Color { Color(rgb: palette.star) }
    var muted: Color { Color(rgb: palette.muted) }
    var secondary: Color { Color(rgb: palette.secondary) }
    var closedInk: Color { Color(rgb: palette.closedInk) }
    var accentFill: Color { Color(rgb: palette.accentFill) }
    var accentFillHover: Color { Color(rgb: palette.accentFillHover) }
    var accentText: Color { Color(rgb: palette.accentText) }
    var accentSubtleSurface: Color { Color(rgb: palette.accentSubtleSurface) }
    var onRose: Color { Color(rgb: palette.onRose) }
    var mint: Color { Color(rgb: palette.mint) }
    var mintInk: Color { Color(rgb: palette.mintInk) }
    var mintBorder: Color { Color(rgb: palette.mintBorder) }
    var warning: Color { Color(rgb: palette.warning) }
    var warningSurface: Color { Color(rgb: palette.warningSurface) }
    var warningBorder: Color { Color(rgb: palette.warningBorder) }
    var danger: Color { Color(rgb: palette.danger) }
    var dangerSurface: Color { Color(rgb: palette.dangerSurface) }
    var dangerSurfaceHover: Color { Color(rgb: palette.dangerSurfaceHover) }
    var dangerBorder: Color { Color(rgb: palette.dangerBorder) }
    var info: Color { Color(rgb: palette.info) }
    var infoSurface: Color { Color(rgb: palette.infoSurface) }
    var infoBorder: Color { Color(rgb: palette.infoBorder) }
    var controlSurface: Color { Color(rgb: palette.controlSurface) }
    var controlBorder: Color { Color(rgb: palette.controlBorder) }
    var controlMuted: Color { Color(rgb: palette.controlMuted) }
    var disabledFill: Color { Color(rgb: palette.disabledFill) }
    var disabledForeground: Color { Color(rgb: palette.disabledForeground) }
    var disabledBorder: Color { Color(rgb: palette.disabledBorder) }
    var hoverSurface: Color { Color(rgb: palette.hoverSurface) }
    var focusRing: Color { Color(rgb: palette.focusRing) }
    var selectedSegment: Color { Color(rgb: palette.selectedSegment) }
    var selectedRow: Color { Color(rgb: palette.selectedRow) }
    var selectedRowOutline: Color { Color(rgb: palette.selectedRowOutline) }
    var keyCap: Color { Color(rgb: palette.keyCap) }
    var clear: Color { Color(rgb: palette.clear) }

    func tonePalette(for tone: InlineNotice.Tone) -> (fg: Color, bg: Color, border: Color, icon: String) {
        switch tone {
        case .warning: return (warning, warningSurface, warningBorder, "exclamationmark.triangle")
        case .danger: return (danger, dangerSurface, dangerBorder, "exclamationmark.triangle.fill")
        case .info: return (info, infoSurface, infoBorder, "info.circle")
        }
    }
}

private struct NebulaThemeKey: EnvironmentKey {
    static let defaultValue = NebulaTheme(palette: NebulaPalette(isDark: true, isHighContrast: false, reduceTransparency: false))
}

private extension EnvironmentValues {
    var nebulaTheme: NebulaTheme {
        get { self[NebulaThemeKey.self] }
        set { self[NebulaThemeKey.self] = newValue }
    }
}

private struct NebulaRootSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let palette = NebulaPalette(
            isDark: colorScheme == .dark,
            isHighContrast: contrast == .increased,
            reduceTransparency: reduceTransparency
        )
        let theme = NebulaTheme(palette: palette)
        content
            .environment(\.nebulaTheme, theme)
            .font(Nebula.prose(.body))
            .foregroundStyle(theme.star)
            .tint(theme.accentFill)
            .background(theme.void)
    }
}

private extension View {
    func nebulaRootSurface() -> some View {
        modifier(NebulaRootSurface())
    }
}

enum Nebula {
    static func prose(_ style: Font.TextStyle = .body, weight: Font.Weight = .regular) -> Font {
        .system(style).weight(weight)
    }

    /// Bundled Geist Mono ships Regular and Bold weights; clamp to those two to avoid synthetic fallbacks.
    static func mono(_ size: CGFloat, relativeTo style: Font.TextStyle = .caption, weight: Font.Weight = .regular) -> Font {
        let resolvedWeight: Font.Weight = (weight == .bold || weight == .semibold || weight == .heavy || weight == .black) ? .bold : .regular
        return .custom("Geist Mono", size: max(11, size), relativeTo: style).weight(resolvedWeight)
    }
}

private extension Color {
    init(rgb: RGBHex) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: rgb.opacity)
    }
}

enum NebulaButtonRole {
    case standard
    case prominent
    case destructive
}

struct NebulaButtonStyle: ButtonStyle {
    var role: NebulaButtonRole = .standard
    var large: Bool = false
    var compact: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.nebulaTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        NebulaButtonBody(
            configuration: configuration,
            role: role,
            large: large,
            compact: compact,
            enabled: enabled,
            theme: theme
        )
    }
}

private struct NebulaButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let role: NebulaButtonRole
    var large: Bool = false
    var compact: Bool = false
    let enabled: Bool
    let theme: NebulaTheme
    @State private var hovered = false
    @FocusState private var isFocused: Bool

    private var foreground: Color {
        guard enabled else { return theme.disabledForeground }
        switch role {
        case .prominent: return theme.onRose
        case .destructive: return theme.danger
        case .standard: return theme.star
        }
    }

    private var background: Color {
        guard enabled else { return theme.disabledFill }
        switch role {
        case .prominent: return hovered ? theme.accentFillHover : theme.accentFill
        case .destructive: return hovered ? theme.dangerSurfaceHover : theme.dangerSurface
        case .standard: return hovered ? theme.hoverSurface : theme.controlSurface
        }
    }

    private var border: Color {
        guard enabled else { return theme.disabledBorder }
        if isFocused { return theme.focusRing }
        switch role {
        case .prominent: return theme.clear
        case .destructive: return theme.dangerBorder
        case .standard: return hovered ? theme.focusRing : theme.controlBorder
        }
    }

    var body: some View {
        configuration.label
            .font(.system(size: large ? 15 : (compact ? 13 : 14), weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 12 : (large ? 22 : 16))
            .frame(minHeight: compact ? 32 : (large ? 44 : 36))
            .background(background, in: RoundedRectangle(cornerRadius: compact ? 8 : (large ? 12 : NebulaMetrics.radiusMedium)))
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 8 : (large ? 12 : NebulaMetrics.radiusMedium))
                    .strokeBorder(border, lineWidth: isFocused ? NebulaMetrics.strokeFocused : (hovered && enabled ? 1.5 : NebulaMetrics.strokeHairline))
            )
            .opacity(configuration.isPressed && enabled ? 0.85 : 1)
            .focusable(false)
            .focused($isFocused)
            .onHover { hovered = $0 }
    }
}

enum NebulaChipTone {
    case online
    case offline
    case inProgress
    case warning
    case danger
}

struct NebulaChip: View {
    let text: String
    var tone: NebulaChipTone = .offline
    var accessibilityText: String? = nil
    var showsDot: Bool = false

    @Environment(\.nebulaTheme) private var theme

    var body: some View {
        let fg: Color
        let bg: Color
        let border: Color
        switch tone {
        case .online:
            fg = theme.mintInk
            bg = theme.mint
            border = theme.mintBorder
        case .offline:
            fg = theme.closedInk
            bg = theme.controlSurface
            border = theme.controlBorder
        case .inProgress, .warning:
            fg = theme.warning
            bg = theme.warningSurface
            border = theme.warningBorder
        case .danger:
            fg = theme.danger
            bg = theme.dangerSurface
            border = theme.dangerBorder
        }
        return HStack(spacing: 7) {
            if tone == .inProgress {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .accessibilityHidden(true)
            } else if showsDot {
                Circle()
                    .fill(tone == .online ? theme.mintInk : Color.clear)
                    .overlay(Circle().strokeBorder(tone == .online ? Color.clear : theme.muted, lineWidth: 1.5))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(Nebula.mono(11, relativeTo: .caption2, weight: .bold))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background(bg, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: NebulaMetrics.strokeHairline))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText ?? text)
    }
}

/// Wrapping horizontal layout for console action buttons so narrow windows never clip controls.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + spacing + size.width > maxWidth {
                totalHeight += rowHeight + spacing
                maxRowWidth = max(maxRowWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth = rowWidth == 0 ? size.width : rowWidth + spacing + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalHeight += rowHeight
        maxRowWidth = max(maxRowWidth, rowWidth)
        return CGSize(width: min(maxWidth, maxRowWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Unified modal sheet scaffold used across all POLR Switch sheets.
private struct NebulaSheetScaffold<Content: View, Footer: View>: View {
    let title: String
    let systemImage: String
    var width: CGFloat = 460
    var maxContentHeight: CGFloat = 480
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    @Environment(\.nebulaTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(title, systemImage: systemImage)
                    .font(Nebula.prose(.title3, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, NebulaMetrics.paddingSheet)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Rectangle().fill(theme.line).frame(height: 1)

            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    content()
                }
                .padding(NebulaMetrics.paddingSheet)
            }
            .frame(maxHeight: maxContentHeight)

            Rectangle().fill(theme.line).frame(height: 1)

            HStack(spacing: 10) {
                footer()
            }
            .padding(.horizontal, NebulaMetrics.paddingSheet)
            .padding(.vertical, 14)
        }
        .frame(width: width)
        .nebulaRootSurface()
    }
}

// MARK: - Main Profiles View

struct ProfilesView: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.nebulaTheme) private var theme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("setupGuideExpanded") private var setupGuideExpanded = true
    @AppStorage("setupGuideDismissed") private var setupGuideDismissed = false
    @AppStorage("snoozedUpdateUntil") private var snoozedUpdateUntil: Double = 0
    @AppStorage(ProfileViewMode.storageKey) private var profileViewMode = ProfileViewMode.list.rawValue

    @State private var editing = false
    @State private var editingProfile: Profile?
    @State private var archiveCandidate: Profile?
    @State private var trashCandidate: Profile?
    @State private var mcpCopyTarget: Profile?
    @State private var duplicateSource: Profile?
    @State private var confirmUpdateAll = false
    @State private var showAllBanners = false
    @State private var showHealthCheck = false
    @State private var showImportSheet = false
    @State private var showUninstallSheet = false
    @FocusState private var sidebarFocused: Bool

    private var viewMode: ProfileViewMode {
        ProfileViewMode.resolved(profileViewMode)
    }

    private var isUpdateBannerSnoozed: Bool {
        Date().timeIntervalSince1970 < snoozedUpdateUntil
    }

    private func consumePendingTriggers() {
        if model.requestNewProfile {
            model.requestNewProfile = false
            editingProfile = nil
            editing = true
        }
        if model.requestEditSelected {
            model.requestEditSelected = false
            if let current = model.selectedProfile {
                editingProfile = current
                editing = true
            }
        }
        if model.requestHealthCheck {
            model.requestHealthCheck = false
            showHealthCheck = true
        }
        if model.requestImportSheet {
            model.requestImportSheet = false
            showImportSheet = true
        }
        if model.requestUninstallSheet {
            model.requestUninstallSheet = false
            showUninstallSheet = true
        }
    }

    var body: some View {
        withConfirmationDialogs(
            withSecondarySheets(
                withPrimarySheets(
                    withLifecycleModifiers(rootSurfaceContent)
                )
            )
        )
    }

    private var rootSurfaceContent: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                toolbar
                banners
                    .padding(.horizontal, 18)
                    .padding(.top, bannersVisible ? 12 : 0)
                Group {
                    if viewMode == .cards {
                        cardsContent
                    } else {
                        listContent
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: profileViewMode)
                footer
            }

            if let toast = model.toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(theme.mintInk)
                        .accessibilityHidden(true)
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.star)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(theme.deck, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
                .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.mintBorder, lineWidth: 1.5))
                .padding(.top, 68)
                .padding(.trailing, 20)
                .allowsHitTesting(false)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .nebulaRootSurface()
        .frame(minWidth: 720, minHeight: 520)
    }

    private func withLifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                WindowCoordinator.shared.registerOpenProfilesWindow { openWindow(id: "profiles") }
                consumePendingTriggers()
            }
            .onChange(of: model.requestNewProfile) { _, _ in consumePendingTriggers() }
            .onChange(of: model.requestEditSelected) { _, _ in consumePendingTriggers() }
            .onChange(of: model.requestHealthCheck) { _, _ in consumePendingTriggers() }
            .onChange(of: model.requestImportSheet) { _, _ in consumePendingTriggers() }
            .onChange(of: model.requestUninstallSheet) { _, _ in consumePendingTriggers() }
            .onChange(of: model.requestToggleWindow) { _, requested in
                guard requested else { return }
                model.requestToggleWindow = false
                openWindow(id: "profiles")
                NSApp.activate()
            }
            .onChange(of: profileViewMode) { _, _ in
                if viewMode == .list {
                    sidebarFocused = true
                }
            }
    }

    private func withPrimarySheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $editing) {
                ProfileEditor(model: model, profile: editingProfile, onSelectMCPCopy: { saved in
                    mcpCopyTarget = saved
                })
                .id(editingProfile?.id)
            }
            .sheet(item: $mcpCopyTarget) { target in
                MCPCopySheet(model: model, targetProfile: target)
            }
            .sheet(item: $duplicateSource) { source in
                DuplicateProfileSheet(model: model, sourceProfile: source)
            }
            .sheet(isPresented: $showHealthCheck) {
                HealthCheckSheet(model: model)
            }
    }

    private func withSecondarySheets<Content: View>(_ content: Content) -> some View {
        let relayBinding = Binding<Bool>(
            get: { model.pendingRelayURL != nil },
            set: { if !$0 { model.cancelPendingRelay() } }
        )
        return content
            .sheet(isPresented: $showImportSheet) {
                ImportProfileSheet(model: model)
            }
            .sheet(isPresented: $showUninstallSheet) {
                UninstallSheet(model: model)
            }
            .sheet(isPresented: relayBinding) {
                RelayPickerSheet(model: model)
            }
            .sheet(item: $model.presentedError) { presented in
                ErrorRecoverySheet(model: model, presented: presented)
            }
    }

    private func withConfirmationDialogs<Content: View>(_ content: Content) -> some View {
        let archiveTitle: String = archiveCandidate.map { p in
            model.running.contains(p.id)
                ? "\(p.name) is currently running. Quit and archive it? Its data and saved login will be kept."
                : "Archive \(p.name)? Its data and saved login will be kept."
        } ?? ""
        let archiveBinding = Binding<Bool>(
            get: { archiveCandidate != nil },
            set: { if !$0 { archiveCandidate = nil } }
        )
        let trashTitle: String = trashCandidate.map {
            "Move \($0.name) to Trash? Its app copy, data folder, and tracked launchers will be moved to macOS Trash."
        } ?? ""
        let trashBinding = Binding<Bool>(
            get: { trashCandidate != nil },
            set: { if !$0 { trashCandidate = nil } }
        )
        return content
            .confirmationDialog(archiveTitle, isPresented: archiveBinding, titleVisibility: .visible) {
                if let p = archiveCandidate {
                    if model.running.contains(p.id) {
                        Button(AppCopy.quitAndArchive) {
                            model.quitAndArchive(p)
                            archiveCandidate = nil
                        }
                    } else {
                        Button(AppCopy.archiveProfileConfirm) {
                            model.archive(p)
                            archiveCandidate = nil
                        }
                    }
                }
                Button("Cancel", role: .cancel) { archiveCandidate = nil }
            }
            .confirmationDialog(trashTitle, isPresented: trashBinding, titleVisibility: .visible) {
                if let p = trashCandidate {
                    Button(AppCopy.moveToTrash, role: .destructive) {
                        model.moveToTrash(p)
                        trashCandidate = nil
                    }
                }
                Button("Cancel", role: .cancel) { trashCandidate = nil }
            }
            .confirmationDialog(
                "Update all outdated profiles? Active outdated Claude windows will be asked to quit gracefully, updated, and reopened.",
                isPresented: $confirmUpdateAll,
                titleVisibility: .visible
            ) {
                Button(AppCopy.updateAll) { model.updateAllStale() }
                Button("Cancel", role: .cancel) {}
            }
    }

    private var bannersVisible: Bool {
        !activeBannerItems.isEmpty
    }

    private var listContent: some View {
        HStack(spacing: 0) {
            if model.available {
                drawer
            }
            if let profile = model.selectedProfile {
                console(profile)
            } else if !model.available {
                startupBlockedView
            } else {
                ContentUnavailableView(
                    "Your Claude profiles",
                    systemImage: "square.stack.3d.up",
                    description: Text("Add a profile to keep another account signed in.")
                )
                .foregroundStyle(theme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.void)
            }
        }
    }

    private var cardsContent: some View {
        Group {
            if !model.available {
                startupBlockedView
            } else if model.visibleProfiles.isEmpty {
                ContentUnavailableView(
                    "Your Claude profiles",
                    systemImage: "square.stack.3d.up",
                    description: Text("Add a profile to keep another account signed in.")
                )
                .foregroundStyle(theme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProfileCardsView(
                    model: model,
                    theme: theme,
                    viewMode: Binding(
                        get: { viewMode },
                        set: { profileViewMode = $0.rawValue }
                    ),
                    onEdit: { profile in
                        editingProfile = profile
                        editing = true
                    },
                    onArchive: { archiveCandidate = $0 },
                    onCopyMCP: { mcpCopyTarget = $0 },
                    onShowSetupGuide: {
                        profileViewMode = ProfileViewMode.list.rawValue
                        setupGuideDismissed = false
                        setupGuideExpanded = true
                    }
                )
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        let live = model.activeProfiles
        let online = live.filter { model.running.contains($0.id) }.count
        return HStack(spacing: 10) {
            Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                .resizable()
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            Text(AppCopy.brandTitle)
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Circle()
                    .fill(online > 0 ? theme.mintInk : Color.clear)
                    .overlay(Circle().strokeBorder(online > 0 ? Color.clear : theme.muted, lineWidth: 1.5))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(AppCopy.runningCountChip(online: online, total: live.count))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
            }
            .padding(.leading, 16)
            .overlay(alignment: .leading) {
                Rectangle().fill(theme.controlBorder).frame(width: 1, height: 16)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(online) of \(live.count) profiles running")
            Spacer(minLength: 8)
            ProfileViewToggle(
                mode: Binding(
                    get: { viewMode },
                    set: { profileViewMode = $0.rawValue }
                ),
                theme: theme
            )

            Menu {
                Button(AppCopy.openAll) { model.openAll() }
                    .disabled(!model.claudeInstalled || live.allSatisfy { model.running.contains($0.id) })
                Button(AppCopy.quitAll) { model.quitAll() }
                    .disabled(model.running.isEmpty)
                Divider()
                Button(AppCopy.importProfile) { showImportSheet = true }
                    .disabled(!model.available)
                Button(AppCopy.healthCheck) { showHealthCheck = true }
                Divider()
                SettingsLink {
                    Text(AppCopy.settings)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(Nebula.prose(.callout, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More actions")
            Button {
                editingProfile = nil
                editing = true
            } label: {
                Label(AppCopy.newProfile, systemImage: "plus")
            }
            .buttonStyle(NebulaButtonStyle())
            .disabled(!model.available)
            .help("Create a new profile (⌘N)")
        }
        .padding(.horizontal, 18)
        .frame(height: 56)
        .frame(maxWidth: .infinity)
        .background(theme.deck)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.line).frame(height: 1)
        }
    }

    // MARK: - Prioritized Banner Queue

    private var activeBannerItems: [BannerQueueItem] {
        var items: [BannerQueueItem] = []
        if model.startupError != nil {
            items.append(BannerQueueItem(id: "startup", priority: .startupError, dedupeKey: "startup"))
        }
        if !model.claudeInstalled {
            items.append(BannerQueueItem(id: "claude-missing", priority: .claudeMissing, dedupeKey: "claude-missing"))
        }
        if model.statusError != nil {
            items.append(BannerQueueItem(id: "status-error", priority: .statusError, dedupeKey: "status-error"))
        }
        if model.armedRelayProfileID != nil {
            items.append(BannerQueueItem(id: "relay-active", priority: .relayActive, dedupeKey: "relay-active"))
        }
        if model.claudeInstalled && !model.staleProfiles.isEmpty && !isUpdateBannerSnoozed {
            items.append(BannerQueueItem(id: "stale-profiles", priority: .staleProfiles, dedupeKey: "stale-profiles"))
        }
        if !model.outdatedLaunchers.isEmpty {
            items.append(BannerQueueItem(id: "outdated-launchers", priority: .outdatedLaunchers, dedupeKey: "outdated-launchers"))
        }
        if model.availableAppRelease != nil {
            items.append(BannerQueueItem(id: "app-update", priority: .appUpdate, dedupeKey: "app-update"))
        }
        if let notice = model.inlineNotice {
            items.append(BannerQueueItem(id: "inline-notice", priority: .inlineNotice, dedupeKey: notice.dedupeKey))
        }
        return items
    }

    @ViewBuilder
    private var banners: some View {
        let selection = PrioritizedBannerQueue.select(from: activeBannerItems, maxVisible: 2, expanded: showAllBanners)
        ForEach(selection.visible) { item in
            bannerView(for: item.id)
        }
        if selection.hiddenCount > 0 {
            Button(AppCopy.moreBannersLabel(selection.hiddenCount)) {
                showAllBanners = true
            }
            .buttonStyle(.borderless)
            .font(Nebula.prose(.caption, weight: .semibold))
            .foregroundStyle(theme.accentText)
        } else if showAllBanners && activeBannerItems.count > 2 {
            Button("Show fewer notices") {
                showAllBanners = false
            }
            .buttonStyle(.borderless)
            .font(Nebula.prose(.caption, weight: .semibold))
            .foregroundStyle(theme.muted)
        }
    }

    @ViewBuilder
    private func bannerView(for id: String) -> some View {
        switch id {
        case "startup":
            if let startupError = model.startupError {
                inlineBanner(icon: "exclamationmark.triangle.fill", message: startupError, fg: theme.danger, bg: theme.dangerSurface, border: theme.dangerBorder) {
                    Button(AppCopy.retryStartup) { model.retryStartup() }
                        .buttonStyle(NebulaButtonStyle(role: .prominent))
                    if model.hasValidBackup {
                        Button(AppCopy.restoreBackup) { model.restoreLatestBackup() }
                            .buttonStyle(NebulaButtonStyle())
                    }
                    Button(AppCopy.showDataFolder) { model.openDataRootFolder() }
                        .buttonStyle(NebulaButtonStyle())
                }
            }
        case "claude-missing":
            inlineBanner(
                icon: "app.badge.questionmark",
                message: "Claude Desktop was not found at \(ClaudeLauncher.resolvedAppURL(store: model.store).path). Install or locate Claude.app to open profiles.",
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(AppCopy.installClaudeDesktop) {
                    model.openExternalURL(AppCopy.claudeDownloadURL, failureContext: "Could not open the Claude Desktop download page.")
                }
                .buttonStyle(NebulaButtonStyle(role: .prominent))
                Button(AppCopy.locateClaude) { model.locateClaudeApp() }
                    .buttonStyle(NebulaButtonStyle())
                Button(AppCopy.recheck) { model.refresh() }
                    .buttonStyle(NebulaButtonStyle())
            }
        case "status-error":
            if let statusError = model.statusError {
                inlineBanner(icon: "exclamationmark.circle", message: statusError, fg: theme.warning, bg: theme.warningSurface, border: theme.warningBorder) {
                    Button(AppCopy.retry) { model.refresh() }
                        .buttonStyle(NebulaButtonStyle())
                }
            }
        case "relay-active":
            if let relayID = model.armedRelayProfileID,
               let target = model.profiles.first(where: { $0.id == relayID }) {
                inlineBanner(
                    icon: "arrow.triangle.branch",
                    message: "Sign-In Relay is active for \(target.name). Complete browser sign-in now; claude:// callbacks will route to \(target.name).",
                    fg: theme.info,
                    bg: theme.infoSurface,
                    border: theme.infoBorder
                ) {
                    Button(AppCopy.disarmRelay) {
                        Task { await model.disarmSignInRelay() }
                    }
                    .buttonStyle(NebulaButtonStyle())
                }
            }
        case "stale-profiles":
            let count = model.staleProfiles.count
            inlineBanner(
                icon: "arrow.triangle.2.circlepath.circle",
                message: "\(count) profile\(count == 1 ? "" : "s") can be updated to Claude \(model.version).",
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(model.updatingAllStale ? "Updating..." : AppCopy.updateAll) { confirmUpdateAll = true }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                    .disabled(model.updatingAllStale)
                Button(AppCopy.laterSnooze) {
                    snoozedUpdateUntil = Date().addingTimeInterval(86_400).timeIntervalSince1970
                }
                .buttonStyle(NebulaButtonStyle())
            }
        case "outdated-launchers":
            let count = model.outdatedLaunchers.count
            inlineBanner(
                icon: "arrow.triangle.2.circlepath",
                message: "\(count) saved launcher\(count == 1 ? "" : "s") were made by an older version and may not open. Update them in place to keep your Dock icons.",
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(model.updatingLaunchers ? "Updating..." : "Update launchers") { model.updateLaunchers() }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                    .disabled(model.updatingLaunchers)
            }
        case "app-update":
            if let release = model.availableAppRelease {
                inlineBanner(
                    icon: "arrow.down.circle",
                    message: "POLR Switch \(release.version) is available.",
                    fg: theme.info,
                    bg: theme.infoSurface,
                    border: theme.infoBorder
                ) {
                    Button(model.installingAppUpdate ? "Installing..." : "Update Now") { model.installAvailableAppUpdate() }
                        .buttonStyle(NebulaButtonStyle(role: .prominent))
                        .disabled(model.installingAppUpdate)
                    Button("Dismiss") { model.availableAppRelease = nil }
                        .buttonStyle(NebulaButtonStyle())
                }
            }
        case "inline-notice":
            if let notice = model.inlineNotice {
                let p = theme.tonePalette(for: notice.tone)
                inlineBanner(icon: p.icon, message: notice.message, fg: p.fg, bg: p.bg, border: p.border) {
                    Button("Dismiss") { model.inlineNotice = nil }
                        .buttonStyle(NebulaButtonStyle())
                }
            }
        default:
            EmptyView()
        }
    }

    private func inlineBanner<Actions: View>(
        icon: String,
        message: String,
        fg: Color,
        bg: Color,
        border: Color,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(fg)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(fg)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                actions()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(border, lineWidth: 1))
        .padding(.bottom, 8)
    }

    private var startupBlockedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(theme.danger)
                .accessibilityHidden(true)
            Text("Profiles are currently unavailable")
                .font(.system(size: 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(model.startupError ?? "Fix the registry issue above and retry startup.")
                .font(.system(size: 13))
                .foregroundStyle(theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                Button(AppCopy.retryStartup) { model.retryStartup() }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                if model.hasValidBackup {
                    Button(AppCopy.restoreBackup) { model.restoreLatestBackup() }
                        .buttonStyle(NebulaButtonStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.void)
    }

    // MARK: - Profile Detail Console

    private func console(_ profile: Profile) -> some View {
        let core = profileCoreState(profile, model: model)
        let isRunning = model.running.contains(profile.id)
        let isOpening = model.opening.contains(profile.id)
        let isQuitting = model.quitting.contains(profile.id)
        let isExporting = model.exporting.contains(profile.id)
        let isStale = model.staleProfiles.contains(profile.id)
        let cloneVer = model.cloneVersions[profile.id]
        let inventory = model.store.mcpInventory(for: profile)
        let usage = model.usageSummaries[profile.id]
        let sizeBytes = model.profileSizes[profile.id]

        return ScrollView(showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack(alignment: .center, spacing: 16) {
                    ProfileBadge(profile: profile, size: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(profile.name)
                                .font(Nebula.prose(.title2, weight: .bold))
                                .lineLimit(2)
                                .accessibilityAddTraits(.isHeader)
                            if isStale {
                                NebulaChip(
                                    text: AppCopy.updateAvailable,
                                    tone: .warning,
                                    accessibilityText: "Update available for \(profile.name)"
                                )
                            }
                        }
                        HStack(spacing: 8) {
                            Text(core.statusLine)
                                .font(Nebula.prose(.callout, weight: .medium))
                                .foregroundStyle(core.isOnline ? theme.mintInk : theme.muted)
                            if let cloneVer, !profile.isMain {
                                Text("Copy v\(cloneVer)")
                                    .font(Nebula.mono(11, relativeTo: .caption2, weight: .regular))
                                    .foregroundStyle(theme.muted)
                            }
                            if let sizeBytes, sizeBytes > 0 {
                                Text("· \(formatBytes(sizeBytes))")
                                    .font(Nebula.mono(11, relativeTo: .caption2, weight: .regular))
                                    .foregroundStyle(theme.muted)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    NebulaChip(
                        text: core.chip,
                        tone: profileChipTone(for: core),
                        accessibilityText: core.accessibilityStatusLabel,
                        showsDot: true
                    )
                    Button {
                        editingProfile = profile
                        editing = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(Nebula.prose(.callout, weight: .medium))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(NebulaButtonStyle())
                    .help("Edit profile name, icon, and options (⌘E)")
                    .accessibilityLabel(AppCopy.editProfile)
                }

                if !profile.isMain && model.pendingRelaunch.contains(profile.id) && isRunning {
                    inlineBanner(
                        icon: "arrow.clockwise.circle",
                        message: "Icon or name changed while \(profile.name) is running.",
                        fg: theme.info,
                        bg: theme.infoSurface,
                        border: theme.infoBorder
                    ) {
                        Button(AppCopy.relaunchToApplyIcon) { model.relaunch(profile) }
                            .buttonStyle(NebulaButtonStyle(role: .prominent))
                            .disabled(model.relaunching.contains(profile.id))
                    }
                }

                if isStale && !profile.isMain {
                    inlineBanner(
                        icon: "arrow.triangle.2.circlepath",
                        message: "Copy version \(cloneVer ?? "unknown") is behind installed Claude \(model.version).",
                        fg: theme.warning,
                        bg: theme.warningSurface,
                        border: theme.warningBorder
                    ) {
                        Button(model.updating.contains(profile.id) ? AppCopy.updatingClaude : AppCopy.relaunchAndUpdate) {
                            model.relaunchAndUpdate(profile)
                        }
                        .buttonStyle(NebulaButtonStyle(role: .prominent))
                        .disabled(model.updating.contains(profile.id))
                    }
                }

                if profile.archived {
                    Text("Your data is still here. Restore this profile to open it again.")
                        .font(Nebula.prose(.callout))
                        .foregroundStyle(theme.muted)
                    HStack(spacing: 10) {
                        Button(AppCopy.restoreProfile) { model.archive(profile) }
                            .buttonStyle(NebulaButtonStyle(role: .prominent))
                        if !profile.isMain {
                            Button(AppCopy.moveToTrash) { trashCandidate = profile }
                                .buttonStyle(NebulaButtonStyle(role: .destructive))
                        }
                    }
                } else {
                    // Wrapping Primary Action Bar
                    FlowLayout(spacing: 10) {
                        Button { model.open(profile) } label: {
                            HStack(spacing: 6) {
                                if isOpening {
                                    ProgressView().controlSize(.small).accessibilityHidden(true)
                                } else {
                                    Image(systemName: isRunning ? "arrow.up.forward.app" : "play.fill").accessibilityHidden(true)
                                }
                                Text(AppCopy.primaryActionLabel(running: isRunning, opening: isOpening))
                            }
                        }
                        .buttonStyle(NebulaButtonStyle(role: .prominent))
                        .disabled(!model.canOpen(profile))

                        if isRunning || isQuitting {
                            Button { model.quit(profile) } label: {
                                HStack(spacing: 6) {
                                    if isQuitting {
                                        ProgressView().controlSize(.small).accessibilityHidden(true)
                                    } else {
                                        Image(systemName: "stop.fill").accessibilityHidden(true)
                                    }
                                    Text(isQuitting ? AppCopy.quittingClaude : AppCopy.quitClaude)
                                }
                            }
                            .buttonStyle(NebulaButtonStyle())
                            .disabled(!model.canQuit(profile))
                        }

                        Menu {
                            Button {
                                model.export(profile)
                            } label: {
                                Label(isExporting ? AppCopy.creatingLauncher : AppCopy.createLauncher, systemImage: "app.badge")
                            }
                            .disabled(isExporting)

                            if !profile.isMain {
                                Button {
                                    if model.armedRelayProfileID == profile.id {
                                        Task { await model.disarmSignInRelay() }
                                    } else {
                                        model.armSignInRelay(for: profile)
                                    }
                                } label: {
                                    Label(
                                        model.armedRelayProfileID == profile.id ? AppCopy.disarmRelay : AppCopy.signInRelay,
                                        systemImage: "arrow.triangle.branch"
                                    )
                                }
                                .disabled(!model.claudeInstalled)
                            }

                            Button {
                                model.reveal(profile)
                            } label: {
                                Label(AppCopy.showDataFolder, systemImage: "folder")
                            }

                            Button {
                                duplicateSource = profile
                            } label: {
                                Label(AppCopy.duplicateProfile, systemImage: "plus.square.on.square")
                            }

                            Button {
                                mcpCopyTarget = profile
                            } label: {
                                Label(AppCopy.copyMCPServers, systemImage: "doc.on.doc")
                            }

                            if !profile.isMain {
                                Divider()
                                Button {
                                    archiveCandidate = profile
                                } label: {
                                    Label(AppCopy.archiveAction, systemImage: "archivebox")
                                }
                                Button(role: .destructive) {
                                    trashCandidate = profile
                                } label: {
                                    Label(AppCopy.moveToTrash, systemImage: "trash")
                                }
                                .disabled(isRunning)
                            }
                        } label: {
                            Label(AppCopy.actionsMenu, systemImage: "ellipsis")
                        }
                        .buttonStyle(NebulaButtonStyle())
                    }

                    // Compact Settings & Launchers Summary Strip
                    profileSummaryStrip(profile)

                    // Local Usage Summary Card
                    if let usage, usage.windowTotal.totalTokens > 0 {
                        usageCard(usage)
                    }

                    // Read-only MCP & Desktop Extensions Inventory Card
                    mcpInventoryCard(profile: profile, inventory: inventory)

                    // First-Run Setup Guide (header-dismissible, expanded by default)
                    if !setupGuideDismissed {
                        setupGuideCard(profile)
                    } else {
                        Button {
                            setupGuideDismissed = false
                            setupGuideExpanded = true
                        } label: {
                            Label(AppCopy.showSetupGuide, systemImage: "book")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.accentText)
                    }
                }
            }
            .padding(.top, 28)
            .padding(.horizontal, 32)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.void)
    }

    private var footer: some View {
        HStack(spacing: 20) {
            Button { showHealthCheck = true } label: {
                Label(AppCopy.healthCheck, systemImage: "checkmark.shield")
            }
            Button { model.copyDiagnostics() } label: {
                Label(AppCopy.copyDiagnostics, systemImage: "waveform.path.ecg")
            }
            .help("Copy privacy-safe health summary to clipboard")
            Button { model.openHelp() } label: {
                Label(AppCopy.help, systemImage: "questionmark.circle")
            }
            Spacer(minLength: 8)
            Text("Claude \(model.version) · \(AppMetadata.displayName) \(AppMetadata.displayVersion)")
                .font(Nebula.mono(12, relativeTo: .caption, weight: .medium))
                .foregroundStyle(theme.muted)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .foregroundStyle(theme.muted)
        .padding(.horizontal, 20)
        .frame(height: 44)
        .background(theme.void)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.line).frame(height: 1)
        }
    }

    private func profileSummaryStrip(_ profile: Profile) -> some View {
        let hasStartup = profile.shouldOpenAtStartup
        let shortcut = profile.shortcut?.displayLabel
        let isolation = !profile.isMain ? profile.resolvedClaudeCodeIsolation : nil
        let launchers = profile.trackedLauncherPaths

        return VStack(alignment: .leading, spacing: 8) {
            FlowLayout(spacing: 8) {
                if hasStartup {
                    NebulaChip(text: "Opens at startup", tone: .offline)
                }
                if let shortcut {
                    NebulaChip(text: "Shortcut \(shortcut)", tone: .offline)
                }
                if let isolation {
                    NebulaChip(
                        text: isolation == .isolated ? "Claude Code: Isolated" : "Claude Code: Shared",
                        tone: isolation == .isolated ? .online : .offline
                    )
                }
                if !launchers.isEmpty {
                    ForEach(launchers, id: \.self) { path in
                        Button {
                            model.revealFileInFinder(path)
                        } label: {
                            Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: "app.badge")
                                .font(Nebula.prose(.caption, weight: .medium))
                                .foregroundStyle(theme.accentText)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal \(path) in Finder")
                    }
                }
            }
        }
    }

    private func usageCard(_ usage: ProfileUsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(AppCopy.usageHeading, systemImage: "chart.bar")
                    .font(Nebula.prose(.callout, weight: .semibold))
                Spacer()
                Text(AppCopy.usageDisclaimer)
                    .font(Nebula.prose(.caption2))
                    .foregroundStyle(theme.muted)
            }
            HStack(spacing: 16) {
                usageMetric(label: "Last 5h", counts: usage.last5Hours)
                usageMetric(label: "Today", counts: usage.today)
                usageMetric(label: "7 days", counts: usage.last7Days)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.void, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
    }

    private func usageMetric(label: String, counts: UsageTokenCounts) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(Nebula.prose(.caption, weight: .medium))
                .foregroundStyle(theme.muted)
            Text(formatCompactTokens(counts.totalTokens))
                .font(Nebula.mono(13, relativeTo: .callout, weight: .bold))
                .foregroundStyle(theme.star)
            Text(String(format: "~$%.2f", counts.estimatedCostUSD))
                .font(Nebula.mono(11, relativeTo: .caption2, weight: .regular))
                .foregroundStyle(theme.muted)
        }
    }

    private func mcpInventoryCard(profile: Profile, inventory: MCPInventory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("MCP Servers & Extensions", systemImage: "puzzlepiece.extension")
                    .font(Nebula.prose(.callout, weight: .semibold))
                Spacer()
                Button("Copy from another profile…") {
                    mcpCopyTarget = profile
                }
                .buttonStyle(.borderless)
                .font(Nebula.prose(.caption, weight: .semibold))
                .foregroundStyle(theme.accentText)
            }
            if inventory.isEmpty {
                Text("No MCP servers or Desktop Extensions configured yet.")
                    .font(Nebula.prose(.caption))
                    .foregroundStyle(theme.muted)
            } else {
                if !inventory.servers.isEmpty {
                    Text("\(inventory.servers.count) MCP server\(inventory.servers.count == 1 ? "" : "s"): \(inventory.servers.map(\.name).joined(separator: ", "))")
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.star)
                        .lineLimit(2)
                }
                if !inventory.extensions.isEmpty {
                    Text("\(inventory.extensions.count) Desktop Extension\(inventory.extensions.count == 1 ? "" : "s"): \(inventory.extensions.map(\.id).joined(separator: ", "))")
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.muted)
                        .lineLimit(2)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.void, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
    }

    private func setupGuideCard(_ profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    setupGuideExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: setupGuideExpanded ? "chevron.down" : "chevron.right")
                            .font(Nebula.prose(.caption, weight: .semibold))
                        Label(AppCopy.setupGuideTitle, systemImage: "book")
                            .font(Nebula.prose(.callout, weight: .semibold))
                    }
                    .foregroundStyle(theme.star)
                }
                .buttonStyle(.borderless)
                Spacer()
                Button(AppCopy.hideSetupGuide) {
                    setupGuideDismissed = true
                }
                .buttonStyle(.borderless)
                .font(Nebula.prose(.caption, weight: .semibold))
                .foregroundStyle(theme.accentText)
            }

            if setupGuideExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    ProfileInfoCard(
                        title: profile.isMain ? "Regular Claude App" : "Set up this account",
                        symbol: "person.crop.circle",
                        text: profile.isMain
                            ? "This opens or focuses your normal Claude instance, with your existing login, conversations, and Cowork sessions."
                            : "Open Claude and sign in to the account you want here. Use Sign-In Relay for Google/SSO browser callbacks, or email-code sign-in.",
                        note: profile.isMain
                            ? "No separate data folder or new sign-in is needed."
                            : "This profile starts fresh. Your existing Claude account stays in its original app."
                    )
                    if !model.discoveredImportFolders.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.badge.plus")
                                .foregroundStyle(theme.accentText)
                                .accessibilityHidden(true)
                            Text("Detected \(model.discoveredImportFolders.count) existing Claude-* folder\(model.discoveredImportFolders.count == 1 ? "" : "s") in Application Support.")
                                .font(Nebula.prose(.caption))
                                .foregroundStyle(theme.star)
                            Spacer()
                            Button("Import…") { showImportSheet = true }
                                .buttonStyle(NebulaButtonStyle())
                        }
                        .padding(10)
                        .background(theme.deck, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
                        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
                    }
                    Text(AppCopy.launcherNote)
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.muted)
                }
                .padding(.top, 4)
            }
        }
        .padding(12)
        .background(theme.void, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
    }

    // MARK: - Searchable, Reorderable Roster Drawer

    private var drawer: some View {
        let activeOrder = Dictionary(uniqueKeysWithValues: model.activeProfiles.enumerated().map { ($0.element.id, $0.offset + 1) })
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(AppCopy.profilesHeading)
                    .font(Nebula.prose(.caption, weight: .semibold))
                    .foregroundStyle(theme.muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    model.filterRunningOnly.toggle()
                } label: {
                    Text("Running")
                        .font(Nebula.mono(11, relativeTo: .caption2, weight: .bold))
                        .foregroundStyle(model.filterRunningOnly ? theme.mintInk : theme.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(model.filterRunningOnly ? theme.mint : theme.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(model.filterRunningOnly ? theme.mintBorder : theme.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.filterRunningOnly ? .isSelected : [])
            }
            .padding(.top, 14)
            .padding(.horizontal, 14)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(theme.muted)
                    .font(Nebula.prose(.caption))
                    .accessibilityHidden(true)
                TextField(AppCopy.searchProfiles, text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(Nebula.prose(.callout))
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(theme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(theme.void, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusSmall).strokeBorder(theme.line, lineWidth: 1))
            .padding(.horizontal, 12)

            List(selection: $model.selected) {
                ForEach(model.filteredProfiles) { profile in
                    let core = profileCoreState(profile, model: model)
                    let isSelected = model.selected == profile.id
                    let isStale = model.staleProfiles.contains(profile.id)
                    let slot = activeOrder[profile.id]
                    let todayTokens = model.usageSummaries[profile.id]?.today.totalTokens ?? 0

                    HStack(spacing: 10) {
                        ProfileBadge(profile: profile, size: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text(profile.name)
                                    .font(Nebula.prose(.callout, weight: .semibold))
                                    .foregroundStyle(theme.star)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if let slot, slot <= 9 {
                                    Text("⌘\(slot)")
                                        .font(Nebula.mono(11, relativeTo: .caption2, weight: .regular))
                                        .foregroundStyle(theme.muted)
                                        .accessibilityHidden(true)
                                }
                            }
                            HStack(spacing: 6) {
                                Text(profile.isMain ? AppCopy.mainProfileSubtitle : AppCopy.separateProfileSubtitle)
                                    .font(Nebula.prose(.caption))
                                    .foregroundStyle(theme.muted)
                                if todayTokens > 0 {
                                    Text("· \(formatCompactTokens(todayTokens))")
                                        .font(Nebula.mono(11, relativeTo: .caption2, weight: .regular))
                                        .foregroundStyle(theme.muted)
                                }
                            }
                            HStack(spacing: 4) {
                                NebulaChip(
                                    text: core.chip,
                                    tone: profileChipTone(for: core),
                                    accessibilityText: core.accessibilityStatusLabel,
                                    showsDot: true
                                )
                                if isStale {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                        .foregroundStyle(theme.warning)
                                        .accessibilityLabel(AppCopy.updateAvailable)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isSelected ? theme.selectedRow : theme.clear, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium))
                    .overlay(
                        RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium)
                            .strokeBorder(isSelected ? theme.selectedRowOutline : theme.clear, lineWidth: isSelected ? NebulaMetrics.strokeFocused : NebulaMetrics.strokeHairline)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium))
                    .onTapGesture(count: 2) {
                        model.selected = profile.id
                        model.open(profile)
                    }
                    .contextMenu {
                        if !profile.archived {
                            Button(model.running.contains(profile.id) ? AppCopy.focusClaude : AppCopy.openClaude) {
                                model.open(profile)
                            }
                            .disabled(!model.canOpen(profile))
                            if model.running.contains(profile.id) {
                                Button(AppCopy.quitClaude) { model.quit(profile) }
                                    .disabled(!model.canQuit(profile))
                            }
                            Divider()
                            Button(AppCopy.editProfile) {
                                editingProfile = profile
                                editing = true
                            }
                            Button(AppCopy.duplicateProfile) { duplicateSource = profile }
                            if !model.isFiltering {
                                Divider()
                                Button(AppCopy.moveProfileUp) { model.moveProfile(profile, direction: -1) }
                                Button(AppCopy.moveProfileDown) { model.moveProfile(profile, direction: 1) }
                            }
                            if !profile.isMain {
                                Divider()
                                Button(AppCopy.archiveAction) { archiveCandidate = profile }
                                Button(AppCopy.moveToTrash, role: .destructive) { trashCandidate = profile }
                                    .disabled(model.running.contains(profile.id))
                            }
                        } else {
                            Button(AppCopy.restoreProfile) { model.archive(profile) }
                            if !profile.isMain {
                                Button(AppCopy.moveToTrash, role: .destructive) { trashCandidate = profile }
                            }
                        }
                    }
                    .tag(profile.id)
                    .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                    .listRowBackground(theme.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(profile.name), \(profile.isMain ? AppCopy.mainProfileSubtitle : AppCopy.separateProfileSubtitle), \(core.accessibilityStatusLabel)\(isStale ? ", update available" : "")")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
                .onMove(perform: model.isFiltering ? nil : { source, dest in
                    model.reorderProfiles(fromOffsets: source, toOffset: dest)
                })
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible)
            .focused($sidebarFocused)

            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(theme.line).frame(height: 1)
                Toggle(AppCopy.showArchived, isOn: $model.showArchived)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .frame(width: 264)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(theme.deck)
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.line).frame(width: 1)
        }
    }
}

private struct ProfileInfoCard: View {
    let title: String
    let symbol: String
    let text: String
    let note: String

    @Environment(\.nebulaTheme) private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(Nebula.prose(.callout, weight: .medium))
                .foregroundStyle(theme.accentText)
                .frame(width: 30, height: 30)
                .background(theme.accentSubtleSurface, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Nebula.prose(.callout, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(text)
                    .font(Nebula.prose(.caption))
                    .lineSpacing(3)
                    .foregroundStyle(theme.star)
                Text(note)
                    .font(Nebula.prose(.caption))
                    .foregroundStyle(theme.muted)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.deck, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
        .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
    }
}

/// Non-blocking profile badge that reads the memory cache synchronously and renders misses off the main thread.
struct ProfileBadge: View {
    let profile: Profile
    let size: CGFloat

    @State private var loadedImage: NSImage?

    private var pixelSize: Int { max(32, Int(size * 2)) }
    private var cacheKey: String {
        "\(profile.id.uuidString)|\(profile.name)|\(profile.color.rawValue)|\(profile.iconText ?? "")|\(profile.resolvedIconPosition.rawValue)|\(profile.iconImageToken ?? "")|\(pixelSize)"
    }

    var body: some View {
        let img = loadedImage ?? ProfileArtwork.cachedBadgeImageIfPresent(for: profile, store: ProfilesModel.shared.store, size: pixelSize)
        Group {
            if let img {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            } else {
                RoundedRectangle(cornerRadius: size * 0.28)
                    .fill(Color(nsColor: ProfileArtwork.color(profile.color)).gradient)
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
        .task(id: cacheKey) {
            if let hit = ProfileArtwork.cachedBadgeImageIfPresent(for: profile, store: ProfilesModel.shared.store, size: pixelSize) {
                loadedImage = hit
                return
            }
            let rendered = await ProfileArtwork.loadCachedBadgeImage(for: profile, store: ProfilesModel.shared.store, size: pixelSize)
            if !Task.isCancelled {
                loadedImage = rendered
            }
        }
    }
}

private extension IconTextPosition {
    var accessibilityName: String {
        switch self {
        case .topLeft: return "Top left"
        case .top: return "Top center"
        case .topRight: return "Top right"
        case .left: return "Middle left"
        case .center: return "Center"
        case .right: return "Middle right"
        case .bottomLeft: return "Bottom left"
        case .bottom: return "Bottom center"
        case .bottomRight: return "Bottom right"
        }
    }
}

// MARK: - Native Settings Scene (Cmd+,)

private struct SettingsView: View {
    @ObservedObject var model: ProfilesModel

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
            claudeUpdatesTab
                .tabItem { Label("Claude & Updates", systemImage: "arrow.triangle.2.circlepath") }
            shortcutsTab
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            relayTab
                .tabItem { Label("Sign-In Relay", systemImage: "arrow.triangle.branch") }
        }
        .frame(width: 480, height: 340)
        .nebulaRootSurface()
    }

    private var generalTab: some View {
        Form {
            Toggle(AppCopy.launchAtLogin, isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            if model.launchAtLoginRequiresApproval {
                Button(AppCopy.openLoginItemsSettings) { model.openLoginItemsSettings() }
            }
            Toggle(AppCopy.quitProfilesWithApp, isOn: $model.quitProfilesWithApp)
            Toggle(AppCopy.showActiveProfileInMenuBar, isOn: $model.showActiveProfileInMenuBar)
            Toggle(AppCopy.notificationRouting, isOn: $model.notificationRoutingEnabled)
            Divider()
            HStack {
                Button(AppCopy.installCLI) { model.installCLI() }
                Spacer()
                Button(AppCopy.uninstallApp, role: .destructive) {
                    model.requestUninstallSheet = true
                    WindowCoordinator.shared.showProfilesWindow()
                }
            }
        }
        .padding(20)
    }

    private var claudeUpdatesTab: some View {
        Form {
            LabeledContent("Claude Desktop") {
                Text(ClaudeLauncher.resolvedAppURL(store: model.store).path)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Button(AppCopy.locateClaude) { model.locateClaudeApp() }
                if model.customClaudePath != nil {
                    Button(AppCopy.resetClaudePath) { model.resetClaudeAppPath() }
                }
            }
            Divider()
            Picker("POLR Switch updates", selection: $model.updateMode) {
                ForEach(UpdateMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            Button(model.checkingForAppUpdate ? "Checking..." : AppCopy.checkForUpdates) {
                model.checkForAppUpdates(userInitiated: true)
            }
            .disabled(model.checkingForAppUpdate)
        }
        .padding(20)
    }

    private var shortcutsTab: some View {
        Form {
            Toggle("Enable global shortcuts (⌃⌥⌘M / ⌃⌥1–9)", isOn: $model.globalHotKeysEnabled)
            Text("Per-profile shortcuts can be recorded inside each profile's Edit sheet.")
                .font(Nebula.prose(.caption))
                .foregroundStyle(.secondary)
        }
        .padding(20)
    }

    private var relayTab: some View {
        Form {
            Toggle("Persistent Sign-In Relay (claude://)", isOn: Binding(
                get: { model.persistentRelayEnabled },
                set: { model.setPersistentRelay($0) }
            ))
            LabeledContent("Default claude:// handler") {
                Text(model.isRelayDefaultHandler ? "POLR Switch" : "Claude Desktop")
            }
            Text("When enabled, browser OAuth callbacks route to your armed or running profile instead of always opening Main.")
                .font(Nebula.prose(.caption))
                .foregroundStyle(.secondary)
        }
        .padding(20)
    }
}

// MARK: - Profile Editor Sheet

struct ProfileEditor: View {
    @ObservedObject var model: ProfilesModel
    let profile: Profile?
    var onSelectMCPCopy: ((Profile) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme
    @FocusState private var nameFieldFocused: Bool

    @State private var name: String
    @State private var color: ProfileColor
    @State private var showText: Bool
    @State private var customText: String
    @State private var textPosition: IconTextPosition
    @State private var existingBackgroundImage: NSImage?
    @State private var pendingImageUpdate: IconImageUpdate = .keep
    @State private var pendingPreviewImage: NSImage?
    @State private var previewImageRevision = 0
    @State private var memoizedPreviewImage: NSImage?
    @State private var createLauncher = true
    @State private var openAtStartup: Bool
    @State private var claudeCodeIsolation: ClaudeCodeIsolation
    @State private var shortcut: ProfileShortcut?
    @State private var isRecordingShortcut = false
    @State private var shortcutMonitor: Any?
    @State private var openMCPCopyAfterSave = false
    @State private var hasAttemptedValidation = false
    @State private var confirmDiscard = false
    @State private var isLoadingImage = false
    @State private var error: String?

    init(model: ProfilesModel, profile: Profile?, onSelectMCPCopy: ((Profile) -> Void)? = nil) {
        self.model = model
        self.profile = profile
        self.onSelectMCPCopy = onSelectMCPCopy
        _name = State(initialValue: profile?.name ?? "")
        _color = State(initialValue: profile?.color ?? .blue)
        _showText = State(initialValue: profile?.iconText != "")
        _customText = State(initialValue: profile?.iconText ?? "")
        _textPosition = State(initialValue: profile?.resolvedIconPosition ?? .center)
        _openAtStartup = State(initialValue: profile?.shouldOpenAtStartup ?? false)
        _claudeCodeIsolation = State(initialValue: profile?.resolvedClaudeCodeIsolation ?? .shared)
        _shortcut = State(initialValue: profile?.shortcut)
        let cached = profile.flatMap { ProfileArtwork.cachedBackgroundImageIfPresent(for: $0, store: model.store) }
        _existingBackgroundImage = State(initialValue: cached)
    }

    private var isMainProfile: Bool { profile?.isMain == true }

    private var isDirty: Bool {
        if let profile {
            let trimmedCustom = customText.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextIconText: String? = showText ? (trimmedCustom.isEmpty ? nil : trimmedCustom) : ""
            let imageDirty: Bool = {
                switch pendingImageUpdate {
                case .keep: return false
                case .set, .remove: return true
                }
            }()
            return name != profile.name
                || color != profile.color
                || nextIconText != profile.iconText
                || textPosition != profile.resolvedIconPosition
                || openAtStartup != profile.shouldOpenAtStartup
                || claudeCodeIsolation != profile.resolvedClaudeCodeIsolation
                || shortcut != profile.shortcut
                || imageDirty
        }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingPreviewImage != nil || shortcut != nil
    }

    private var previewBackgroundImage: NSImage? {
        switch pendingImageUpdate {
        case .keep: return existingBackgroundImage
        case .set: return pendingPreviewImage
        case .remove: return nil
        }
    }

    private var hasBackgroundImage: Bool { previewBackgroundImage != nil }

    private var previewText: String {
        guard showText else { return "" }
        let trimmed = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(6)) }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmedName.prefix(1)).uppercased()
    }

    private var liveNameValidationError: String? {
        validateProfileName(name, excluding: profile?.id, in: model.profiles)
    }

    private var previewKey: String {
        "\(previewText)|\(textPosition.rawValue)|\(color.rawValue)|\(previewImageRevision)"
    }

    private func rebuildPreview() {
        if isMainProfile {
            memoizedPreviewImage = NSWorkspace.shared.icon(forFile: ClaudeLauncher.resolvedAppURL(store: model.store).path)
            return
        }
        memoizedPreviewImage = ProfileArtwork.image(
            text: previewText,
            position: textPosition,
            color: color,
            backgroundImage: previewBackgroundImage,
            size: 192
        )
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.title = "Choose icon background image"
        panel.prompt = "Choose"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isLoadingImage = true
        Task.detached(priority: .userInitiated) {
            do {
                let normalized = try ProfileArtwork.normalizedBackground(from: url)
                await MainActor.run {
                    self.pendingImageUpdate = .set(normalized.pngData)
                    self.pendingPreviewImage = normalized.image
                    self.previewImageRevision += 1
                    self.error = nil
                    self.isLoadingImage = false
                }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    self.isLoadingImage = false
                }
            }
        }
    }

    private func startRecordingShortcut() {
        stopRecordingShortcut()
        isRecordingShortcut = true
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape cancels recording
                stopRecordingShortcut()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            var carbonModifiers: UInt32 = 0
            if flags.contains(.command) { carbonModifiers |= 256 }
            if flags.contains(.shift) { carbonModifiers |= 512 }
            if flags.contains(.option) { carbonModifiers |= 2048 }
            if flags.contains(.control) { carbonModifiers |= 4096 }
            guard carbonModifiers != 0 else { return nil }

            let keyCode = UInt32(event.keyCode)
            if GlobalHotKeyManager.isReservedShortcut(keyCode: keyCode, modifiers: carbonModifiers) {
                error = "That shortcut is reserved by macOS or POLR Switch. Choose another combination."
                stopRecordingShortcut()
                return nil
            }
            let keyLabel = (event.charactersIgnoringModifiers ?? "").uppercased()
            guard !keyLabel.isEmpty else { return nil }
            var display = ""
            if flags.contains(.control) { display += "⌃" }
            if flags.contains(.option) { display += "⌥" }
            if flags.contains(.shift) { display += "⇧" }
            if flags.contains(.command) { display += "⌘" }
            display += keyLabel
            shortcut = ProfileShortcut(keyCode: keyCode, modifiers: carbonModifiers, displayLabel: display)
            error = nil
            stopRecordingShortcut()
            return nil
        }
    }

    private func stopRecordingShortcut() {
        isRecordingShortcut = false
        if let monitor = shortcutMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutMonitor = nil
        }
    }

    private func requestDismiss() {
        stopRecordingShortcut()
        if isDirty {
            confirmDiscard = true
        } else {
            dismiss()
        }
    }

    var body: some View {
        NebulaSheetScaffold(
            title: profile == nil ? AppCopy.newProfile : AppCopy.editProfile,
            systemImage: "person.crop.square",
            width: 470,
            maxContentHeight: 480
        ) {
            // Reserved 88x88 icon slot + Name field
            HStack(alignment: .top, spacing: 16) {
                Group {
                    if let preview = memoizedPreviewImage {
                        Image(nsImage: preview)
                            .resizable()
                            .interpolation(.high)
                    } else {
                        RoundedRectangle(cornerRadius: 20)
                            .fill(theme.card)
                    }
                }
                .frame(width: 88, height: 88)
                .accessibilityLabel(isMainProfile ? "Main Claude Desktop icon" : "Profile icon preview: \(color.rawValue) background, text \(previewText.isEmpty ? "none" : previewText), position \(textPosition.accessibilityName)")

                VStack(alignment: .leading, spacing: 6) {
                    Text("Name")
                        .font(Nebula.prose(.caption, weight: .semibold))
                        .foregroundStyle(theme.muted)
                    TextField("Profile name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .focused($nameFieldFocused)
                        .onChange(of: name) { _, _ in
                            hasAttemptedValidation = true
                        }
                    if hasAttemptedValidation, let validationError = liveNameValidationError {
                        Text(validationError)
                            .font(Nebula.prose(.caption))
                            .foregroundStyle(theme.danger)
                    }
                }
            }

            if isMainProfile {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(theme.muted)
                        .accessibilityHidden(true)
                    Text(AppCopy.mainIconLockedNote)
                        .font(Nebula.prose(.callout))
                        .foregroundStyle(theme.muted)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.card, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium))
                .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium).strokeBorder(theme.line, lineWidth: 1))
            } else {
                // Background color swatches
                VStack(alignment: .leading, spacing: 10) {
                    Text("Background color")
                        .font(Nebula.prose(.caption, weight: .semibold))
                        .foregroundStyle(theme.muted)
                    HStack(spacing: 10) {
                        ForEach(ProfileColor.allCases, id: \.self) { item in
                            let selected = color == item
                            Button {
                                color = item
                            } label: {
                                VStack(spacing: 6) {
                                    Circle()
                                        .fill(Color(nsColor: ProfileArtwork.color(item)))
                                        .frame(width: 24, height: 24)
                                        .overlay(Circle().strokeBorder(theme.onRose, lineWidth: selected ? 2 : 0))
                                    Text(item.rawValue)
                                        .font(Nebula.prose(.caption, weight: selected ? .semibold : .regular))
                                        .foregroundStyle(theme.star)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(selected ? theme.card : theme.deck, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium))
                                .overlay(
                                    RoundedRectangle(cornerRadius: NebulaMetrics.radiusMedium)
                                        .strokeBorder(selected ? theme.focusRing : theme.line, lineWidth: selected ? 2 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.rawValue) color")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    HStack(spacing: 10) {
                        Button(isLoadingImage ? "Loading…" : "Choose Image…") { chooseImage() }
                            .buttonStyle(NebulaButtonStyle())
                            .disabled(isLoadingImage)
                        if hasBackgroundImage {
                            Button("Remove Image") {
                                pendingImageUpdate = .remove
                                pendingPreviewImage = nil
                                previewImageRevision += 1
                            }
                            .buttonStyle(NebulaButtonStyle(role: .destructive))
                        }
                        Spacer(minLength: 0)
                    }
                    Text("Transparent PNG logos show the selected color behind them.")
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.muted)
                }

                // Icon label
                VStack(alignment: .leading, spacing: 10) {
                    Text("Icon label")
                        .font(Nebula.prose(.caption, weight: .semibold))
                        .foregroundStyle(theme.muted)
                    Toggle("Show text on icon", isOn: $showText)
                    if showText {
                        HStack(spacing: 8) {
                            TextField("Auto (first letter)", text: $customText)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: customText) { _, newValue in
                                    if newValue.count > 6 {
                                        customText = String(newValue.prefix(6))
                                    }
                                }
                            Text("\(customText.count)/6")
                                .font(Nebula.mono(11, relativeTo: .caption2).monospacedDigit())
                                .foregroundStyle(theme.muted)
                                .frame(width: 34, alignment: .trailing)
                        }
                        HStack(alignment: .center, spacing: 12) {
                            Text("Text position")
                                .font(Nebula.prose(.callout))
                                .foregroundStyle(theme.muted)
                            Spacer(minLength: 0)
                            IconPositionGrid(selection: $textPosition)
                        }
                    }
                }
            }

            // Global Shortcut Recorder
            VStack(alignment: .leading, spacing: 8) {
                Text("Global shortcut")
                    .font(Nebula.prose(.caption, weight: .semibold))
                    .foregroundStyle(theme.muted)
                HStack(spacing: 10) {
                    Button(isRecordingShortcut ? "Press keys… (Esc to cancel)" : (shortcut?.displayLabel ?? "Record Shortcut")) {
                        if isRecordingShortcut {
                            stopRecordingShortcut()
                        } else {
                            startRecordingShortcut()
                        }
                    }
                    .buttonStyle(NebulaButtonStyle())
                    if shortcut != nil {
                        Button("Clear") {
                            shortcut = nil
                        }
                        .buttonStyle(NebulaButtonStyle())
                    }
                    Spacer()
                }
            }

            // Startup & Claude Code Isolation
            VStack(alignment: .leading, spacing: 10) {
                Text("Startup & options")
                    .font(Nebula.prose(.caption, weight: .semibold))
                    .foregroundStyle(theme.muted)
                Toggle(AppCopy.openWhenStarts, isOn: $openAtStartup)

                if !isMainProfile {
                    Picker(AppCopy.claudeCodeIsolationTitle, selection: $claudeCodeIsolation) {
                        Text(AppCopy.claudeCodeSharedLabel).tag(ClaudeCodeIsolation.shared)
                        Text(AppCopy.claudeCodeIsolatedLabel).tag(ClaudeCodeIsolation.isolated)
                    }
                    Text(claudeCodeIsolation == .isolated
                         ? "Sets CLAUDE_CONFIG_DIR to this profile's isolated folder so Claude Code sessions and auth stay separate."
                         : "Shares your default ~/.claude directory across profiles.")
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.muted)
                }

                if profile == nil {
                    Toggle("Create Dock launcher in ~/Applications", isOn: $createLauncher)
                    if !model.activeProfiles.isEmpty {
                        Toggle("Select MCP servers & extensions to copy after saving", isOn: $openMCPCopyAfterSave)
                    }
                }
            }

            if let error {
                Text(error)
                    .foregroundStyle(theme.danger)
                    .font(Nebula.prose(.callout))
            }
        } footer: {
            Spacer()
            Button("Cancel") { requestDismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
            Button("Save") {
                hasAttemptedValidation = true
                guard liveNameValidationError == nil else { return }
                stopRecordingShortcut()
                let trimmedCustom = customText.trimmingCharacters(in: .whitespacesAndNewlines)
                let iconText: String? = showText ? (trimmedCustom.isEmpty ? nil : trimmedCustom) : ""
                let iconUpdate = ProfileIconUpdate(
                    text: iconText,
                    position: textPosition,
                    image: pendingImageUpdate
                )
                if let saved = model.save(
                    profile,
                    name: name,
                    color: color,
                    icon: iconUpdate,
                    openAtStartup: openAtStartup,
                    shortcut: .some(shortcut),
                    claudeCodeIsolation: isMainProfile ? nil : claudeCodeIsolation
                ) {
                    dismiss()
                    if profile == nil && createLauncher {
                        let defaultURL = model.defaultLauncherURL(for: saved)
                        if LauncherBundle.canReplace(at: defaultURL, forProfileID: saved.id) {
                            model.export(saved, to: defaultURL, revealInFinder: false)
                        } else {
                            model.export(saved, revealInFinder: true)
                        }
                    }
                    if profile == nil && openMCPCopyAfterSave {
                        onSelectMCPCopy?(saved)
                    }
                } else {
                    error = model.presentedError?.summary ?? "Could not save profile."
                    model.presentedError = nil
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(NebulaButtonStyle(role: .prominent))
            .disabled(hasAttemptedValidation && liveNameValidationError != nil)
        }
        .onAppear {
            rebuildPreview()
            nameFieldFocused = true
        }
        .task {
            if let profile, !profile.isMain, existingBackgroundImage == nil {
                let loaded = await ProfileArtwork.loadCachedBackgroundImage(for: profile, store: model.store)
                if !Task.isCancelled, let loaded {
                    existingBackgroundImage = loaded
                    previewImageRevision += 1
                }
            }
        }
        .onChange(of: previewKey) { _, _ in rebuildPreview() }
        .onDisappear { stopRecordingShortcut() }
        .confirmationDialog("Discard unsaved changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

private struct IconPositionGrid: View {
    @Binding var selection: IconTextPosition
    @Environment(\.nebulaTheme) private var theme

    private let rows: [[IconTextPosition]] = [
        [.topLeft, .top, .topRight],
        [.left, .center, .right],
        [.bottomLeft, .bottom, .bottomRight]
    ]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(0..<rows.count, id: \.self) { rowIndex in
                HStack(spacing: 4) {
                    ForEach(rows[rowIndex], id: \.self) { position in
                        IconPositionCell(position: position, selected: selection == position, theme: theme) {
                            selection = position
                        }
                    }
                }
            }
        }
        .padding(6)
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.controlBorder, lineWidth: 1))
    }
}

private struct IconPositionCell: View {
    let position: IconTextPosition
    let selected: Bool
    let theme: NebulaTheme
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 4)
                .fill(selected ? theme.accentFill : (hovered ? theme.hoverSurface : theme.controlSurface))
                .frame(width: 28, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder((selected || hovered || isFocused) ? theme.focusRing : theme.controlBorder, lineWidth: isFocused ? 2 : 1)
                )
                .overlay {
                    Circle()
                        .fill(selected ? theme.onRose : theme.controlMuted)
                        .frame(width: 5, height: 5)
                }
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovered = $0 }
        .help(position.accessibilityName)
        .accessibilityLabel(position.accessibilityName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Selective MCP & Desktop Extensions Copy Sheet

private struct MCPCopySheet: View {
    @ObservedObject var model: ProfilesModel
    let targetProfile: Profile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme

    @State private var sourceID: UUID?
    @State private var mode: MCPCopyMode = .merge
    @State private var sourceInventory: MCPInventory = .empty
    @State private var targetInventory: MCPInventory = .empty
    @State private var selectedServers: Set<String> = []
    @State private var selectedExtensions: Set<String> = []
    @State private var isCopying = false
    @State private var errorMessage: String?

    private var eligibleSources: [Profile] {
        model.activeProfiles.filter { $0.id != targetProfile.id }
    }

    private var targetServerNames: Set<String> {
        Set(targetInventory.servers.map(\.name))
    }

    private var hasSelectedCredentials: Bool {
        sourceInventory.servers.contains { selectedServers.contains($0.name) && $0.hasCredentials }
    }

    private var hasSelection: Bool {
        !selectedServers.isEmpty || !selectedExtensions.isEmpty
    }

    private func loadInventories() {
        targetInventory = model.store.mcpInventory(for: targetProfile)
        if let sourceID, let source = eligibleSources.first(where: { $0.id == sourceID }) {
            sourceInventory = model.store.mcpInventory(for: source)
            selectedServers = Set(sourceInventory.servers.map(\.name))
            selectedExtensions = []
        } else {
            sourceInventory = .empty
            selectedServers = []
            selectedExtensions = []
        }
    }

    private func performCopy(quitFirst: Bool) {
        guard let sourceID, let source = eligibleSources.first(where: { $0.id == sourceID }) else { return }
        isCopying = true
        errorMessage = nil
        Task {
            defer { isCopying = false }
            do {
                _ = try await model.copyMCPAndExtensions(
                    from: source,
                    to: targetProfile,
                    mode: mode,
                    selectedServers: selectedServers,
                    selectedExtensions: selectedExtensions,
                    quitTargetFirst: quitFirst
                )
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    var body: some View {
        NebulaSheetScaffold(
            title: "Copy MCP & Extensions to \(targetProfile.name)",
            systemImage: "doc.on.doc",
            width: 500,
            maxContentHeight: 480
        ) {
            if eligibleSources.isEmpty {
                Text("Add another active profile before copying MCP servers or Desktop Extensions.")
                    .foregroundStyle(theme.muted)
            } else {
                Picker("Source profile", selection: $sourceID) {
                    ForEach(eligibleSources) { source in
                        Text(source.name).tag(Optional(source.id))
                    }
                }
                .onChange(of: sourceID) { _, _ in loadInventories() }

                Picker("Mode", selection: $mode) {
                    ForEach(MCPCopyMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                Text(mode == .merge
                     ? "Merge adds or updates selected MCP servers while keeping target-only servers and other settings."
                     : "Replace overwrites the mcpServers block with only the selected servers while keeping other settings.")
                    .font(Nebula.prose(.caption))
                    .foregroundStyle(theme.muted)

                if !sourceInventory.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("MCP Servers (\(selectedServers.count)/\(sourceInventory.servers.count))")
                                .font(Nebula.prose(.caption, weight: .semibold))
                                .foregroundStyle(theme.muted)
                            Spacer()
                            Button("All") { selectedServers = Set(sourceInventory.servers.map(\.name)) }
                                .buttonStyle(.borderless)
                                .font(Nebula.prose(.caption, weight: .semibold))
                            Button("None") { selectedServers = [] }
                                .buttonStyle(.borderless)
                                .font(Nebula.prose(.caption, weight: .semibold))
                        }
                        ForEach(sourceInventory.servers) { server in
                            let isConflict = targetServerNames.contains(server.name)
                            Toggle(isOn: Binding(
                                get: { selectedServers.contains(server.name) },
                                set: { if $0 { selectedServers.insert(server.name) } else { selectedServers.remove(server.name) } }
                            )) {
                                HStack(spacing: 6) {
                                    Text(server.name)
                                        .font(Nebula.prose(.callout, weight: .medium))
                                    if server.hasCredentials {
                                        NebulaChip(text: "Env/Keys", tone: .warning)
                                    }
                                    if isConflict {
                                        NebulaChip(text: "Exists", tone: .offline)
                                    }
                                }
                            }
                        }
                    }
                }

                if !sourceInventory.extensions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Desktop Extensions (\(selectedExtensions.count)/\(sourceInventory.extensions.count))")
                                .font(Nebula.prose(.caption, weight: .semibold))
                                .foregroundStyle(theme.muted)
                            Spacer()
                            Button("All") { selectedExtensions = Set(sourceInventory.extensions.map(\.id)) }
                                .buttonStyle(.borderless)
                                .font(Nebula.prose(.caption, weight: .semibold))
                            Button("None") { selectedExtensions = [] }
                                .buttonStyle(.borderless)
                                .font(Nebula.prose(.caption, weight: .semibold))
                        }
                        ForEach(sourceInventory.extensions) { ext in
                            Toggle(isOn: Binding(
                                get: { selectedExtensions.contains(ext.id) },
                                set: { if $0 { selectedExtensions.insert(ext.id) } else { selectedExtensions.remove(ext.id) } }
                            )) {
                                Text(ext.id)
                                    .font(Nebula.prose(.callout, weight: .medium))
                            }
                        }
                    }
                }

                if sourceInventory.isEmpty {
                    Text("The selected source profile has no MCP servers or Desktop Extensions to copy.")
                        .font(Nebula.prose(.caption))
                        .foregroundStyle(theme.muted)
                }

                if hasSelectedCredentials {
                    Text("One or more selected MCP servers include environment variables or API keys that will be copied into \(targetProfile.name).")
                        .font(Nebula.prose(.caption, weight: .medium))
                        .foregroundStyle(theme.warning)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.warningSurface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.warningBorder, lineWidth: 1))
                }

                if model.running.contains(targetProfile.id) {
                    Text("\(targetProfile.name) is currently running. Use Quit & Copy so Claude doesn't overwrite the file on exit.")
                        .font(Nebula.prose(.caption, weight: .medium))
                        .foregroundStyle(theme.warning)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.warningSurface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.warningBorder, lineWidth: 1))
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(Nebula.prose(.callout))
                    .foregroundStyle(theme.danger)
            }
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
            if model.running.contains(targetProfile.id) {
                Button(isCopying ? "Copying…" : "Quit & Copy") {
                    performCopy(quitFirst: true)
                }
                .buttonStyle(NebulaButtonStyle(role: .prominent))
                .disabled(sourceID == nil || !hasSelection || isCopying)
            } else {
                Button(isCopying ? "Copying…" : "Copy Selected") {
                    performCopy(quitFirst: false)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(NebulaButtonStyle(role: .prominent))
                .disabled(sourceID == nil || !hasSelection || isCopying)
            }
        }
        .onAppear {
            sourceID = eligibleSources.first?.id
            loadInventories()
        }
    }
}

// MARK: - Relay Picker Sheet

private struct RelayPickerSheet: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.nebulaTheme) private var theme

    var body: some View {
        NebulaSheetScaffold(
            title: "Choose profile for sign-in callback",
            systemImage: "arrow.triangle.branch",
            width: 420,
            maxContentHeight: 380
        ) {
            if let url = model.pendingRelayURL {
                Text("Select which running Claude profile should receive \(ClaudeRelayRouter.redactedURLDescription(url)).")
                    .font(Nebula.prose(.callout))
                    .foregroundStyle(theme.muted)
            }
            VStack(spacing: 8) {
                ForEach(model.pendingRelayCandidates) { profile in
                    Button {
                        model.forwardPendingRelay(to: profile)
                    } label: {
                        HStack(spacing: 10) {
                            ProfileBadge(profile: profile, size: 28)
                            Text(profile.name)
                                .font(Nebula.prose(.callout, weight: .semibold))
                            Spacer()
                            Image(systemName: "arrow.right")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(NebulaButtonStyle())
                }
            }
        } footer: {
            Spacer()
            Button("Cancel") { model.cancelPendingRelay() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
        }
    }
}

// MARK: - Error Recovery Sheet

private struct ErrorRecoverySheet: View {
    @ObservedObject var model: ProfilesModel
    let presented: PresentedError
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme
    @State private var showDetails = false

    var body: some View {
        NebulaSheetScaffold(
            title: presented.title,
            systemImage: "exclamationmark.triangle.fill",
            width: 460,
            maxContentHeight: 380
        ) {
            Text(presented.summary)
                .font(Nebula.prose(.body))
                .foregroundStyle(theme.star)

            if let details = presented.technicalDetails {
                DisclosureGroup("Technical details", isExpanded: $showDetails) {
                    Text(details)
                        .font(Nebula.mono(11, relativeTo: .caption2))
                        .foregroundStyle(theme.muted)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.deck, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        } footer: {
            if presented.recoveryActions.contains(.copyDetails) {
                Button("Copy Details") { model.copyErrorDetails(presented) }
                    .buttonStyle(NebulaButtonStyle())
            } else {
                Button(AppCopy.copyDiagnostics) { model.copyDiagnostics() }
                    .buttonStyle(NebulaButtonStyle())
            }
            Spacer()
            if presented.recoveryActions.contains(.restoreBackup) && model.hasValidBackup {
                Button(AppCopy.restoreBackup) {
                    dismiss()
                    model.restoreLatestBackup()
                }
                .buttonStyle(NebulaButtonStyle(role: .prominent))
            }
            if let releaseURL = presented.releasePageURL, presented.recoveryActions.contains(.openReleasePage) {
                Button("Open Release Page") {
                    model.openExternalURL(releaseURL, failureContext: "Could not open GitHub Release page.")
                    dismiss()
                }
                .buttonStyle(NebulaButtonStyle())
            }
            if presented.recoveryActions.contains(.retry) && model.errorRetryAction != nil {
                Button(AppCopy.retry) {
                    dismiss()
                    model.runErrorRetry()
                }
                .buttonStyle(NebulaButtonStyle(role: .prominent))
            }
            Button("OK") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(NebulaButtonStyle())
        }
    }
}

// MARK: - Health Check Sheet

private struct HealthCheckSheet: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme

    private func chipTone(_ severity: HealthSeverity) -> NebulaChipTone {
        switch severity {
        case .ok: return .online
        case .warning: return .warning
        case .error: return .danger
        }
    }

    var body: some View {
        NebulaSheetScaffold(
            title: AppCopy.healthCheck,
            systemImage: "checkmark.shield",
            width: 520,
            maxContentHeight: 460
        ) {
            if model.runningHealthCheck && model.healthReport == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Running health checks…")
                        .foregroundStyle(theme.muted)
                }
            } else if let report = model.healthReport {
                ForEach(report.checks) { check in
                    HStack(alignment: .top, spacing: 10) {
                        NebulaChip(text: check.severity.rawValue.uppercased(), tone: chipTone(check.severity))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(check.title)
                                .font(Nebula.prose(.callout, weight: .semibold))
                            Text(check.message)
                                .font(Nebula.prose(.caption))
                                .foregroundStyle(theme.muted)
                        }
                        Spacer(minLength: 8)
                        if check.canRepair && check.severity != .ok {
                            Button(check.repairLabel ?? "Repair") {
                                model.repairHealthCheck(check.id)
                            }
                            .buttonStyle(NebulaButtonStyle())
                            .disabled(model.runningHealthCheck)
                        }
                    }
                    .padding(10)
                    .background(theme.deck, in: RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge))
                    .overlay(RoundedRectangle(cornerRadius: NebulaMetrics.radiusLarge).strokeBorder(theme.line, lineWidth: 1))
                }
            }
        } footer: {
            Button("Re-run") { model.runHealthCheck() }
                .buttonStyle(NebulaButtonStyle())
                .disabled(model.runningHealthCheck)
            if let report = model.healthReport, report.checks.contains(where: { $0.canRepair && $0.severity != .ok }) {
                Button("Repair All Safe") { model.repairAllHealthChecks() }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                    .disabled(model.runningHealthCheck)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(NebulaButtonStyle())
        }
        .onAppear { model.runHealthCheck() }
    }
}

// MARK: - Import & Duplicate Sheets

private struct ImportProfileSheet: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme

    @State private var selectedFolderURL: URL?
    @State private var name = ""
    @State private var color: ProfileColor = .blue
    @State private var isImporting = false
    @State private var errorMessage: String?

    private func browseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Select Claude profile data folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedFolderURL = url
        if name.isEmpty {
            name = url.lastPathComponent.replacingOccurrences(of: "Claude-", with: "")
        }
    }

    var body: some View {
        NebulaSheetScaffold(
            title: AppCopy.importProfile,
            systemImage: "folder.badge.plus",
            width: 460,
            maxContentHeight: 420
        ) {
            if !model.discoveredImportFolders.isEmpty {
                Text("Detected folders")
                    .font(Nebula.prose(.caption, weight: .semibold))
                    .foregroundStyle(theme.muted)
                ForEach(model.discoveredImportFolders) { folder in
                    Button {
                        selectedFolderURL = folder.url
                        if name.isEmpty { name = folder.suggestedName }
                    } label: {
                        HStack {
                            Text(folder.url.lastPathComponent)
                            Spacer()
                            if selectedFolderURL == folder.url {
                                Image(systemName: "checkmark")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(NebulaButtonStyle())
                }
            }
            HStack {
                Text(selectedFolderURL?.path ?? "No folder selected")
                    .font(Nebula.prose(.caption))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose Folder…") { browseFolder() }
                    .buttonStyle(NebulaButtonStyle())
            }
            TextField("New profile name", text: $name)
                .textFieldStyle(.roundedBorder)
            Picker("Color", selection: $color) {
                ForEach(ProfileColor.allCases, id: \.self) { c in
                    Text(c.rawValue).tag(c)
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(theme.danger).font(Nebula.prose(.callout))
            }
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
            Button(isImporting ? "Importing…" : "Import") {
                guard let folder = selectedFolderURL else { return }
                isImporting = true
                errorMessage = nil
                Task {
                    defer { isImporting = false }
                    do {
                        try await model.importFolder(folder, name: name, color: color)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(NebulaButtonStyle(role: .prominent))
            .disabled(selectedFolderURL == nil || validateProfileName(name, in: model.profiles) != nil || isImporting)
        }
        .onAppear { model.scanImportableFolders() }
    }
}

private struct DuplicateProfileSheet: View {
    @ObservedObject var model: ProfilesModel
    let sourceProfile: Profile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme

    @State private var name: String
    @State private var color: ProfileColor
    @State private var isDuplicating = false
    @State private var errorMessage: String?

    init(model: ProfilesModel, sourceProfile: Profile) {
        self.model = model
        self.sourceProfile = sourceProfile
        _name = State(initialValue: "\(sourceProfile.name) Copy")
        _color = State(initialValue: sourceProfile.color)
    }

    var body: some View {
        NebulaSheetScaffold(
            title: "Duplicate \(sourceProfile.name)",
            systemImage: "plus.square.on.square",
            width: 440,
            maxContentHeight: 340
        ) {
            Text("Creates a new profile with an APFS copy of \(sourceProfile.name)'s data folder.")
                .font(Nebula.prose(.callout))
                .foregroundStyle(theme.muted)
            TextField("New profile name", text: $name)
                .textFieldStyle(.roundedBorder)
            Picker("Color", selection: $color) {
                ForEach(ProfileColor.allCases, id: \.self) { c in
                    Text(c.rawValue).tag(c)
                }
            }
            if model.running.contains(sourceProfile.id) {
                Text("Quit \(sourceProfile.name) before duplicating it to ensure a clean copy.")
                    .font(Nebula.prose(.caption, weight: .medium))
                    .foregroundStyle(theme.warning)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(theme.danger).font(Nebula.prose(.callout))
            }
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
            Button(isDuplicating ? "Duplicating…" : "Duplicate") {
                isDuplicating = true
                errorMessage = nil
                Task {
                    defer { isDuplicating = false }
                    do {
                        try await model.duplicateProfile(sourceProfile, name: name, color: color)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(NebulaButtonStyle(role: .prominent))
            .disabled(model.running.contains(sourceProfile.id) || validateProfileName(name, in: model.profiles) != nil || isDuplicating)
        }
    }
}

// MARK: - Guided Uninstall Sheet

private struct UninstallSheet: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nebulaTheme) private var theme

    @State private var isUninstalling = false
    @State private var errorMessage: String?

    var body: some View {
        NebulaSheetScaffold(
            title: AppCopy.uninstallApp,
            systemImage: "trash",
            width: 460,
            maxContentHeight: 360
        ) {
            Text("This will unregister Launch at Login, restore Claude Desktop as the default claude:// handler, unlock managed profile copies, and move POLR Switch's profile data and tracked launchers to macOS Trash.")
                .font(Nebula.prose(.callout))
                .foregroundStyle(theme.star)
            Text("Your original Claude Desktop app and Main account data in ~/Library/Application Support/Claude are never touched.")
                .font(Nebula.prose(.caption))
                .foregroundStyle(theme.muted)
            if !model.running.isEmpty {
                Text("Quit all running Claude profiles before running guided uninstall.")
                    .font(Nebula.prose(.caption, weight: .medium))
                    .foregroundStyle(theme.warning)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(theme.danger).font(Nebula.prose(.callout))
            }
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(NebulaButtonStyle())
            Button(isUninstalling ? "Cleaning Up…" : "Move Data to Trash & Clean Up") {
                isUninstalling = true
                errorMessage = nil
                Task {
                    defer { isUninstalling = false }
                    do {
                        try await model.uninstallApp()
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .buttonStyle(NebulaButtonStyle(role: .destructive))
            .disabled(!model.running.isEmpty || isUninstalling)
        }
    }
}
