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
}

@MainActor
final class ProfilesModel: ObservableObject {
    static let shared = ProfilesModel()
    let store = ProfileStore.standard
    private let loginItemManager = LoginItemManager()
    private let hotKeyManager = GlobalHotKeyManager()

    @Published var profiles: [Profile] = []
    @Published var selected: UUID?
    @Published var running: Set<UUID> = []
    @Published var opening: Set<UUID> = []
    @Published var quitting: Set<UUID> = []
    @Published var exporting: Set<UUID> = []
    @Published var updating: Set<UUID> = []
    @Published var pendingRelaunch: Set<UUID> = []
    @Published var staleProfiles: Set<UUID> = []
    @Published var cloneVersions: [UUID: String] = [:]

    @Published var error: String?
    @Published var startupError: String?
    @Published var statusError: String?
    @Published var inlineNotice: InlineNotice?
    @Published var toastMessage: String?

    @Published var available = false
    @Published var isCorruptRegistry = false
    @Published var hasValidBackup = false
    @Published var claudeInstalled = ClaudeLauncher.isInstalled
    @Published var customClaudePath: String? = ClaudeLauncher.customAppPath
    @Published var version = ClaudeLauncher.version

    @Published var showArchived = false {
        didSet { ensureValidSelection() }
    }
    @Published var outdatedLaunchers: [(profile: Profile, url: URL)] = []
    @Published var updatingLaunchers = false

    @Published var launchAtLogin = false
    @Published var launchAtLoginRequiresApproval = false
    @Published var globalHotKeysEnabled = UserDefaults.standard.object(forKey: "GlobalHotKeysEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(globalHotKeysEnabled, forKey: "GlobalHotKeysEnabled")
            reconfigureHotKeys()
        }
    }

    // OAuth Sign-In Relay state
    @Published var armedRelayProfileID: UUID?
    @Published var persistentRelayEnabled = false
    @Published var isRelayDefaultHandler = false
    @Published var pendingRelayURL: URL?
    @Published var pendingRelayCandidates: [Profile] = []

    // App Updater state
    @Published var updateMode: UpdateMode = AppUpdater.mode {
        didSet { AppUpdater.mode = updateMode }
    }
    @Published var availableAppRelease: ReleaseInfo?
    @Published var checkingForAppUpdate = false

    // UI Sheet / Command triggers
    @Published var requestNewProfile = false
    @Published var requestEditSelected = false
    @Published var requestToggleWindow = false

    private var lastDriftRecovery: [UUID: Date] = [:]
    private var driftWarned: Set<UUID> = []
    private var timer: Timer?
    private var isRefreshing = false
    private var needsAnotherRefresh = false
    private var didOpenStartupProfiles = false
    private var toastTask: Task<Void, Never>?
    private var relayTimeoutTask: Task<Void, Never>?

    var visibleProfiles: [Profile] {
        profiles.filter { showArchived || !$0.archived }
    }

    var activeProfiles: [Profile] {
        profiles.filter { !$0.archived }
    }

    var selectedProfile: Profile? {
        visibleProfiles.first(where: { $0.id == selected })
    }

    private func ensureValidSelection() {
        if !visibleProfiles.contains(where: { $0.id == selected }) {
            selected = visibleProfiles.first?.id
        }
    }

    func start() {
        refreshLoginItemStatus()
        isRelayDefaultHandler = OAuthRelayController.isPOLRSwitchDefaultHandler()
        attemptStartupLoad()
        refresh()
        reconfigureHotKeys()
        findOutdatedLaunchers()
        if available {
            openStartupProfilesOnce()
            refreshStaleLaunchersInBackground()
        }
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
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in self.refresh() }
        }
    }

    private func attemptStartupLoad() {
        do {
            try store.seed()
            try reload()
            available = true
            startupError = nil
            isCorruptRegistry = false
            hasValidBackup = store.hasValidBackup()
        } catch let profileError as ProfileError {
            available = false
            startupError = profileError.localizedDescription
            isCorruptRegistry = profileError.isCorruptRegistry
            hasValidBackup = store.hasValidBackup()
        } catch {
            available = false
            startupError = error.localizedDescription
            isCorruptRegistry = false
            hasValidBackup = store.hasValidBackup()
        }
    }

    private func findOutdatedLaunchers() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        outdatedLaunchers = profiles.filter { !$0.archived }.flatMap { profile in
            LauncherBundle.outdated(for: profile, identifier: identifier).map { (profile, $0) }
        }
    }

    func updateLaunchers() {
        guard !updatingLaunchers else { return }
        updatingLaunchers = true
        Task {
            defer { updatingLaunchers = false; findOutdatedLaunchers() }
            do {
                let items = outdatedLaunchers
                for item in items {
                    try await LauncherBundle.export(item.profile, to: item.url, store: store)
                }
                if !items.isEmpty {
                    showToast("Updated \(items.count) launcher\(items.count == 1 ? "" : "s").")
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func retryStartup() {
        attemptStartupLoad()
        refresh()
        reconfigureHotKeys()
        findOutdatedLaunchers()
        if available {
            openStartupProfilesOnce()
            showToast("Profiles loaded.")
        }
    }

    func restoreLatestBackup() {
        do {
            _ = try store.restoreLatestBackup()
            try reload()
            available = true
            startupError = nil
            isCorruptRegistry = false
            hasValidBackup = store.hasValidBackup()
            refresh()
            reconfigureHotKeys()
            findOutdatedLaunchers()
            showToast("Restored profiles from latest backup.")
        } catch {
            self.error = error.localizedDescription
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
        let excluded = opening.union(quitting).union(updating)

        Task.detached(priority: .utility) {
            let snap = ClaudeLauncher.snapshot(profiles: currentProfiles, store: currentStore)
            ClaudeLauncher.protectCopies(profiles: currentProfiles, store: currentStore, except: excluded)
            await MainActor.run {
                self.applyRefreshSnapshot(snap)
                self.isRefreshing = false
                if self.needsAnotherRefresh {
                    self.needsAnotherRefresh = false
                    self.refresh()
                }
            }
        }
    }

    private func applyRefreshSnapshot(_ snap: RefreshSnapshot) {
        if version != snap.installedVersion { version = snap.installedVersion }
        if claudeInstalled != snap.claudeInstalled { claudeInstalled = snap.claudeInstalled }
        if running != snap.running { running = snap.running }
        if statusError != snap.statusError { statusError = snap.statusError }
        if cloneVersions != snap.cloneVersions { cloneVersions = snap.cloneVersions }
        if staleProfiles != snap.staleProfiles { staleProfiles = snap.staleProfiles }
        let stoppedRelaunch = pendingRelaunch.subtracting(snap.running)
        if !stoppedRelaunch.isEmpty {
            pendingRelaunch.subtract(stoppedRelaunch)
        }
        let relayStatus = OAuthRelayController.isPOLRSwitchDefaultHandler()
        if isRelayDefaultHandler != relayStatus { isRelayDefaultHandler = relayStatus }
        if !snap.drifted.isEmpty {
            recoverDrifted(driftedIDs: snap.drifted)
        }
    }

    /// Claude's updater can restart a profile copy without its data folder. Put that window back on the profile.
    private func recoverDrifted(driftedIDs: Set<UUID>) {
        let now = Date()
        for profile in profiles where driftedIDs.contains(profile.id) && !profile.isMain && !profile.archived && canOpen(profile) {
            if let previous = lastDriftRecovery[profile.id], now.timeIntervalSince(previous) < 45 {
                if !driftWarned.contains(profile.id) {
                    driftWarned.insert(profile.id)
                    inlineNotice = InlineNotice(
                        message: "\(profile.name) restarted without its account and did it again. Quit that Claude window, then open the profile from the manager.",
                        tone: .warning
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
        Task {
            for profile in trackedProfiles {
                let hasStale = profile.trackedLauncherPaths.contains { path in
                    LauncherBundle.isStale(at: URL(fileURLWithPath: path), comparedTo: metadata)
                }
                guard hasStale else { continue }
                let report = await LauncherBundle.refreshAll(for: profile, store: currentStore, executableURL: execURL, info: info)
                if !report.missing.isEmpty {
                    let remaining = profile.trackedLauncherPaths.filter { !report.missing.contains($0) }
                    try? currentStore.setLauncherPaths(remaining, for: profile.id)
                    try? reload()
                }
            }
        }
    }

    func canOpen(_ profile: Profile) -> Bool {
        available && claudeInstalled && !profile.archived && !opening.contains(profile.id) && !quitting.contains(profile.id) && !updating.contains(profile.id)
    }

    func canQuit(_ profile: Profile) -> Bool {
        !profile.archived && running.contains(profile.id) && !opening.contains(profile.id) && !quitting.contains(profile.id) && !updating.contains(profile.id)
    }

    func open(_ profile: Profile, isBackgroundRecovery: Bool = false) {
        guard canOpen(profile) else { return }
        opening.insert(profile.id)
        let id = profile.id
        Task {
            defer { opening.remove(id); refresh() }
            do { _ = try await ClaudeLauncher.open(id, store: store) }
            catch {
                if isBackgroundRecovery {
                    inlineNotice = InlineNotice(message: error.localizedDescription, tone: .warning)
                } else {
                    self.error = error.localizedDescription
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
            do { try await ClaudeLauncher.quit(id, store: store) }
            catch { self.error = error.localizedDescription }
        }
    }

    func relaunch(_ profile: Profile) {
        guard !profile.isMain, canQuit(profile) else { return }
        quitting.insert(profile.id)
        let id = profile.id
        Task {
            defer {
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
                self.error = error.localizedDescription
            }
        }
    }

    func relaunchAndUpdate(_ profile: Profile) {
        guard !profile.isMain, !updating.contains(profile.id), claudeInstalled else { return }
        updating.insert(profile.id)
        let id = profile.id
        Task {
            defer { updating.remove(id); refresh() }
            do {
                _ = try await ClaudeLauncher.relaunchAndUpdate(id, store: store)
                pendingRelaunch.remove(id)
                showToast("Updated \(profile.name) to Claude \(version).")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func updateAllStale() {
        let targets = activeProfiles.filter { staleProfiles.contains($0.id) && !$0.isMain }
        guard !targets.isEmpty else { return }
        Task {
            var failures: [String] = []
            var updatedCount = 0
            for profile in targets {
                updating.insert(profile.id)
                do {
                    _ = try await ClaudeLauncher.relaunchAndUpdate(profile.id, store: store)
                    pendingRelaunch.remove(profile.id)
                    updatedCount += 1
                } catch {
                    failures.append("\(profile.name): \(error.localizedDescription)")
                }
                updating.remove(profile.id)
            }
            refresh()
            if failures.isEmpty {
                showToast("Updated \(updatedCount) profile\(updatedCount == 1 ? "" : "s") to Claude \(version).")
            } else {
                inlineNotice = InlineNotice(message: failures.joined(separator: " "), tone: .warning)
            }
        }
    }

    func save(
        _ profile: Profile?,
        name: String,
        color: ProfileColor,
        icon: ProfileIconUpdate,
        openAtStartup: Bool? = nil,
        shortcut: ProfileShortcut?? = nil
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
                shortcut: shortcut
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
                        let remaining = saved.trackedLauncherPaths.filter { !report.missing.contains($0) }
                        try? currentStore.setLauncherPaths(remaining, for: saved.id)
                        try? reload()
                    }
                    if !report.failed.isEmpty {
                        let first = report.failed[0].reason
                        inlineNotice = InlineNotice(message: "Could not refresh exported launcher: \(first)", tone: .warning)
                    } else if !report.refreshed.isEmpty {
                        showToast("Updated \(report.refreshed.count) exported launcher\(report.refreshed.count == 1 ? "" : "s").")
                    }
                }
            }
            return saved
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func archive(_ profile: Profile) {
        do {
            try ClaudeLauncher.setArchived(profile.id, !profile.archived, store: store)
            try reload()
        } catch { self.error = error.localizedDescription }
    }

    func reveal(_ profile: Profile) {
        do {
            let url = profile.isMain
                ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude")
                : try store.prepare(profile.id)
            NSWorkspace.shared.open(url)
        } catch { self.error = error.localizedDescription }
    }

    func openDataRootFolder() {
        NSWorkspace.shared.open(store.root)
    }

    func defaultLauncherURL(for profile: Profile) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("\(AppMetadata.displayName) \(profile.name.replacingOccurrences(of: "/", with: "-")).app")
    }

    func export(_ profile: Profile, to destination: URL? = nil) {
        guard !exporting.contains(profile.id) else { return }
        let url: URL
        if let destination {
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                self.error = error.localizedDescription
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
                try? store.recordLauncherPath(url.path, for: id)
                try? reload()
                NSWorkspace.shared.activateFileViewerSelecting([url])
                showToast("Created launcher \(url.lastPathComponent).")
            } catch { self.error = error.localizedDescription }
        }
    }

    func copyMCPServers(from source: Profile, to target: Profile, mode: MCPCopyMode) {
        do {
            let result = try store.copyMCPServers(from: source, to: target, mode: mode)
            let backupNote = result.backupFilename.map { " Backup saved as \($0)." } ?? ""
            let runningNote = running.contains(target.id) ? " Restart \(target.name) to load changes." : ""
            inlineNotice = InlineNotice(
                message: "Copied \(result.copiedCount) MCP server\(result.copiedCount == 1 ? "" : "s") from \(source.name) to \(target.name).\(backupNote)\(runningNote) Relocated MCP paths follow Claude Desktop's --user-data-dir behavior.",
                tone: .info
            )
            showToast("Copied \(result.copiedCount) MCP server\(result.copiedCount == 1 ? "" : "s").")
        } catch {
            self.error = error.localizedDescription
        }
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
            try ClaudeLauncher.setCustomAppURL(chosen)
            customClaudePath = ClaudeLauncher.customAppPath
            refresh()
            showToast("Using Claude Desktop at \(chosen.lastPathComponent).")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func resetClaudeAppPath() {
        do {
            try ClaudeLauncher.setCustomAppURL(nil)
            customClaudePath = nil
            refresh()
            showToast("Reset to /Applications/Claude.app.")
        } catch {
            self.error = error.localizedDescription
        }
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
                    tone: .info
                )
            }
        } catch {
            refreshLoginItemStatus()
            self.error = error.localizedDescription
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
                isRelayDefaultHandler = OAuthRelayController.isPOLRSwitchDefaultHandler()
                relayTimeoutTask?.cancel()
                relayTimeoutTask = Task {
                    try? await Task.sleep(for: .seconds(300))
                    guard !Task.isCancelled else { return }
                    if armedRelayProfileID == profile.id && !persistentRelayEnabled {
                        armedRelayProfileID = nil
                        try? await OAuthRelayController.restoreClaudeHandler()
                        isRelayDefaultHandler = OAuthRelayController.isPOLRSwitchDefaultHandler()
                    }
                }
                open(profile)
                inlineNotice = InlineNotice(
                    message: "Sign-In Relay armed for \(profile.name). Complete browser sign-in now; claude:// callbacks will route to \(profile.name).",
                    tone: .info
                )
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func setPersistentRelay(_ enabled: Bool) {
        Task {
            do {
                if enabled {
                    try await OAuthRelayController.claimScheme()
                    persistentRelayEnabled = true
                } else {
                    persistentRelayEnabled = false
                    armedRelayProfileID = nil
                    relayTimeoutTask?.cancel()
                    try await OAuthRelayController.restoreClaudeHandler()
                }
                isRelayDefaultHandler = OAuthRelayController.isPOLRSwitchDefaultHandler()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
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
                requestToggleWindow = true
                NSApp.activate()
            case .open(let query):
                let profile = try store.resolveProfile(query: query)
                selected = profile.id
                open(profile)
            case .quit(let query):
                let profile = try store.resolveProfile(query: query)
                quit(profile)
            }
        } catch {
            inlineNotice = InlineNotice(message: error.localizedDescription, tone: .warning)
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
            NSApp.activate()
        case .noRunningProfiles:
            inlineNotice = InlineNotice(
                message: "Received a claude:// callback (\(ClaudeRelayRouter.redactedURLDescription(url))), but no Claude profile is running.",
                tone: .warning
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
                    try? await OAuthRelayController.restoreClaudeHandler()
                    isRelayDefaultHandler = OAuthRelayController.isPOLRSwitchDefaultHandler()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: - Global HotKeys

    func reconfigureHotKeys() {
        hotKeyManager.configure(enabled: globalHotKeysEnabled, profiles: profiles) { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleManager:
                if NSApp.isActive, let window = NSApp.windows.first(where: { $0.isVisible }) {
                    window.orderOut(nil)
                } else {
                    self.requestToggleWindow = true
                    NSApp.activate()
                }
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
    }

    // MARK: - Diagnostics & Help

    func copyDiagnostics() {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let backupCount = store.backupFiles().count
        let activeCount = activeProfiles.count
        let archivedCount = profiles.filter(\.archived).count
        let staleCount = staleProfiles.count
        let customPathStatus = customClaudePath != nil ? "custom" : "default"
        let lastErr = startupError ?? statusError ?? error ?? "none"
        let summary = """
        POLR Switch Diagnostics
        App Version: \(AppMetadata.displayVersion) (build \(AppMetadata.buildVersion))
        macOS: \(osVersion)
        Claude.app Installed: \(claudeInstalled ? "yes" : "no") (\(customPathStatus) path)
        Claude Version: \(version)
        Registry Available: \(available ? "yes" : "no")
        Corrupt Registry Flag: \(isCorruptRegistry ? "yes" : "no")
        Backups Available: \(backupCount) (valid: \(hasValidBackup ? "yes" : "no"))
        Profiles: \(activeCount) active, \(archivedCount) archived, \(running.count) running, \(staleCount) stale
        Sign-In Relay Default Handler: \(isRelayDefaultHandler ? "yes" : "no")
        Launch at Login: \(launchAtLogin ? "enabled" : (launchAtLoginRequiresApproval ? "requires approval" : "off"))
        Last Error: \(lastErr)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        showToast("Copied diagnostics to clipboard.")
    }

    func openHelp() {
        NSWorkspace.shared.open(AppCopy.helpURL)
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
                    } else {
                        inlineNotice = InlineNotice(
                            message: "POLR Switch \(release.version) is available.",
                            tone: .info
                        )
                    }
                } else if userInitiated {
                    showToast("POLR Switch \(AppMetadata.displayVersion) is up to date.")
                }
            } catch {
                if userInitiated {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func installAvailableAppUpdate() {
        guard let release = availableAppRelease else { return }
        Task {
            do {
                try await AppUpdater.downloadAndInstall(release)
            } catch {
                self.error = error.localizedDescription
                NSWorkspace.shared.open(release.releasePageURL)
            }
        }
    }

    // MARK: - Toast

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let isLauncher = Bundle.main.object(forInfoDictionaryKey: "ProfileID") != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let text = Bundle.main.object(forInfoDictionaryKey: "ProfileID") as? String {
            Task {
                do {
                    guard let id = UUID(uuidString: text) else { throw ProfileError.message("This launcher has an invalid profile ID.") }
                    try await LauncherBundle.openThroughManager(id)
                } catch {
                    NSApp.activate()
                    let alert = NSAlert()
                    alert.messageText = "Could not open Claude profile"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
                NSApp.terminate(nil)
            }
        } else {
            ProfilesModel.shared.start()
            NSApp.activate()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !isLauncher else { return }
        for url in urls {
            ProfilesModel.shared.handleIncomingURL(url)
        }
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

struct POLRSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = ProfilesModel.shared
    private let isLauncher = Bundle.main.object(forInfoDictionaryKey: "ProfileID") != nil

    var body: some Scene {
        Window(AppMetadata.displayName, id: "profiles") {
            if !isLauncher { ProfilesView(model: model) }
        }
        .defaultSize(width: 820, height: 600)
        .defaultLaunchBehavior(isLauncher ? .suppressed : .presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(AppCopy.newProfile) {
                    model.requestNewProfile = true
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
                    }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(!model.available)
                }

                Divider()

                Button(AppCopy.refreshStatus) {
                    model.refresh()
                }
                .keyboardShortcut("r", modifiers: .command)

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
            CommandGroup(after: .appInfo) {
                Button(AppCopy.checkForUpdates) {
                    model.checkForAppUpdates(userInitiated: true)
                }
                Button(AppCopy.copyDiagnostics) {
                    model.copyDiagnostics()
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
        MenuBarExtra(AppMetadata.displayName, systemImage: "square.stack.3d.up", isInserted: .constant(!isLauncher)) {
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
                Button(AppCopy.installClaudeDesktop) { NSWorkspace.shared.open(AppCopy.claudeDownloadURL) }
                Button(AppCopy.locateClaude) { model.locateClaudeApp() }
                Button(AppCopy.recheck) { model.refresh() }
                Divider()
            }
            ForEach(Array(model.activeProfiles.enumerated()), id: \.element.id) { index, profile in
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
                if index < 9 {
                    // Shortcut hint for numbered profile access
                }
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
            if !model.staleProfiles.isEmpty {
                Divider()
                Button("\(AppCopy.updateAll) (\(model.staleProfiles.count))") {
                    model.updateAllStale()
                }
            }
            if let statusError = model.statusError {
                Divider()
                Text(statusError)
                Button(AppCopy.retry) { model.refresh() }
            }
            Divider()
            if model.customClaudePath != nil {
                Button(AppCopy.resetClaudePath) { model.resetClaudeAppPath() }
            }
            Toggle(AppCopy.launchAtLogin, isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            if model.launchAtLoginRequiresApproval {
                Button(AppCopy.openLoginItemsSettings) { model.openLoginItemsSettings() }
            }
            Toggle("Global Shortcuts (⌃⌥⌘M / ⌃⌥1–9)", isOn: $model.globalHotKeysEnabled)
            Toggle("Persistent Sign-In Relay (claude://)", isOn: Binding(
                get: { model.persistentRelayEnabled },
                set: { model.setPersistentRelay($0) }
            ))
            Menu("Updates: \(model.updateMode.rawValue)") {
                Button(AppCopy.checkForUpdates) { model.checkForAppUpdates(userInitiated: true) }
                Divider()
                ForEach(UpdateMode.allCases, id: \.self) { mode in
                    Button {
                        model.updateMode = mode
                    } label: {
                        if model.updateMode == mode {
                            Label(mode.rawValue, systemImage: "checkmark")
                        } else {
                            Text(mode.rawValue)
                        }
                    }
                }
            }
            Divider()
            ShowManagerButton()
            Button("Quit \(AppMetadata.displayName)") { NSApp.terminate(nil) }
        }
    }
}

struct ShowManagerButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(AppCopy.showProfiles) {
            openWindow(id: "profiles")
            NSApp.activate()
        }
    }
}

// MARK: - Adaptive Accessible Nebula Design System

private struct NebulaTheme {
    let colorScheme: ColorScheme
    let contrast: ColorSchemeContrast
    let reduceTransparency: Bool

    var isDark: Bool { colorScheme == .dark }
    var isHighContrast: Bool { contrast == .increased }

    var void: Color { isDark ? Color(hex: 0x0E091A) : Color(hex: 0xF5F3FA) }
    var deck: Color { isDark ? Color(hex: 0x18112B) : Color(hex: 0xFFFFFF) }
    var card: Color { isDark ? Color(hex: 0x241A3E) : Color(hex: 0xEFEAF8) }
    var line: Color {
        if isDark {
            return isHighContrast ? Color(hex: 0x9583C7) : Color(hex: 0x6C5A9E)
        } else {
            return isHighContrast ? Color(hex: 0x4A3D6E) : Color(hex: 0x6E5F94)
        }
    }
    var star: Color { isDark ? Color(hex: 0xF8FAFC) : Color(hex: 0x140E24) }
    var muted: Color { isDark ? Color(hex: 0xCBD5E1) : Color(hex: 0x473D63) }
    var rose: Color {
        if isDark {
            return isHighContrast ? Color(hex: 0xBE123C) : Color(hex: 0xE11D48)
        } else {
            return Color(hex: 0xBE123C)
        }
    }
    var onRose: Color { Color(hex: 0xFFFFFF) }
    var mint: Color { isDark ? Color(hex: 0x134E4A) : Color(hex: 0xCCFBF1) }
    var mintInk: Color { isDark ? Color(hex: 0x99F6E4) : Color(hex: 0x115E59) }

    var warning: Color { isDark ? Color(hex: 0xFCD34D) : Color(hex: 0x78350F) }
    var warningSurface: Color { isDark ? Color(hex: 0x3A250B) : Color(hex: 0xFEF3C7) }
    var warningBorder: Color { isDark ? Color(hex: 0xD97706) : Color(hex: 0xB45309) }

    var danger: Color { isDark ? Color(hex: 0xFDA4AF) : Color(hex: 0x9F1239) }
    var dangerSurface: Color { isDark ? Color(hex: 0x3F131E) : Color(hex: 0xFFE4E6) }
    var dangerBorder: Color { isDark ? Color(hex: 0xF43F5E) : Color(hex: 0xBE123C) }

    var info: Color { isDark ? Color(hex: 0x93C5FD) : Color(hex: 0x1E3A8A) }
    var infoSurface: Color { isDark ? Color(hex: 0x172554) : Color(hex: 0xDBEAFE) }
    var infoBorder: Color { isDark ? Color(hex: 0x3B82F6) : Color(hex: 0x2563EB) }

    var controlSurface: Color { isDark ? Color(hex: 0x2D224C) : Color(hex: 0xE8E2F4) }
    var controlBorder: Color { line }
    var controlMuted: Color { muted }
    var disabledFill: Color { isDark ? Color(hex: 0x1E1733) : Color(hex: 0xE6E1F0) }
    var disabledForeground: Color { isDark ? Color(hex: 0x9CA3AF) : Color(hex: 0x4B445C) }
    var hoverSurface: Color { isDark ? Color(hex: 0x332656) : Color(hex: 0xE2DAEF) }
    var focusRing: Color { rose }
    var bannerPlum: Color { isDark ? Color(hex: 0x3A1646) : Color(hex: 0xE9D5FF) }
    var bannerViolet: Color { isDark ? Color(hex: 0x6D3FD1) : Color(hex: 0xC4B5FD) }
    var clear: Color { Color(hex: 0x000000, opacity: 0) }
}

private enum Nebula {
    static func theme(
        _ colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
        reduceTransparency: Bool = false
    ) -> NebulaTheme {
        NebulaTheme(colorScheme: colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
    }

    static func prose(_ style: Font.TextStyle = .body, weight: Font.Weight = .regular) -> Font {
        .system(style).weight(weight)
    }

    static func mono(_ size: CGFloat, relativeTo style: Font.TextStyle = .caption, weight: Font.Weight = .regular) -> Font {
        .custom("Geist Mono", size: max(11, size), relativeTo: style).weight(weight)
    }
}

private extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

private enum NebulaButtonRole {
    case standard
    case prominent
    case destructive
}

private struct NebulaButtonStyle: ButtonStyle {
    var role: NebulaButtonRole = .standard
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        NebulaButtonBody(
            configuration: configuration,
            role: role,
            enabled: enabled,
            theme: Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        )
    }
}

private struct NebulaButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let role: NebulaButtonRole
    let enabled: Bool
    let theme: NebulaTheme
    @State private var hovered = false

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
        case .prominent: return hovered ? theme.rose.opacity(0.9) : theme.rose
        case .destructive: return hovered ? theme.dangerSurface.opacity(0.9) : theme.dangerSurface
        case .standard: return hovered ? theme.hoverSurface : theme.card
        }
    }

    private var border: Color {
        guard enabled else { return theme.controlBorder.opacity(0.5) }
        switch role {
        case .prominent: return theme.clear
        case .destructive: return theme.dangerBorder
        case .standard: return hovered ? theme.focusRing : theme.line
        }
    }

    var body: some View {
        configuration.label
            .font(Nebula.prose(.callout, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(border, lineWidth: hovered && enabled ? 1.5 : 1))
            .opacity(configuration.isPressed && enabled ? 0.85 : 1)
            .onHover { hovered = $0 }
    }
}

private enum NebulaChipTone {
    case online
    case offline
    case inProgress
    case warning
}

private struct NebulaChip: View {
    let text: String
    var tone: NebulaChipTone = .offline
    var accessibilityText: String? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let theme = Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        let fg: Color
        let bg: Color
        let border: Color
        switch tone {
        case .online:
            fg = theme.mintInk
            bg = theme.mint
            border = theme.clear
        case .offline:
            fg = theme.muted
            bg = theme.card
            border = theme.line
        case .inProgress:
            fg = theme.warning
            bg = theme.warningSurface
            border = theme.warningBorder
        case .warning:
            fg = theme.warning
            bg = theme.warningSurface
            border = theme.warningBorder
        }
        return HStack(spacing: 5) {
            if tone == .inProgress {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            }
            Text(text)
                .font(Nebula.mono(11, relativeTo: .caption2, weight: .semibold))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(bg, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText ?? text)
    }
}

// MARK: - Main Profiles View

struct ProfilesView: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.openWindow) private var openWindow

    @AppStorage("setupGuideExpanded") private var setupGuideExpanded = false
    @AppStorage("setupGuideDismissed") private var setupGuideDismissed = false
    @AppStorage("snoozedUpdateUntil") private var snoozedUpdateUntil: Double = 0

    @State private var editing = false
    @State private var editingProfile: Profile?
    @State private var archiveCandidate: Profile?
    @State private var mcpCopyTarget: Profile?
    @State private var confirmUpdateAll = false

    private var theme: NebulaTheme {
        Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
    }

    private var isUpdateBannerSnoozed: Bool {
        Date().timeIntervalSince1970 < snoozedUpdateUntil
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(alignment: .leading, spacing: 12) {
                topBar
                banners
                HStack(alignment: .top, spacing: 14) {
                    drawer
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
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if let toast = model.toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(theme.mintInk)
                    Text(toast)
                        .font(Nebula.prose(.callout, weight: .medium))
                        .foregroundStyle(theme.star)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(theme.deck, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.mintInk, lineWidth: 1.5))
                .padding(20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .font(Nebula.prose(.body))
        .foregroundStyle(theme.star)
        .tint(theme.rose)
        .background(theme.void)
        .frame(minWidth: 680, minHeight: 500)
        .onChange(of: model.requestNewProfile) { _, requested in
            guard requested else { return }
            model.requestNewProfile = false
            editingProfile = nil
            editing = true
        }
        .onChange(of: model.requestEditSelected) { _, requested in
            guard requested else { return }
            model.requestEditSelected = false
            if let current = model.selectedProfile {
                editingProfile = current
                editing = true
            }
        }
        .onChange(of: model.requestToggleWindow) { _, requested in
            guard requested else { return }
            model.requestToggleWindow = false
            openWindow(id: "profiles")
            NSApp.activate()
        }
        .sheet(isPresented: $editing) {
            ProfileEditor(model: model, profile: editingProfile).id(editingProfile?.id)
        }
        .sheet(item: $mcpCopyTarget) { target in
            MCPCopySheet(model: model, targetProfile: target)
        }
        .sheet(isPresented: Binding(
            get: { model.pendingRelayURL != nil },
            set: { if !$0 { model.cancelPendingRelay() } }
        )) {
            RelayPickerSheet(model: model)
        }
        .alert("Could not complete this action", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            if model.hasValidBackup && model.isCorruptRegistry {
                Button(AppCopy.restoreBackup) {
                    model.error = nil
                    model.restoreLatestBackup()
                }
            }
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .confirmationDialog(
            "Archive this profile? Its data and saved login will be kept.",
            isPresented: Binding(
                get: { archiveCandidate != nil },
                set: { if !$0 { archiveCandidate = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(AppCopy.archiveProfileConfirm) {
                if let p = archiveCandidate { model.archive(p) }
                archiveCandidate = nil
            }
        }
        .confirmationDialog(
            "Update all stale profiles? Active stale Claude windows will be asked to quit gracefully, updated, and reopened.",
            isPresented: $confirmUpdateAll,
            titleVisibility: .visible
        ) {
            Button(AppCopy.updateAll) { model.updateAllStale() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func state(_ profile: Profile) -> CoreState {
        if profile.archived { return .archived }
        if model.quitting.contains(profile.id) || model.updating.contains(profile.id) { return .quitting }
        if model.opening.contains(profile.id) { return .opening }
        if model.exporting.contains(profile.id) { return .exporting }
        return model.running.contains(profile.id) ? .online : .offline
    }

    private func chipTone(for state: CoreState) -> NebulaChipTone {
        switch state {
        case .online: return .online
        case .opening, .quitting, .exporting: return .inProgress
        case .offline, .archived: return .offline
        }
    }

    // MARK: - Slim Unified Top Bar (~52pt)

    private var topBar: some View {
        let live = model.activeProfiles
        let online = live.filter { model.running.contains($0.id) }.count
        return HStack(spacing: 12) {
            Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                .resizable()
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            Text(AppCopy.brandTitle)
                .font(Nebula.prose(.headline, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            NebulaChip(
                text: AppCopy.runningCountChip(online: online, total: live.count),
                tone: online > 0 ? .online : .offline,
                accessibilityText: "\(online) of \(live.count) profiles running"
            )
            Spacer(minLength: 8)
            Toggle(AppCopy.showArchived, isOn: $model.showArchived)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(Nebula.prose(.caption, weight: .medium))
                .foregroundStyle(theme.muted)
            Button {
                editingProfile = nil
                editing = true
            } label: {
                Label(AppCopy.newProfile, systemImage: "plus")
            }
            .buttonStyle(NebulaButtonStyle(role: .prominent))
            .disabled(!model.available)
            .help("Create a new profile (⌘N)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.line, lineWidth: 1))
    }

    // MARK: - Unified Inline Banners

    @ViewBuilder
    private var banners: some View {
        if let startupError = model.startupError {
            inlineBanner(
                icon: "exclamationmark.triangle.fill",
                message: startupError,
                fg: theme.danger,
                bg: theme.dangerSurface,
                border: theme.dangerBorder
            ) {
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

        if !model.claudeInstalled {
            inlineBanner(
                icon: "app.badge.questionmark",
                message: "Claude Desktop was not found at \(ClaudeLauncher.app.path). Install or locate Claude.app to open profiles.",
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(AppCopy.installClaudeDesktop) { NSWorkspace.shared.open(AppCopy.claudeDownloadURL) }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                Button(AppCopy.locateClaude) { model.locateClaudeApp() }
                    .buttonStyle(NebulaButtonStyle())
                Button(AppCopy.recheck) { model.refresh() }
                    .buttonStyle(NebulaButtonStyle())
            }
        }

        if let statusError = model.statusError {
            inlineBanner(
                icon: "exclamationmark.circle",
                message: statusError,
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(AppCopy.retry) { model.refresh() }
                    .buttonStyle(NebulaButtonStyle())
            }
        }

        if model.claudeInstalled && !model.staleProfiles.isEmpty && !isUpdateBannerSnoozed {
            let count = model.staleProfiles.count
            inlineBanner(
                icon: "arrow.triangle.2.circlepath.circle",
                message: "\(count) profile\(count == 1 ? "" : "s") can be updated to Claude \(model.version).",
                fg: theme.warning,
                bg: theme.warningSurface,
                border: theme.warningBorder
            ) {
                Button(AppCopy.updateAll) { confirmUpdateAll = true }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                Button(AppCopy.laterSnooze) {
                    snoozedUpdateUntil = Date().addingTimeInterval(86_400).timeIntervalSince1970
                }
                .buttonStyle(NebulaButtonStyle())
            }
        }

        if !model.outdatedLaunchers.isEmpty {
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
        }

        if let release = model.availableAppRelease {
            inlineBanner(
                icon: "arrow.down.circle",
                message: "POLR Switch \(release.version) is available.",
                fg: theme.info,
                bg: theme.infoSurface,
                border: theme.infoBorder
            ) {
                Button("Update Now") { model.installAvailableAppUpdate() }
                    .buttonStyle(NebulaButtonStyle(role: .prominent))
                Button("Dismiss") { model.availableAppRelease = nil }
                    .buttonStyle(NebulaButtonStyle())
            }
        }

        if let notice = model.inlineNotice {
            let colors: (Color, Color, Color) = {
                switch notice.tone {
                case .warning: return (theme.warning, theme.warningSurface, theme.warningBorder)
                case .danger: return (theme.danger, theme.dangerSurface, theme.dangerBorder)
                case .info: return (theme.info, theme.infoSurface, theme.infoBorder)
                }
            }()
            inlineBanner(
                icon: notice.tone == .info ? "info.circle" : "exclamationmark.triangle",
                message: notice.message,
                fg: colors.0,
                bg: colors.1,
                border: colors.2
            ) {
                Button("Dismiss") { model.inlineNotice = nil }
                    .buttonStyle(NebulaButtonStyle())
            }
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
                .font(Nebula.prose(.callout, weight: .medium))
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
        .background(bg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(border, lineWidth: 1))
    }

    private var startupBlockedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(Nebula.prose(.largeTitle, weight: .medium))
                .foregroundStyle(theme.danger)
                .accessibilityHidden(true)
            Text("Profiles are currently unavailable")
                .font(Nebula.prose(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(model.startupError ?? "Fix the registry issue above and retry startup.")
                .font(Nebula.prose(.callout))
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
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.line, lineWidth: 1))
    }

    // MARK: - Profile Detail Console

    private func console(_ profile: Profile) -> some View {
        let core = state(profile)
        let isRunning = model.running.contains(profile.id)
        let isOpening = model.opening.contains(profile.id)
        let isQuitting = model.quitting.contains(profile.id)
        let isExporting = model.exporting.contains(profile.id)
        let isStale = model.staleProfiles.contains(profile.id)
        let cloneVer = model.cloneVersions[profile.id]

        return VStack(spacing: 0) {
            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 14) {
                        ProfileBadge(profile: profile, size: 48)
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
                                    Text("Clone v\(cloneVer)")
                                        .font(Nebula.mono(11, relativeTo: .caption2, weight: .medium))
                                        .foregroundStyle(theme.muted)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        Button {
                            editingProfile = profile
                            editing = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(Nebula.prose(.callout, weight: .medium))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(NebulaButtonStyle())
                        .help("Edit profile name and icon (⌘E)")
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
                        }
                    }

                    if isStale && !profile.isMain {
                        inlineBanner(
                            icon: "arrow.triangle.2.circlepath",
                            message: "Clone version \(cloneVer ?? "unknown") is behind installed Claude \(model.version).",
                            fg: theme.warning,
                            bg: theme.warningSurface,
                            border: theme.warningBorder
                        ) {
                            Button(AppCopy.relaunchAndUpdate) { model.relaunchAndUpdate(profile) }
                                .buttonStyle(NebulaButtonStyle(role: .prominent))
                                .disabled(model.updating.contains(profile.id))
                        }
                    }

                    if profile.archived {
                        Text("Your data is still here. Restore this profile to open it again.")
                            .font(Nebula.prose(.callout))
                            .foregroundStyle(theme.muted)
                        Button(AppCopy.restoreProfile) { model.archive(profile) }
                            .buttonStyle(NebulaButtonStyle(role: .prominent))
                    } else {
                        HStack(spacing: 10) {
                            Button { model.open(profile) } label: {
                                HStack(spacing: 6) {
                                    if isOpening {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: isRunning ? "arrow.up.forward.app" : "play.fill")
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
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "xmark")
                                        }
                                        Text(isQuitting ? AppCopy.quittingClaude : AppCopy.quitClaude)
                                    }
                                }
                                .buttonStyle(NebulaButtonStyle())
                                .disabled(!model.canQuit(profile))
                            }

                            Button { model.export(profile) } label: {
                                HStack(spacing: 6) {
                                    if isExporting {
                                        ProgressView().controlSize(.small)
                                    }
                                    Text(isExporting ? AppCopy.creatingLauncher : AppCopy.createLauncher)
                                }
                            }
                            .buttonStyle(NebulaButtonStyle())
                            .disabled(isExporting)

                            if !profile.isMain {
                                Button { model.armSignInRelay(for: profile) } label: {
                                    Label(
                                        model.armedRelayProfileID == profile.id ? AppCopy.relayActive : AppCopy.signInRelay,
                                        systemImage: "arrow.triangle.branch"
                                    )
                                }
                                .buttonStyle(NebulaButtonStyle())
                                .disabled(!model.claudeInstalled)
                                .help("Route claude:// OAuth browser callbacks directly to \(profile.name)")
                            }
                        }

                        if !setupGuideDismissed {
                            DisclosureGroup(isExpanded: $setupGuideExpanded) {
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
                                    ProfileInfoCard(
                                        title: "Parallel Cowork isolation",
                                        symbol: "checklist",
                                        text: "Sign in to both profiles, run a small Cowork task in each using different folders, then quit and reopen each session.",
                                        note: "Repeat this check for each new account. Local Chrome-extension pairing may be unavailable in separate profiles."
                                    )
                                    HStack {
                                        Text(AppCopy.launcherNote)
                                            .font(Nebula.prose(.caption))
                                            .foregroundStyle(theme.muted)
                                        Spacer()
                                        Button(AppCopy.hideSetupGuide) {
                                            setupGuideDismissed = true
                                        }
                                        .buttonStyle(.borderless)
                                        .font(Nebula.prose(.caption, weight: .semibold))
                                        .foregroundStyle(theme.rose)
                                    }
                                    .padding(.top, 2)
                                }
                                .padding(.top, 8)
                            } label: {
                                Label(AppCopy.setupGuideTitle, systemImage: "book")
                                    .font(Nebula.prose(.callout, weight: .semibold))
                                    .foregroundStyle(theme.star)
                            }
                            .padding(12)
                            .background(theme.void, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line, lineWidth: 1))
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) {
                Rectangle().fill(theme.line).frame(height: 1)
                HStack(spacing: 14) {
                    if !profile.archived {
                        Button { model.reveal(profile) } label: {
                            Label(AppCopy.showDataFolder, systemImage: "folder")
                        }
                        Button { mcpCopyTarget = profile } label: {
                            Label(AppCopy.copyMCPServers, systemImage: "doc.on.doc")
                        }
                        if !profile.isMain {
                            Button { archiveCandidate = profile } label: {
                                Label(AppCopy.archiveAction, systemImage: "archivebox")
                            }
                        }
                    }
                    if setupGuideDismissed {
                        Button {
                            setupGuideDismissed = false
                            setupGuideExpanded = true
                        } label: {
                            Label(AppCopy.showSetupGuide, systemImage: "book")
                        }
                    }
                    Spacer(minLength: 8)
                    Button { model.copyDiagnostics() } label: {
                        Label(AppCopy.copyDiagnostics, systemImage: "stethoscope")
                    }
                    .help("Copy privacy-safe health summary to clipboard")
                    Button { model.openHelp() } label: {
                        Label(AppCopy.help, systemImage: "questionmark.circle")
                    }
                    Text("Claude \(model.version) · \(AppMetadata.displayName) \(AppMetadata.displayVersion)")
                        .font(Nebula.mono(11, relativeTo: .caption2, weight: .medium))
                        .foregroundStyle(theme.muted)
                }
                .buttonStyle(.borderless)
                .font(Nebula.prose(.caption, weight: .medium))
                .foregroundStyle(theme.muted)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.line, lineWidth: 1))
    }

    // MARK: - Native Keyboard-Navigable Roster Drawer

    private var drawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AppCopy.profilesHeading)
                .font(Nebula.prose(.caption, weight: .semibold))
                .foregroundStyle(theme.muted)
                .accessibilityAddTraits(.isHeader)
            List(selection: $model.selected) {
                ForEach(model.visibleProfiles) { profile in
                    let core = state(profile)
                    let isSelected = model.selected == profile.id
                    let isStale = model.staleProfiles.contains(profile.id)
                    HStack(spacing: 10) {
                        ProfileBadge(profile: profile, size: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name)
                                .font(Nebula.prose(.callout, weight: .semibold))
                                .foregroundStyle(theme.star)
                                .lineLimit(2)
                            Text(profile.isMain ? AppCopy.mainProfileSubtitle : AppCopy.separateProfileSubtitle)
                                .font(Nebula.prose(.caption))
                                .foregroundStyle(theme.muted)
                            HStack(spacing: 4) {
                                NebulaChip(
                                    text: core.chip,
                                    tone: chipTone(for: core),
                                    accessibilityText: core.accessibilityStatusLabel
                                )
                                if isStale {
                                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                        .foregroundStyle(theme.warning)
                                        .accessibilityLabel(AppCopy.updateAvailable)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isSelected ? theme.card : theme.void, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(isSelected ? theme.focusRing : theme.line, lineWidth: isSelected ? 2 : 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture(count: 2) {
                        model.selected = profile.id
                        model.open(profile)
                    }
                    .tag(profile.id)
                    .listRowInsets(EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2))
                    .listRowBackground(theme.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible)
        }
        .padding(12)
        .frame(width: 230)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.line, lineWidth: 1))
    }
}

private struct ProfileInfoCard: View {
    let title: String
    let symbol: String
    let text: String
    let note: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let theme = Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(Nebula.prose(.callout, weight: .medium))
                .foregroundStyle(theme.rose)
                .frame(width: 30, height: 30)
                .background(theme.rose.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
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
        .background(theme.deck, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line, lineWidth: 1))
    }
}

struct ProfileBadge: View {
    let profile: Profile
    let size: CGFloat

    var body: some View {
        if let image = ProfileArtwork.cachedBadgeImage(
            for: profile,
            store: ProfilesModel.shared.store,
            size: max(32, Int(size * 2))
        ) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: size * 0.28)
                .fill(Color(nsColor: ProfileArtwork.color(profile.color)).gradient)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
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

// MARK: - Scrollable, Tokenized Profile Editor

struct ProfileEditor: View {
    @ObservedObject var model: ProfilesModel
    let profile: Profile?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var name = ""
    @State private var color: ProfileColor = .blue
    @State private var showText = true
    @State private var customText = ""
    @State private var textPosition: IconTextPosition = .center
    @State private var existingBackgroundImage: NSImage?
    @State private var pendingImageUpdate: IconImageUpdate = .keep
    @State private var pendingPreviewImage: NSImage?
    @State private var previewImageRevision = 0
    @State private var memoizedPreviewImage: NSImage?
    @State private var createLauncher = true
    @State private var openAtStartup = false
    @State private var mcpSourceID: UUID? = nil
    @State private var error: String?

    init(model: ProfilesModel, profile: Profile?) {
        self.model = model
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _color = State(initialValue: profile?.color ?? .blue)
        _showText = State(initialValue: profile?.iconText != "")
        _customText = State(initialValue: profile?.iconText ?? "")
        _textPosition = State(initialValue: profile?.resolvedIconPosition ?? .center)
        _openAtStartup = State(initialValue: profile?.shouldOpenAtStartup ?? false)
        let loaded = profile.flatMap { ProfileArtwork.cachedBackgroundImage(for: $0, store: model.store) }
        _existingBackgroundImage = State(initialValue: loaded)
    }

    private var theme: NebulaTheme {
        Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
    }

    private var isMainProfile: Bool {
        profile?.isMain == true
    }

    private var previewBackgroundImage: NSImage? {
        switch pendingImageUpdate {
        case .keep: return existingBackgroundImage
        case .set: return pendingPreviewImage
        case .remove: return nil
        }
    }

    private var hasBackgroundImage: Bool {
        previewBackgroundImage != nil
    }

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
        do {
            let pngData = try ProfileArtwork.normalizedBackgroundPNG(from: url)
            guard let image = NSImage(data: pngData) else {
                throw ProfileError.message("Could not read that image file. Choose a PNG, JPEG, or HEIC image.")
            }
            pendingImageUpdate = .set(pngData)
            pendingPreviewImage = image
            previewImageRevision += 1
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(profile == nil ? AppCopy.newProfile : AppCopy.editProfile, systemImage: "person.crop.square")
                    .font(Nebula.prose(.title2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Rectangle().fill(theme.line).frame(height: 1)

            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 16) {
                        if let preview = memoizedPreviewImage {
                            Image(nsImage: preview)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 88, height: 88)
                                .accessibilityLabel("Profile icon preview: \(color.rawValue) background, text \(previewText.isEmpty ? "none" : previewText), position \(textPosition.accessibilityName)")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Name")
                                .font(Nebula.prose(.caption, weight: .semibold))
                                .foregroundStyle(theme.muted)
                            TextField("Profile name", text: $name)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.large)
                            if let validationError = liveNameValidationError {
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
                        .background(theme.card, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.line, lineWidth: 1))
                    } else {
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
                                                .overlay(
                                                    Circle().strokeBorder(theme.onRose, lineWidth: selected ? 2 : 0)
                                                )
                                            Text(item.rawValue)
                                                .font(Nebula.prose(.caption, weight: selected ? .semibold : .regular))
                                                .foregroundStyle(theme.star)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(selected ? theme.card : theme.deck, in: RoundedRectangle(cornerRadius: 10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .strokeBorder(selected ? theme.focusRing : theme.line, lineWidth: selected ? 2 : 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(item.rawValue) color")
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                            HStack(spacing: 10) {
                                Button("Choose Image…") { chooseImage() }
                                    .buttonStyle(NebulaButtonStyle())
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
                                .padding(.top, 2)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Startup & options")
                            .font(Nebula.prose(.caption, weight: .semibold))
                            .foregroundStyle(theme.muted)
                        Toggle(AppCopy.openWhenStarts, isOn: $openAtStartup)
                        if profile == nil {
                            Toggle("Create Dock launcher in ~/Applications", isOn: $createLauncher)
                            if !model.activeProfiles.isEmpty {
                                Picker("Copy MCP servers from", selection: $mcpSourceID) {
                                    Text("None").tag(Optional<UUID>.none)
                                    ForEach(model.activeProfiles) { source in
                                        Text(source.name).tag(Optional(source.id))
                                    }
                                }
                            }
                        }
                    }

                    if let error {
                        Text(error)
                            .foregroundStyle(theme.danger)
                            .font(Nebula.prose(.callout))
                    }
                }
                .padding(24)
            }
            .frame(maxHeight: 460)

            Rectangle().fill(theme.line).frame(height: 1)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(NebulaButtonStyle())
                Button("Save") {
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
                        openAtStartup: openAtStartup
                    ) {
                        if profile == nil, let sourceID = mcpSourceID,
                           let source = model.activeProfiles.first(where: { $0.id == sourceID }) {
                            model.copyMCPServers(from: source, to: saved, mode: .merge)
                        }
                        dismiss()
                        if profile == nil && createLauncher {
                            let defaultURL = model.defaultLauncherURL(for: saved)
                            if LauncherBundle.canReplace(at: defaultURL, forProfileID: saved.id) {
                                model.export(saved, to: defaultURL)
                            } else {
                                model.export(saved)
                            }
                        }
                    } else {
                        error = model.error
                        model.error = nil
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(NebulaButtonStyle(role: .prominent))
                .disabled(liveNameValidationError != nil)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 460)
        .font(Nebula.prose(.body))
        .foregroundStyle(theme.star)
        .tint(theme.rose)
        .background(theme.void)
        .onAppear { rebuildPreview() }
        .onChange(of: previewKey) { _, _ in rebuildPreview() }
    }
}

private struct IconPositionGrid: View {
    @Binding var selection: IconTextPosition
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let rows: [[IconTextPosition]] = [
        [.topLeft, .top, .topRight],
        [.left, .center, .right],
        [.bottomLeft, .bottom, .bottomRight]
    ]

    var body: some View {
        let theme = Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        VStack(spacing: 4) {
            ForEach(0..<rows.count, id: \.self) { rowIndex in
                HStack(spacing: 4) {
                    ForEach(rows[rowIndex], id: \.self) { position in
                        IconPositionCell(
                            position: position,
                            selected: selection == position,
                            theme: theme
                        ) {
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

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 4)
                .fill(selected ? theme.rose : (hovered ? theme.hoverSurface : theme.controlSurface))
                .frame(width: 28, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(selected ? theme.focusRing : (hovered ? theme.focusRing : theme.controlBorder), lineWidth: 1)
                )
                .overlay {
                    Circle()
                        .fill(selected ? theme.onRose : theme.controlMuted)
                        .frame(width: 5, height: 5)
                }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(position.accessibilityName)
        .accessibilityLabel(position.accessibilityName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - MCP Copy Sheet

private struct MCPCopySheet: View {
    @ObservedObject var model: ProfilesModel
    let targetProfile: Profile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var sourceID: UUID?
    @State private var mode: MCPCopyMode = .merge

    private var eligibleSources: [Profile] {
        model.activeProfiles.filter { $0.id != targetProfile.id }
    }

    var body: some View {
        let theme = Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        VStack(alignment: .leading, spacing: 16) {
            Label("Copy MCP Servers to \(targetProfile.name)", systemImage: "doc.on.doc")
                .font(Nebula.prose(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            if eligibleSources.isEmpty {
                Text("Add another active profile before copying MCP servers.")
                    .foregroundStyle(theme.muted)
            } else {
                Picker("Source profile", selection: $sourceID) {
                    ForEach(eligibleSources) { source in
                        Text(source.name).tag(Optional(source.id))
                    }
                }
                Picker("Mode", selection: $mode) {
                    ForEach(MCPCopyMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                Text(mode == .merge
                     ? "Merge adds or updates matching MCP server entries while keeping target-only servers and other settings."
                     : "Replace overwrites only the mcpServers block while preserving all other settings in claude_desktop_config.json.")
                    .font(Nebula.prose(.caption))
                    .foregroundStyle(theme.muted)

                if model.running.contains(targetProfile.id) {
                    Text("\(targetProfile.name) is currently running. Claude must restart to load new MCP servers, and a running window may overwrite the file on exit.")
                        .font(Nebula.prose(.caption, weight: .medium))
                        .foregroundStyle(theme.warning)
                        .padding(10)
                        .background(theme.warningSurface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.warningBorder, lineWidth: 1))
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(NebulaButtonStyle())
                Button("Copy MCP Servers") {
                    if let sourceID, let source = eligibleSources.first(where: { $0.id == sourceID }) {
                        model.copyMCPServers(from: source, to: targetProfile, mode: mode)
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(NebulaButtonStyle(role: .prominent))
                .disabled(sourceID == nil)
            }
        }
        .padding(22)
        .frame(width: 440)
        .font(Nebula.prose(.body))
        .foregroundStyle(theme.star)
        .tint(theme.rose)
        .background(theme.void)
        .onAppear {
            sourceID = eligibleSources.first?.id
        }
    }
}

// MARK: - Ambiguous OAuth Relay Profile Picker Sheet

private struct RelayPickerSheet: View {
    @ObservedObject var model: ProfilesModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let theme = Nebula.theme(colorScheme, contrast: contrast, reduceTransparency: reduceTransparency)
        VStack(alignment: .leading, spacing: 14) {
            Label("Choose profile for sign-in callback", systemImage: "arrow.triangle.branch")
                .font(Nebula.prose(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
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
            HStack {
                Spacer()
                Button("Cancel") { model.cancelPendingRelay() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(NebulaButtonStyle())
            }
        }
        .padding(22)
        .frame(width: 400)
        .font(Nebula.prose(.body))
        .foregroundStyle(theme.star)
        .tint(theme.rose)
        .background(theme.void)
    }
}
