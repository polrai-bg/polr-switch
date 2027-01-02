import AppKit
import Darwin
import ServiceManagement
import Carbon
import CryptoKit

// MARK: - Refresh Snapshot

struct RefreshSnapshot: Sendable {
    let running: Set<UUID>
    let drifted: Set<UUID>
    let profileByPID: [pid_t: UUID]
    let activeProfileID: UUID?
    let statusError: String?
    let cloneVersions: [UUID: String]
    let staleProfiles: Set<UUID>
    let installedVersion: String
    let claudeInstalled: Bool
}

// MARK: - ClaudeLauncher

enum ClaudeLauncher {
    static let bundleIdentifier = "com.anthropic.claudefordesktop"
    static let defaultApp = URL(fileURLWithPath: "/Applications/Claude.app", isDirectory: true)
    private static let customAppPathKey = "CustomClaudeAppPath"
    private static let overrideLock = NSLock()
    private static var _overrideAppURL: URL?

    /// Process-local override (set by CLI `--claude-app` or `POLR_CLAUDE_APP`).
    static var overrideAppURL: URL? {
        get {
            overrideLock.lock()
            defer { overrideLock.unlock() }
            return _overrideAppURL
        }
        set {
            overrideLock.lock()
            _overrideAppURL = newValue?.standardizedFileURL
            overrideLock.unlock()
        }
    }

    static func customAppPath(store: ProfileStore = .standard) -> String? {
        if let stored = store.customClaudeAppPath() {
            return stored
        }
        if let legacy = UserDefaults.standard.string(forKey: customAppPathKey), !legacy.isEmpty {
            try? store.setCustomClaudeAppPath(legacy)
            return legacy
        }
        return nil
    }

    static var customAppPath: String? {
        customAppPath(store: .standard)
    }

    /// Resolves Claude.app: CLI/env override -> locked store setting -> /Applications -> ~/Applications -> Launch Services (excluding managed clones).
    static func resolvedAppURL(store: ProfileStore = .standard) -> URL {
        if let override = overrideAppURL {
            return override
        }
        if let envPath = ProcessInfo.processInfo.environment["POLR_CLAUDE_APP"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            return URL(fileURLWithPath: envPath, isDirectory: true).standardizedFileURL
        }
        if let custom = customAppPath(store: store), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true).standardizedFileURL
        }
        if isValidClaudeApp(at: defaultApp) {
            return defaultApp
        }
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Claude.app", isDirectory: true)
        if isValidClaudeApp(at: userApps) {
            return userApps
        }
        let managedPrefix = store.root.appendingPathComponent("apps", isDirectory: true).standardizedFileURL.path
        for candidate in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleIdentifier) {
            let std = candidate.standardizedFileURL
            if std.path.hasPrefix(managedPrefix) || std.pathComponents.contains(".Trash") {
                continue
            }
            if isValidClaudeApp(at: std) {
                return std
            }
        }
        return defaultApp
    }

    static var app: URL {
        resolvedAppURL(store: .standard)
    }

    static func version(of app: URL) -> String? {
        bundleInfo(app)?["CFBundleShortVersionString"] as? String
    }

    private static func inspectApp(_ url: URL) -> (valid: Bool, version: String?) {
        let standardized = url.standardizedFileURL
        var info = stat()
        guard Darwin.lstat(standardized.path, &info) == 0,
              (info.st_mode & S_IFMT) != S_IFLNK else {
            return (false, nil)
        }
        let executable = standardized.appendingPathComponent("Contents/MacOS/Claude")
        var execInfo = stat()
        guard Darwin.lstat(executable.path, &execInfo) == 0,
              (execInfo.st_mode & S_IFMT) != S_IFLNK,
              FileManager.default.isExecutableFile(atPath: executable.path),
              let plist = bundleInfo(standardized),
              plist["CFBundleIdentifier"] as? String == bundleIdentifier else {
            return (false, nil)
        }
        return (true, plist["CFBundleShortVersionString"] as? String)
    }

    static func validateClaudeApp(at url: URL) throws {
        let standardized = url.standardizedFileURL
        var info = stat()
        guard Darwin.lstat(standardized.path, &info) == 0 else {
            throw ProfileError.message("Claude Desktop was not found at \(standardized.path).")
        }
        guard (info.st_mode & S_IFMT) != S_IFLNK else {
            throw ProfileError.message("Claude.app must not be a symbolic link. Select the actual application bundle.")
        }
        let inspected = inspectApp(standardized)
        guard inspected.valid else {
            throw ProfileError.message("Selected app at \(standardized.path) is not a valid Claude Desktop bundle.")
        }
    }

    static func isValidClaudeApp(at url: URL) -> Bool {
        inspectApp(url).valid
    }

    static func setCustomAppURL(_ url: URL?, store: ProfileStore = .standard) throws {
        guard let url else {
            try store.setCustomClaudeAppPath(nil)
            UserDefaults.standard.removeObject(forKey: customAppPathKey)
            return
        }
        try validateClaudeApp(at: url)
        let path = url.standardizedFileURL.path
        try store.setCustomClaudeAppPath(path)
        UserDefaults.standard.set(path, forKey: customAppPathKey)
    }

    static var isInstalled: Bool {
        isValidClaudeApp(at: app)
    }

    static var version: String {
        let inspected = inspectApp(app)
        guard inspected.valid, let short = inspected.version, !short.isEmpty else {
            return "Not installed"
        }
        return short
    }

    static func cloneVersion(for profile: Profile, store: ProfileStore) -> String? {
        guard !profile.isMain else { return nil }
        let copy = spec(profile, store: store).app
        guard FileManager.default.fileExists(atPath: copy.path) else { return nil }
        return version(of: copy)
    }

    static func isCloneStale(cloneVersion: String?, installedVersion: String) -> Bool {
        guard let cloneVersion, !cloneVersion.isEmpty,
              !installedVersion.isEmpty, installedVersion != "Not installed" else {
            return false
        }
        return compareVersions(cloneVersion, installedVersion) == .orderedAscending
    }

    static func spec(_ profile: Profile, store: ProfileStore) -> LaunchSpec {
        let copy = store.root.appendingPathComponent("apps/\(profile.id.uuidString)/Claude.app", isDirectory: true)
        let appURL = profile.isMain ? resolvedAppURL(store: store) : copy
        let data = profile.isMain ? nil : store.dataURL(profile.id)
        var env: [String: String] = [:]
        if !profile.isMain && profile.resolvedClaudeCodeIsolation == .isolated {
            env["CLAUDE_CONFIG_DIR"] = store.claudeConfigURL(profile.id).path
        }
        return LaunchSpec(app: appURL, data: data, environment: env)
    }

    static func openConfiguration(for spec: LaunchSpec) -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        config.arguments = spec.arguments
        if !spec.environment.isEmpty {
            var merged = config.environment
            for (k, v) in spec.environment {
                merged[k] = v
            }
            config.environment = merged
        }
        return config
    }

    private static func isLivePID(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid, 0) == 0 || errno != ESRCH
    }

    private static func isLiveProcess(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        return isLivePID(app.processIdentifier)
    }

    static func runningClaudeApplications() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
    }

    private static func forEachOwnedProcess(
        _ spec: LaunchSpec,
        _ body: (NSRunningApplication, [String]) throws -> Void
    ) throws {
        for candidate in runningClaudeApplications() {
            guard isLiveProcess(candidate),
                  let path = candidate.executableURL?.path,
                  spec.ownsExecutable(path) else { continue }
            let arguments: [String]
            do {
                arguments = try ProcessArguments.read(candidate.processIdentifier)
            } catch {
                if isLiveProcess(candidate) { throw error }
                continue
            }
            try body(candidate, arguments)
        }
    }

    static func snapshot(
        profiles: [Profile],
        store: ProfileStore,
        frontmostPID: pid_t? = nil
    ) -> RefreshSnapshot {
        let mainAppURL = resolvedAppURL(store: store)
        let inspected = inspectApp(mainAppURL)
        let claudeInstalled = inspected.valid
        let installedVersion = (inspected.valid && (inspected.version?.isEmpty == false))
            ? inspected.version!
            : "Not installed"

        let observations: [ProcessObservation] = runningClaudeApplications().compactMap { app in
            guard isLiveProcess(app), let path = app.executableURL?.path else { return nil }
            return ProcessObservation(pid: app.processIdentifier, executablePath: path)
        }
        let matched = ProcessSnapshotMatcher.match(
            profiles: profiles,
            specForProfile: { spec($0, store: store) },
            processes: observations,
            frontmostPID: frontmostPID,
            readArguments: { try ProcessArguments.read($0) },
            isLiveProcess: { isLivePID($0) }
        )

        var cloneVersions: [UUID: String] = [:]
        var staleProfiles: Set<UUID> = []
        if claudeInstalled {
            for profile in profiles where !profile.isMain && !profile.archived {
                if let cv = cloneVersion(for: profile, store: store) {
                    cloneVersions[profile.id] = cv
                    if isCloneStale(cloneVersion: cv, installedVersion: installedVersion) {
                        staleProfiles.insert(profile.id)
                    }
                }
            }
        }
        return RefreshSnapshot(
            running: matched.running,
            drifted: matched.drifted,
            profileByPID: matched.profileByPID,
            activeProfileID: matched.activeProfileID,
            statusError: matched.statusError,
            cloneVersions: cloneVersions,
            staleProfiles: staleProfiles,
            installedVersion: installedVersion,
            claudeInstalled: claudeInstalled
        )
    }

    static func instances(_ spec: LaunchSpec) throws -> [NSRunningApplication] {
        var found: [NSRunningApplication] = []
        try forEachOwnedProcess(spec) { app, arguments in
            if spec.matches(arguments) { found.append(app) }
        }
        return found
    }

    static func running(_ spec: LaunchSpec) throws -> NSRunningApplication? {
        try instances(spec).first
    }

    static func driftedInstances(_ spec: LaunchSpec) throws -> [NSRunningApplication] {
        var found: [NSRunningApplication] = []
        try forEachOwnedProcess(spec) { app, arguments in
            if spec.isDriftedProcess(arguments) { found.append(app) }
        }
        return found
    }

    private static func terminateProcesses(
        _ apps: [NSRunningApplication],
        maxPolls: Int,
        terminateError: String,
        timeoutError: String
    ) async throws {
        for app in apps {
            guard app.terminate() else {
                throw ProfileError.message(terminateError)
            }
        }
        for _ in 0..<maxPolls {
            if apps.allSatisfy({ !isLiveProcess($0) }) { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard apps.allSatisfy({ !isLiveProcess($0) }) else {
            throw ProfileError.message(timeoutError)
        }
    }

    /// Asks this profile's Claude process to quit. A cancelled quit stays open. This never force-quits.
    @MainActor
    static func quit(_ id: UUID, store: ProfileStore) async throws {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        let profile = try store.profile(id)
        let apps = try instances(spec(profile, store: store))
        guard !apps.isEmpty else { return }
        try await terminateProcesses(
            apps,
            maxPolls: 60,
            terminateError: "Could not ask this Claude window to quit. Close it from that window instead.",
            timeoutError: "Claude is still open for this profile. Finish closing that window if it is asking you to confirm."
        )
    }

    /// Keeps ShipIt from replacing a profile copy. A replaced copy restarts without the profile argument and opens Main's account.
    static func setCopyImmutable(_ appURL: URL, immutable: Bool) throws {
        let parent = appURL.deletingLastPathComponent()
        var info = stat()
        guard lstat(parent.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) != S_IFLNK else {
            throw ProfileError.message("Could not update this profile's Claude copy. Its app folder is locked.")
        }
        var flags = info.st_flags
        if immutable { flags |= UInt32(UF_IMMUTABLE) } else { flags &= ~UInt32(UF_IMMUTABLE) }
        guard flags != info.st_flags else { return }
        guard lchflags(parent.path, flags) == 0 else {
            throw ProfileError.message("Could not update this profile's Claude copy. Its app folder is locked.")
        }
    }

    static func isCopyLocked(_ copy: URL) -> Bool {
        var info = stat()
        return lstat(copy.deletingLastPathComponent().path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
    }

    static func protectCopies(profiles: [Profile], store: ProfileStore, except: Set<UUID> = []) {
        let fm = FileManager.default
        for profile in profiles where !profile.isMain && !profile.archived && !except.contains(profile.id) {
            let copy = spec(profile, store: store).app
            // Check the flag first, so routine polling never holds a lease that a launcher needs.
            guard fm.fileExists(atPath: copy.path), !isCopyLocked(copy),
                  let lease = try? store.operationLease(profile.id) else { continue }
            defer { lease.release() }
            try? setCopyImmutable(copy, immutable: true)
        }
    }

    static func protectCopies(_ store: ProfileStore, except: Set<UUID> = []) {
        guard let profiles = try? store.load() else { return }
        protectCopies(profiles: profiles, store: store, except: except)
    }

    /// Offloads `ProfileArtwork.needsApply` check, unlock, Finder icon apply, and relock to a background task.
    /// Caller must hold `store.operationLease(profile.id)`.
    static func applyArtworkUnlocked(for profile: Profile, store: ProfileStore) async throws {
        guard !profile.isMain else { return }
        let appURL = spec(profile, store: store).app
        try await Task.detached(priority: .userInitiated) {
            guard try ProfileArtwork.needsApply(for: profile, store: store) else { return }
            try setCopyImmutable(appURL, immutable: false)
            defer { try? setCopyImmutable(appURL, immutable: true) }
            try ProfileArtwork.apply(to: profile, store: store)
        }.value
    }

    /// Opens the profile application bundle via Launch Services and verifies its launch arguments.
    @MainActor
    static func openAndVerify(
        _ spec: LaunchSpec,
        existing: NSRunningApplication? = nil,
        mismatchMessage: String
    ) async throws -> pid_t {
        let config = openConfiguration(for: spec)
        let opened = try await NSWorkspace.shared.openApplication(at: spec.app, configuration: config)
        if let existing, opened.processIdentifier != existing.processIdentifier {
            throw ProfileError.message("macOS selected a different Claude process. Close that extra window and reopen the intended profile from this manager.")
        }
        for _ in 0..<20 {
            if !isLiveProcess(opened) { break }
            if let args = try? ProcessArguments.read(opened.processIdentifier), spec.matches(args) {
                return opened.processIdentifier
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw ProfileError.message(mismatchMessage)
    }

    /// The caller must hold this profile's operation lease.
    static func prepareCopy(_ target: URL, from source: URL = app, store: ProfileStore) async throws {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        // Unlock before createDirectory or setAttributes. UF_IMMUTABLE blocks both.
        try setCopyImmutable(target, immutable: false)
        defer { try? setCopyImmutable(target, immutable: true) }
        try store.privateDirectory(parent)
        try store.rejectSymlink(target, message: "The profile app must not be a symbolic link.")
        // The lease rules out a live staging copy, so any that remain are from an interrupted refresh.
        for item in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix("staging-") && item.pathExtension == "app" {
            try? fm.removeItem(at: item)
        }
        let targetInfo = inspectApp(target)
        let sourceInfo = inspectApp(source)
        if targetInfo.valid,
           let current = targetInfo.version,
           let sourceVersion = sourceInfo.version,
           compareVersions(current, sourceVersion) == .orderedSame {
            return
        }
        let stage = parent.appendingPathComponent("staging-\(UUID().uuidString).app")
        let previous = parent.appendingPathComponent("Previous Claude.app")
        defer { try? fm.removeItem(at: stage) }
        try await runLocalTool("/bin/cp", ["-cR", source.path, stage.path])
        try await runLocalTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", stage.path])
        if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
        let replacing = fm.fileExists(atPath: target.path)
        if replacing { try fm.moveItem(at: target, to: previous) }
        do { try fm.moveItem(at: stage, to: target) }
        catch {
            if replacing { try? fm.moveItem(at: previous, to: target) }
            throw error
        }
        if replacing { try? fm.removeItem(at: previous) }
    }

    @MainActor
    static func open(_ id: UUID, store: ProfileStore) async throws -> pid_t {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        let profile = try store.profile(id)
        let mainApp = resolvedAppURL(store: store)
        guard isValidClaudeApp(at: mainApp) else {
            throw ProfileError.message("Claude Desktop was not found at \(mainApp.path). Install or locate Claude.app before opening a profile.")
        }
        if !profile.isMain {
            _ = try store.prepare(id)
            if profile.resolvedClaudeCodeIsolation == .isolated {
                _ = try store.prepareClaudeConfig(id)
            }
        }
        let spec = spec(profile, store: store)
        var existing: NSRunningApplication?
        var drifted: [NSRunningApplication] = []
        try forEachOwnedProcess(spec) { candidate, arguments in
            if LaunchSpec.isHelperProcess(arguments) { return }
            if spec.matches(arguments) {
                existing = existing ?? candidate
            } else if spec.isDriftedProcess(arguments) {
                drifted.append(candidate)
            } else {
                throw ProfileError.message("A Claude window at this app path is using another profile. Quit that window, then reopen it through its named launcher.")
            }
        }
        if !drifted.isEmpty {
            try await terminateProcesses(
                drifted,
                maxPolls: 40,
                terminateError: "This profile's Claude restarted without its account. Quit that window, then open the profile again.",
                timeoutError: "This profile's Claude restarted without its account and would not close. Force quit that window, then open the profile again."
            )
            existing = nil
        }
        if !profile.isMain && existing == nil {
            let legacy = LaunchSpec(app: mainApp, data: store.dataURL(id))
            guard try running(legacy) == nil else {
                throw ProfileError.message("Quit this profile's older Claude window before opening its updated app copy. Its data is preserved.")
            }
            try await prepareCopy(spec.app, from: mainApp, store: store)
            try await applyArtworkUnlocked(for: profile, store: store)
        }
        return try await openAndVerify(
            spec,
            existing: existing,
            mismatchMessage: "This Claude window did not use the intended profile. Quit that window and reopen it using the manager or its named launcher."
        )
    }

    /// Updates a non-Main profile's clone copy on disk (terminating matching and drifted instances first) without opening it.
    @MainActor
    static func updateCopy(_ id: UUID, store: ProfileStore) async throws {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        try await updateCopyHoldingLease(id, store: store)
    }

    @MainActor
    private static func updateCopyHoldingLease(_ id: UUID, store: ProfileStore) async throws {
        let profile = try store.profile(id)
        guard !profile.isMain else {
            throw ProfileError.message("Main uses the installed Claude app directly and does not need a clone update.")
        }
        let mainApp = resolvedAppURL(store: store)
        guard isValidClaudeApp(at: mainApp) else {
            throw ProfileError.message("Claude Desktop was not found at \(mainApp.path). Install or locate Claude.app before updating a profile.")
        }
        let spec = spec(profile, store: store)
        let runningApps = try instances(spec) + driftedInstances(spec)
        if !runningApps.isEmpty {
            try await terminateProcesses(
                runningApps,
                maxPolls: 60,
                terminateError: "Could not ask \(profile.name) to quit for update. Close that window and try again.",
                timeoutError: "\(profile.name) did not close in time. Finish closing that window before updating."
            )
        }
        _ = try store.prepare(id)
        if profile.resolvedClaudeCodeIsolation == .isolated {
            _ = try store.prepareClaudeConfig(id)
        }
        try await prepareCopy(spec.app, from: mainApp, store: store)
        try await applyArtworkUnlocked(for: profile, store: store)
    }

    @MainActor
    @discardableResult
    static func relaunchAndUpdate(_ id: UUID, store: ProfileStore, reopen: Bool = true) async throws -> pid_t? {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        try await updateCopyHoldingLease(id, store: store)
        guard reopen else { return nil }
        let profile = try store.profile(id)
        let spec = spec(profile, store: store)
        return try await openAndVerify(
            spec,
            mismatchMessage: "Updated \(profile.name) did not report the expected profile arguments. Reopen it from the manager."
        )
    }

    @MainActor
    static func setArchived(_ id: UUID, _ archived: Bool, store: ProfileStore) throws {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        guard let profile = try store.load().first(where: { $0.id == id }) else {
            throw ProfileError.message("Profile not found.")
        }
        if archived {
            let legacy = LaunchSpec(app: resolvedAppURL(store: store), data: profile.isMain ? nil : store.dataURL(id))
            guard try running(spec(profile, store: store)) == nil, try running(legacy) == nil else {
                throw ProfileError.message("Quit this profile's Claude window before archiving it. Its data and saved login will be kept.")
            }
        }
        try store.setArchived(id, archived)
    }

    /// Moves a stopped non-Main profile's data, clone, icon, and tracked launchers to macOS Trash after unlocking `UF_IMMUTABLE`.
    @MainActor
    static func moveProfileToTrash(_ id: UUID, store: ProfileStore) async throws {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        guard let profile = try store.load().first(where: { $0.id == id }) else {
            throw ProfileError.message("Profile not found.")
        }
        guard !profile.isMain else {
            throw ProfileError.message("The main profile represents your regular Claude app and cannot be moved to Trash.")
        }
        let currentSpec = spec(profile, store: store)
        let legacy = LaunchSpec(app: resolvedAppURL(store: store), data: store.dataURL(id))
        guard try running(currentSpec) == nil, try running(legacy) == nil else {
            throw ProfileError.message("Quit \(profile.name) before moving it to Trash.")
        }

        try? setCopyImmutable(currentSpec.app, immutable: false)
        let trackedLaunchers = try store.removeProfile(id)

        let fm = FileManager.default
        let itemsToTrash: [URL] = [
            store.appCopyFolderURL(id),
            store.profileFolderURL(id),
            store.iconImageURL(id)
        ] + trackedLaunchers.map { URL(fileURLWithPath: $0) }

        for item in itemsToTrash {
            var st = stat()
            guard Darwin.lstat(item.path, &st) == 0 else { continue }
            guard (st.st_mode & S_IFMT) != S_IFLNK else { continue }
            try fm.trashItem(at: item, resultingItemURL: nil)
        }
    }

    /// Copies a data folder using APFS copy-on-write cloning with automatic fallback to standard recursive copy.
    static func copyFolderAPFS(from source: URL, to destination: URL, store: ProfileStore = .standard) async throws {
        let fm = FileManager.default
        try store.rejectSymlink(source, message: "The source folder must not be a symbolic link.")
        try store.rejectSymlink(destination, message: "The destination folder must not be a symbolic link.")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw ProfileError.message("Source folder was not found at \(source.path).")
        }
        let parent = destination.deletingLastPathComponent()
        try store.privateDirectory(parent)
        let stage = parent.appendingPathComponent(".import-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stage) }
        do {
            try await runLocalTool("/bin/cp", ["-cR", source.path, stage.path])
        } catch {
            try? fm.removeItem(at: stage)
            try await runLocalTool("/bin/cp", ["-R", source.path, stage.path])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stage.path)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
    }
}

// MARK: - ProfileArtwork (Off-Main-Actor Safe & WCAG AA Ink)

enum ProfileArtwork {
    struct IconStamp: Codable, Equatable, Sendable {
        var version = 1
        var text: String
        var position: IconTextPosition
        var color: ProfileColor
        var imageToken: String?

        init(profile: Profile) {
            self.text = profile.resolvedIconText
            self.position = profile.resolvedIconPosition
            self.color = profile.color
            self.imageToken = profile.iconImageToken
        }
    }

    private static let backgroundCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private static let badgeCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func clearCaches() {
        backgroundCache.removeAllObjects()
        badgeCache.removeAllObjects()
    }

    static func stampURL(for profile: Profile, store: ProfileStore) -> URL {
        let app = ClaudeLauncher.spec(profile, store: store).app
        return app.deletingLastPathComponent().appendingPathComponent(".icon-stamp.json")
    }

    static func needsApply(for profile: Profile, store: ProfileStore) throws -> Bool {
        guard !profile.isMain else { return false }
        let app = ClaudeLauncher.spec(profile, store: store).app
        let iconURL = app.appendingPathComponent("Icon\r")
        let stamp = stampURL(for: profile, store: store)
        try store.rejectSymlink(iconURL)
        try store.rejectSymlink(stamp)
        let fm = FileManager.default
        guard fm.fileExists(atPath: iconURL.path),
              let iconAttrs = try? fm.attributesOfItem(atPath: iconURL.path),
              iconAttrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: stamp),
              let stored = try? JSONDecoder().decode(IconStamp.self, from: data) else {
            return true
        }
        return stored != IconStamp(profile: profile)
    }

    static func apply(to profile: Profile, store: ProfileStore) throws {
        guard !profile.isMain else { return }
        let app = ClaudeLauncher.spec(profile, store: store).app
        let iconURL = app.appendingPathComponent("Icon\r")
        let stamp = stampURL(for: profile, store: store)
        try store.rejectSymlink(iconURL)
        try store.rejectSymlink(stamp)
        let bg = cachedBackgroundImage(for: profile, store: store)
        guard let image = image(
            text: profile.resolvedIconText,
            position: profile.resolvedIconPosition,
            color: profile.color,
            backgroundImage: bg,
            size: 512
        ) else {
            throw ProfileError.message("Could not render this profile's Dock icon.")
        }
        guard NSWorkspace.shared.setIcon(image, forFile: app.path, options: []) else {
            throw ProfileError.message("Could not apply this profile's Dock icon. Check the profile app's folder permissions, then try again.")
        }
        // Finder metadata keeps Claude's signed Contents intact; never re-sign Claude.
        if let stampData = try? JSONEncoder().encode(IconStamp(profile: profile)) {
            try? stampData.write(to: stamp, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stamp.path)
        }
    }

    private static func nsColor(from hex: RGBHex) -> NSColor {
        NSColor(srgbRed: hex.red, green: hex.green, blue: hex.blue, alpha: hex.opacity)
    }

    static func color(_ color: ProfileColor) -> NSColor {
        nsColor(from: NebulaPalette.badgeFillHex(for: color))
    }

    static func inkColor(_ color: ProfileColor) -> NSColor {
        nsColor(from: NebulaPalette.badgeInkHex(for: color))
    }

    /// Renders a non-template colored circle dot for the macOS menu bar label.
    static func menuBarDotImage(for color: ProfileColor, diameter: CGFloat = 10) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let img = NSImage(size: size, flipped: false) { rect in
            Self.color(color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func renderBitmap(size: Int, draw: (CGFloat) -> Void) -> NSBitmapImageRep? {
        guard size > 0,
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: size,
                  pixelsHigh: size,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        draw(CGFloat(size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private static func drawAspectFill(_ source: NSImage, in rect: NSRect) {
        guard source.size.width > 0, source.size.height > 0 else { return }
        let imgScale = max(rect.width / source.size.width, rect.height / source.size.height)
        let drawW = source.size.width * imgScale
        let drawH = source.size.height * imgScale
        let drawRect = NSRect(x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
        source.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    /// Renders a single square bitmap, encodes PNG data, and wraps the same bitmap in an NSImage without redundant decoding.
    static func normalizedBackground(from url: URL) throws -> (pngData: Data, image: NSImage) {
        guard let source = NSImage(contentsOf: url),
              source.size.width > 0, source.size.height > 0 else {
            throw ProfileError.message("Could not read that image file. Choose a PNG, JPEG, or HEIC image.")
        }
        let maxRep = source.representations.max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        let srcW = (maxRep?.pixelsWide ?? 0) > 0 ? CGFloat(maxRep!.pixelsWide) : source.size.width
        let srcH = (maxRep?.pixelsHigh ?? 0) > 0 ? CGFloat(maxRep!.pixelsHigh) : source.size.height
        let side = min(1024, max(1, Int(min(srcW, srcH).rounded())))
        guard let bitmap = renderBitmap(size: side, draw: { s in
            drawAspectFill(source, in: NSRect(x: 0, y: 0, width: s, height: s))
        }),
        let pngData = bitmap.representation(using: .png, properties: [:]) else {
            throw ProfileError.message("Could not read that image file. Choose a PNG, JPEG, or HEIC image.")
        }
        let img = NSImage(size: NSSize(width: side, height: side))
        img.addRepresentation(bitmap)
        return (pngData, img)
    }

    static func normalizedBackgroundPNG(from url: URL) throws -> Data {
        try normalizedBackground(from: url).pngData
    }

    static func loadBackgroundImage(for profile: Profile, store: ProfileStore) -> NSImage? {
        guard profile.iconImageToken != nil, let data = store.loadIconImageData(profile.id) else {
            return nil
        }
        return NSImage(data: data)
    }

    private static func backgroundCacheKey(for profile: Profile, store: ProfileStore) -> NSString? {
        guard let token = profile.iconImageToken else { return nil }
        return "\(store.root.path)|\(profile.id.uuidString)|\(token)" as NSString
    }

    private static func badgeCacheKey(for profile: Profile, store: ProfileStore, size: Int) -> NSString {
        "\(store.root.path)|\(profile.id.uuidString)|\(profile.resolvedIconText)|\(profile.resolvedIconPosition.rawValue)|\(profile.color.rawValue)|\(profile.iconImageToken ?? "")|\(size)" as NSString
    }

    static func cachedBackgroundImageIfPresent(for profile: Profile, store: ProfileStore) -> NSImage? {
        guard let key = backgroundCacheKey(for: profile, store: store) else { return nil }
        return backgroundCache.object(forKey: key)
    }

    static func cachedBadgeImageIfPresent(for profile: Profile, store: ProfileStore, size: Int) -> NSImage? {
        badgeCache.object(forKey: badgeCacheKey(for: profile, store: store, size: size))
    }

    static func cachedBackgroundImage(for profile: Profile, store: ProfileStore) -> NSImage? {
        guard let key = backgroundCacheKey(for: profile, store: store) else { return nil }
        if let cached = backgroundCache.object(forKey: key) {
            return cached
        }
        guard let loaded = loadBackgroundImage(for: profile, store: store) else { return nil }
        let cost = Int(loaded.size.width * loaded.size.height * 4)
        backgroundCache.setObject(loaded, forKey: key, cost: max(1, cost))
        return loaded
    }

    static func cachedBadgeImage(for profile: Profile, store: ProfileStore, size: Int) -> NSImage? {
        let key = badgeCacheKey(for: profile, store: store, size: size)
        if let cached = badgeCache.object(forKey: key) {
            return cached
        }
        let bg = cachedBackgroundImage(for: profile, store: store)
        guard let rendered = image(
            text: profile.resolvedIconText,
            position: profile.resolvedIconPosition,
            color: profile.color,
            backgroundImage: bg,
            size: size
        ) else {
            return nil
        }
        badgeCache.setObject(rendered, forKey: key, cost: max(1, size * size * 4))
        return rendered
    }

    private struct SendableImageBox: @unchecked Sendable {
        let image: NSImage?
    }

    static func loadCachedBackgroundImage(for profile: Profile, store: ProfileStore) async -> NSImage? {
        if let hit = cachedBackgroundImageIfPresent(for: profile, store: store) { return hit }
        return await Task.detached(priority: .userInitiated) {
            SendableImageBox(image: cachedBackgroundImage(for: profile, store: store))
        }.value.image
    }

    static func loadCachedBadgeImage(for profile: Profile, store: ProfileStore, size: Int) async -> NSImage? {
        if let hit = cachedBadgeImageIfPresent(for: profile, store: store, size: size) { return hit }
        return await Task.detached(priority: .userInitiated) {
            SendableImageBox(image: cachedBadgeImage(for: profile, store: store, size: size))
        }.value.image
    }

    static func renderBadgeBitmap(
        text: String,
        position: IconTextPosition = .center,
        color: ProfileColor,
        backgroundImage: NSImage? = nil,
        size: Int
    ) -> NSBitmapImageRep? {
        renderBitmap(size: size) { s in
            let rect = NSRect(x: s * 0.08, y: s * 0.08, width: s * 0.84, height: s * 0.84)
            let radius = s * 0.19
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

            NSGraphicsContext.saveGraphicsState()
            clipPath.addClip()
            Self.color(color).setFill()
            clipPath.fill()

            if let backgroundImage {
                drawAspectFill(backgroundImage, in: rect)
            }
            NSGraphicsContext.restoreGraphicsState()

            let borderWidth = max(1, s * 0.01)
            let borderPath = NSBezierPath(
                roundedRect: rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2),
                xRadius: max(0, radius - borderWidth / 2),
                yRadius: max(0, radius - borderWidth / 2)
            )
            borderPath.lineWidth = borderWidth
            NSColor.white.withAlphaComponent(0.18).setStroke()
            borderPath.stroke()

            if !text.isEmpty {
                let baseRatio: CGFloat
                switch text.count {
                case 1: baseRatio = 0.48
                case 2: baseRatio = 0.36
                case 3: baseRatio = 0.28
                case 4: baseRatio = 0.23
                case 5: baseRatio = 0.19
                default: baseRatio = 0.165
                }
                var fontSize = s * baseRatio
                let usableRect = rect.insetBy(dx: rect.width * 0.09, dy: rect.height * 0.09)
                let padX = backgroundImage != nil ? s * 0.045 : 0
                let padY = backgroundImage != nil ? s * 0.025 : 0
                let maxTextWidth = max(1, usableRect.width - padX * 2)
                let maxTextHeight = max(1, usableRect.height - padY * 2)

                let textColor: NSColor = backgroundImage != nil ? NSColor.white : Self.inkColor(color)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: textColor
                ]
                var measured = (text as NSString).size(withAttributes: attrs)
                if measured.width > maxTextWidth || measured.height > maxTextHeight {
                    let factor = min(maxTextWidth / max(1, measured.width), maxTextHeight / max(1, measured.height))
                    fontSize = max(1, fontSize * factor)
                    attrs[.font] = NSFont.systemFont(ofSize: fontSize, weight: .bold)
                    measured = (text as NSString).size(withAttributes: attrs)
                }

                let boxWidth = measured.width + padX * 2
                let boxHeight = measured.height + padY * 2

                let boxX: CGFloat
                switch position {
                case .topLeft, .left, .bottomLeft:
                    boxX = usableRect.minX
                case .top, .center, .bottom:
                    boxX = usableRect.midX - boxWidth / 2
                case .topRight, .right, .bottomRight:
                    boxX = usableRect.maxX - boxWidth
                }

                // AppKit NSBitmapImageRep uses a bottom-left origin (y = 0 at bottom, y = size at top).
                let boxY: CGFloat
                switch position {
                case .topLeft, .top, .topRight:
                    boxY = usableRect.maxY - boxHeight
                case .left, .center, .right:
                    boxY = usableRect.midY - boxHeight / 2
                case .bottomLeft, .bottom, .bottomRight:
                    boxY = usableRect.minY
                }

                if backgroundImage != nil {
                    let boxRect = NSRect(x: boxX, y: boxY, width: boxWidth, height: boxHeight)
                    let pillRadius = min(boxHeight / 2, max(2, s * 0.045))
                    NSColor.black.withAlphaComponent(0.65).setFill()
                    NSBezierPath(roundedRect: boxRect, xRadius: pillRadius, yRadius: pillRadius).fill()
                }

                (text as NSString).draw(at: NSPoint(x: boxX + padX, y: boxY + padY), withAttributes: attrs)
            }
        }
    }

    static func image(
        text: String,
        position: IconTextPosition = .center,
        color: ProfileColor,
        backgroundImage: NSImage? = nil,
        size: Int
    ) -> NSImage? {
        guard let bitmap = renderBadgeBitmap(
            text: text,
            position: position,
            color: color,
            backgroundImage: backgroundImage,
            size: size
        ) else {
            return nil
        }
        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(bitmap)
        return img
    }

    static func png(
        text: String,
        position: IconTextPosition = .center,
        color: ProfileColor,
        backgroundImage: NSImage? = nil,
        size: Int
    ) -> Data? {
        renderBadgeBitmap(
            text: text,
            position: position,
            color: color,
            backgroundImage: backgroundImage,
            size: size
        )?.representation(using: .png, properties: [:])
    }
}

// MARK: - LauncherBundle (Single-Parse Inspection, Shared Icon Builds, Bounded Concurrency)

struct LauncherRefreshReport: Sendable {
    var refreshed: [String] = []
    var missing: [String] = []
    var failed: [(path: String, reason: String)] = []
}

enum LauncherBundle {
    private static let uniqueIconSizes = [16, 32, 64, 128, 256, 512, 1024]
    static let openArgument = "--open-profile"

    /// Exported launchers inherit this key. Launchers from 0.2.x lack it and run their own outdated copy of the open logic.
    private static func delegates(_ info: [String: Any]) -> Bool { (info["POLRLauncherProtocol"] as? Int ?? 0) >= 1 }

    /// Reads and validates a launcher bundle's Info.plist once. Returns `nil` if non-existent, symlinked, or not a regular plist.
    private static func inspectLauncherPlist(at destination: URL) -> [String: Any]? {
        var info = stat()
        guard Darwin.lstat(destination.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        let plistURL = destination.appendingPathComponent("Contents/Info.plist")
        guard Darwin.lstat(plistURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist
    }

    static func manager(for launcherIdentifier: String, in candidates: [URL]) -> URL? {
        let identifier = launcherIdentifier.components(separatedBy: ".profile.")[0]
        return candidates.first {
            guard let info = bundleInfo($0) else { return false }
            return info["CFBundleIdentifier"] as? String == identifier && delegates(info)
        }
    }

    static func isOutdated(_ launcher: URL, for profile: Profile) -> Bool {
        guard let info = inspectLauncherPlist(at: launcher),
              let storedID = info["ProfileID"] as? String,
              storedID == profile.id.uuidString else {
            return false
        }
        return !delegates(info)
    }

    static func outdated(for profile: Profile, identifier: String) -> [URL] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "\(identifier).profile.\(profile.id.uuidString.lowercased())")
            .filter { !$0.pathComponents.contains(".Trash") && isOutdated($0, for: profile) }
    }

    /// Runs the installed manager's code, so a launcher never goes stale when the manager is updated.
    static func findManagerApp() -> URL? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        let name = AppMetadata.displayName
        let candidates = [
            URL(fileURLWithPath: "/Applications/\(name).app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(name).app")
        ]
        return manager(for: identifier, in: candidates)
    }

    static func openThroughManager(_ id: UUID) async throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let identifier = (info["CFBundleIdentifier"] as? String ?? "").components(separatedBy: ".profile.")[0]
        let name = AppMetadata.displayName
        let candidates = [URL(fileURLWithPath: "/Applications/\(name).app"),
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(name).app")]
            + NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
        guard let app = manager(for: identifier, in: candidates),
              let executable = bundleInfo(app)?["CFBundleExecutable"] as? String else {
            throw ProfileError.message("Install the current \(name) in Applications, then open this launcher again.")
        }
        try await runOpener(app.appendingPathComponent("Contents/MacOS/\(executable)"), id)
    }

    /// The opener prints its error to standard output, since system frameworks also log to standard error.
    static func runOpener(_ executable: URL, _ id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = Process()
            let output = Pipe()
            task.executableURL = executable
            task.arguments = [openArgument, id.uuidString]
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            task.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    try? output.fileHandleForReading.close()
                    continuation.resume()
                    return
                }
                let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
                try? output.fileHandleForReading.close()
                let text = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(throwing: ProfileError.message(text.isEmpty ? "The profile manager stopped before Claude opened. Try again." : text))
            }
            do { try task.run() }
            catch { task.terminationHandler = nil; continuation.resume(throwing: error) }
        }
    }

    static func canReplace(at destination: URL, forProfileID profileID: UUID? = nil) -> Bool {
        var info = stat()
        if Darwin.lstat(destination.path, &info) != 0 { return errno == ENOENT }
        guard let plist = inspectLauncherPlist(at: destination),
              let storedID = plist["ProfileID"] as? String,
              let parsedID = UUID(uuidString: storedID) else {
            return false
        }
        if let profileID {
            return parsedID == profileID
        }
        return true
    }

    static func isStale(at destination: URL, comparedTo metadata: AppMetadata) -> Bool {
        guard let plist = inspectLauncherPlist(at: destination),
              let short = plist["CFBundleShortVersionString"] as? String,
              let build = plist["CFBundleVersion"] as? String else {
            return false
        }
        if compareVersions(short, metadata.shortVersion) == .orderedAscending { return true }
        if compareVersions(build, metadata.bundleVersion) == .orderedAscending { return true }
        return false
    }

    /// Builds `Profile.icns` once into `directory` so multi-launcher refreshes avoid repeating 7 bitmap renders and `iconutil`.
    static func buildIconFile(for profile: Profile, store: ProfileStore, in directory: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager()
            let iconset = directory.appendingPathComponent("Profile-\(UUID().uuidString).iconset", isDirectory: true)
            let icnsURL = directory.appendingPathComponent("Profile-\(UUID().uuidString).icns")
            try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: iconset) }

            let backgroundImage = ProfileArtwork.loadBackgroundImage(for: profile, store: store)
            var renderedBySize: [Int: Data] = [:]
            renderedBySize.reserveCapacity(uniqueIconSizes.count)
            for px in uniqueIconSizes {
                guard let png = ProfileArtwork.png(
                    text: profile.resolvedIconText,
                    position: profile.resolvedIconPosition,
                    color: profile.color,
                    backgroundImage: backgroundImage,
                    size: px
                ) else {
                    throw ProfileError.message("Could not create the profile icon.")
                }
                renderedBySize[px] = png
            }

            for size in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    guard let png = renderedBySize[size * scale] else {
                        throw ProfileError.message("Could not create the profile icon.")
                    }
                    let suffix = scale == 2 ? "@2x" : ""
                    try png.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
                }
            }
            try await runLocalTool("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", icnsURL.path])
            return icnsURL
        }.value
    }

    static func export(
        _ profile: Profile,
        to destination: URL,
        store: ProfileStore = .standard,
        executableURL: URL? = Bundle.main.executableURL,
        info: [String: Any]? = Bundle.main.infoDictionary,
        prebuiltICNS: URL? = nil,
        skipInitialCanReplace: Bool = false
    ) async throws {
        guard let source = executableURL else {
            throw ProfileError.message("Could not locate the POLR Switch executable to create a launcher.")
        }
        if !skipInitialCanReplace {
            guard canReplace(at: destination, forProfileID: profile.id) else {
                throw ProfileError.message("Choose a new launcher filename. Existing files are never overwritten.")
            }
        }
        let metadata = try AppMetadata(info: info ?? [:])
        let plistData = try PropertyListSerialization.data(fromPropertyList: metadata.launcherInfo(profile), format: .xml, options: 0)
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager()
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".profile-\(UUID().uuidString).app")
            defer { try? fm.removeItem(at: stage) }
            let macos = stage.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let resources = stage.appendingPathComponent("Contents/Resources", isDirectory: true)
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: macos.appendingPathComponent(metadata.executable))
            try plistData.write(to: stage.appendingPathComponent("Contents/Info.plist"))

            let targetICNS = resources.appendingPathComponent("Profile.icns")
            if let prebuiltICNS {
                try fm.copyItem(at: prebuiltICNS, to: targetICNS)
            } else {
                let built = try await buildIconFile(for: profile, store: store, in: stage)
                try fm.moveItem(at: built, to: targetICNS)
            }

            try await runLocalTool("/usr/bin/codesign", ["--force", "--sign", "-", stage.path])
            try await runLocalTool("/usr/bin/codesign", ["--verify", "--strict", stage.path])
            var existingInfo = stat()
            if Darwin.lstat(destination.path, &existingInfo) == 0 {
                guard canReplace(at: destination, forProfileID: profile.id) else {
                    throw ProfileError.message("Choose a new launcher filename. Existing files are never overwritten.")
                }
                _ = try fm.replaceItemAt(destination, withItemAt: stage)
            } else {
                try fm.moveItem(at: stage, to: destination)
            }
        }.value
    }

    static func refreshAll(
        for profile: Profile,
        store: ProfileStore = .standard,
        executableURL: URL? = Bundle.main.executableURL,
        info: [String: Any]? = Bundle.main.infoDictionary
    ) async -> LauncherRefreshReport {
        var report = LauncherRefreshReport()
        let fm = FileManager.default
        var validTargets: [(path: String, url: URL)] = []

        for path in profile.trackedLauncherPaths {
            let url = URL(fileURLWithPath: path)
            var infoStat = stat()
            if Darwin.lstat(url.path, &infoStat) != 0 {
                if errno == ENOENT {
                    report.missing.append(path)
                } else {
                    report.failed.append((path, "Could not inspect launcher at \(url.lastPathComponent)."))
                }
                continue
            }
            guard canReplace(at: url, forProfileID: profile.id) else {
                report.failed.append((path, "\(url.lastPathComponent) is no longer a launcher for \(profile.name)."))
                continue
            }
            guard fm.isWritableFile(atPath: url.deletingLastPathComponent().path) else {
                report.failed.append((path, "Folder for \(url.lastPathComponent) is not writable."))
                continue
            }
            validTargets.append((path, url))
        }

        guard !validTargets.isEmpty else { return report }

        let tempDir = fm.temporaryDirectory.appendingPathComponent("polr-icns-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sharedICNS: URL
        do {
            sharedICNS = try await buildIconFile(for: profile, store: store, in: tempDir)
        } catch {
            for item in validTargets {
                report.failed.append((item.path, error.localizedDescription))
            }
            return report
        }

        // Bounded concurrency (cap 3) across sibling launchers for this profile.
        let concurrencyCap = 3
        let infoCopy = info
        let execCopy = executableURL
        await withTaskGroup(of: (path: String, error: String?).self) { group in
            var nextIdx = 0
            func enqueueNext() {
                guard nextIdx < validTargets.count else { return }
                let target = validTargets[nextIdx]
                nextIdx += 1
                group.addTask {
                    do {
                        try await export(
                            profile,
                            to: target.url,
                            store: store,
                            executableURL: execCopy,
                            info: infoCopy,
                            prebuiltICNS: sharedICNS,
                            skipInitialCanReplace: true
                        )
                        return (target.path, nil)
                    } catch {
                        return (target.path, error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(concurrencyCap, validTargets.count) {
                enqueueNext()
            }
            for await outcome in group {
                if let err = outcome.error {
                    report.failed.append((outcome.path, err))
                } else {
                    report.refreshed.append(outcome.path)
                }
                enqueueNext()
            }
        }
        return report
    }
}

// MARK: - Login Item Manager

enum LoginItemStatus: Equatable, Sendable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
}

protocol LoginItemService {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

struct SystemLoginItemService: LoginItemService {
    var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
final class LoginItemManager {
    private let service: LoginItemService

    init(service: LoginItemService = SystemLoginItemService()) {
        self.service = service
    }

    var status: LoginItemStatus { service.status }
    var isEnabled: Bool { service.status == .enabled }
    var requiresApproval: Bool { service.status == .requiresApproval }

    func setEnabled(_ enabled: Bool) throws -> LoginItemStatus {
        if enabled {
            try service.register()
        } else {
            try service.unregister()
        }
        return service.status
    }

    func openSystemSettings() {
        service.openSystemSettings()
    }
}

// MARK: - OAuth Relay Controller

enum OAuthRelayController {
    private static let claudeProbeURL = URL(string: "claude://oauth-check")!

    nonisolated static func currentHandlerURL() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: claudeProbeURL)
    }

    nonisolated static func isPOLRSwitchDefaultHandler() -> Bool {
        guard let current = currentHandlerURL()?.standardizedFileURL else { return false }
        return current == Bundle.main.bundleURL.standardizedFileURL
    }

    @MainActor
    static func claimScheme() async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "claude")
    }

    @MainActor
    static func restoreClaudeHandler(store: ProfileStore = .standard) async throws {
        let appURL = ClaudeLauncher.resolvedAppURL(store: store)
        guard ClaudeLauncher.isValidClaudeApp(at: appURL) else { return }
        try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "claude")
    }

    @MainActor
    static func forward(_ url: URL, to profile: Profile, store: ProfileStore) async throws {
        guard ClaudeRelayRouter.isSupportedCallbackURL(url) else {
            throw ProfileError.message("Unsupported callback URL scheme.")
        }
        let spec = ClaudeLauncher.spec(profile, store: store)
        let config = ClaudeLauncher.openConfiguration(for: spec)
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: spec.app, configuration: config)
        } catch {
            let safeURL = ClaudeRelayRouter.redactedURLDescription(url)
            throw ProfileError.message("Could not deliver sign-in callback (\(safeURL)) to \(profile.name). Try email-code sign-in instead.")
        }
    }
}

// MARK: - Global HotKey Manager (with Conflict Reporting)

@MainActor
final class GlobalHotKeyManager {
    enum Action {
        case toggleManager
        case openSlot(Int)
        case openProfile(UUID)
    }

    private static let signature: OSType = 0x504F4C52 // "POLR"
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var actionsByID: [UInt32: Action] = [:]
    private var onTrigger: ((Action) -> Void)?

    // Carbon virtual key codes for digits 1..9 and M
    static let digitKeyCodes: [UInt32] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
    static let mKeyCode: UInt32 = 46

    /// Returns human-readable labels for any shortcuts that macOS refused to register (conflicts).
    @discardableResult
    func configure(
        enabled: Bool,
        profiles: [Profile],
        onTrigger: @escaping (Action) -> Void
    ) -> [String] {
        unregisterAll()
        self.onTrigger = onTrigger
        guard enabled else { return [] }
        installHandlerIfNeeded()

        var conflicts: [String] = []
        var nextID: UInt32 = 1
        // ⌃⌥⌘M to toggle manager window
        if !register(
            id: nextID,
            keyCode: Self.mKeyCode,
            modifiers: UInt32(controlKey | optionKey | cmdKey),
            action: .toggleManager
        ) {
            conflicts.append("⌃⌥⌘M")
        }
        nextID += 1

        // ⌃⌥1 .. ⌃⌥9 for active profiles in order
        for slot in 0..<Self.digitKeyCodes.count {
            if !register(
                id: nextID,
                keyCode: Self.digitKeyCodes[slot],
                modifiers: UInt32(controlKey | optionKey),
                action: .openSlot(slot)
            ) {
                conflicts.append("⌃⌥\(slot + 1)")
            }
            nextID += 1
        }

        // Custom per-profile shortcuts
        for profile in profiles where !profile.archived {
            if let shortcut = profile.shortcut {
                if !register(
                    id: nextID,
                    keyCode: shortcut.keyCode,
                    modifiers: shortcut.modifiers,
                    action: .openProfile(profile.id)
                ) {
                    conflicts.append("\(shortcut.displayLabel) (\(profile.name))")
                }
                nextID += 1
            }
        }
        return conflicts
    }

    static func isReservedShortcut(keyCode: UInt32, modifiers: UInt32) -> Bool {
        let ctrlOpt = UInt32(controlKey | optionKey)
        let ctrlOptCmd = UInt32(controlKey | optionKey | cmdKey)
        if keyCode == mKeyCode && modifiers == ctrlOptCmd { return true }
        if digitKeyCodes.contains(keyCode) && modifiers == ctrlOpt { return true }
        return false
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else { return noErr }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            Task { @MainActor in
                if let action = manager.actionsByID[id] {
                    manager.onTrigger?(action)
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, selfPtr, &eventHandlerRef)
    }

    @discardableResult
    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: Action) -> Bool {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
            actionsByID[id] = action
            return true
        }
        return false
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        actionsByID.removeAll()
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }
}

// MARK: - Signature-Preserving Notification Click Router

@MainActor
final class NotificationClickRouter {
    enum Status: String {
        case disabled
        case idle
        case active
        case backoff
    }

    private(set) var status: Status = .idle
    private var tracker = NotificationRouteTracker()
    private var process: Process?
    private var restartTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var lineBuffer = Data()
    private var isEnabled = true
    private var activeRunningCount = 0

    func update(enabled: Bool, runningProfileCount: Int) {
        self.isEnabled = enabled
        self.activeRunningCount = runningProfileCount
        if !enabled {
            stop()
            status = .disabled
            return
        }
        if runningProfileCount >= 2 {
            if process == nil && restartTask == nil && consecutiveFailures < 4 {
                startLogStream()
            }
        } else {
            stop()
            status = .idle
        }
    }

    func stop() {
        restartTask?.cancel()
        restartTask = nil
        if let proc = process {
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }
        lineBuffer.removeAll(keepingCapacity: false)
    }

    private func startLogStream() {
        stop()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "stream",
            "--style", "compact",
            "--predicate", "process == \"usernoted\" AND eventMessage CONTAINS \"com.anthropic.claudefordesktop\""
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor [weak self] in
                self?.consume(chunk)
            }
        }
        proc.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            Task { @MainActor [weak self] in
                self?.handleStreamExit()
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.status = .active
            self.consecutiveFailures = 0
        } catch {
            self.process = nil
            self.status = .backoff
            self.consecutiveFailures += 1
        }
    }

    private func consume(_ chunk: Data) {
        lineBuffer.append(chunk)
        let newline: UInt8 = 0x0A
        while let idx = lineBuffer.firstIndex(of: newline) {
            let lineData = lineBuffer[..<idx]
            lineBuffer.removeSubrange(...idx)
            let line = String(decoding: lineData, as: UTF8.self)
            handleLine(line)
        }
        if lineBuffer.count > 16_384 {
            lineBuffer.removeAll(keepingCapacity: true)
        }
    }

    private func handleLine(_ line: String) {
        guard let event = UserNotedLogParser.parseLine(line) else { return }
        switch event {
        case .posted(let identifier, let pid):
            tracker.recordPost(identifier: identifier, pid: pid)
        case .clicked(let identifier):
            guard let targetPID = tracker.consumeClick(identifier: identifier) else { return }
            activateIfDifferent(targetPID: targetPID)
        }
    }

    private func activateIfDifferent(targetPID: pid_t) {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.bundleIdentifier == ClaudeLauncher.bundleIdentifier,
              frontmost.processIdentifier != targetPID else {
            return
        }
        guard let targetApp = NSRunningApplication(processIdentifier: targetPID),
              !targetApp.isTerminated,
              targetApp.bundleIdentifier == ClaudeLauncher.bundleIdentifier else {
            return
        }
        _ = targetApp.activate(options: [])
    }

    private func handleStreamExit() {
        process = nil
        guard isEnabled && activeRunningCount >= 2 else {
            status = isEnabled ? .idle : .disabled
            return
        }
        consecutiveFailures += 1
        if consecutiveFailures >= 4 {
            status = .backoff
            return
        }
        status = .backoff
        let delaySeconds = Int(pow(2.0, Double(consecutiveFailures - 1)))
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled else { return }
            self?.restartTask = nil
            if let self, self.isEnabled && self.activeRunningCount >= 2 {
                self.startLogStream()
            }
        }
    }
}

// MARK: - Guided Uninstall Controller

@MainActor
enum UninstallController {
    static func uninstall(
        store: ProfileStore,
        loginItemManager: LoginItemManager? = nil,
        restoreClaudeHandler: Bool = true
    ) async throws {
        let profiles = (try? store.load()) ?? []
        let snap = ClaudeLauncher.snapshot(profiles: profiles, store: store)
        guard snap.running.isEmpty && snap.drifted.isEmpty else {
            throw ProfileError.message("Quit all running Claude profiles before uninstalling POLR Switch.")
        }

        let manager = loginItemManager ?? LoginItemManager()
        _ = try? manager.setEnabled(false)
        if restoreClaudeHandler {
            try? await OAuthRelayController.restoreClaudeHandler(store: store)
        }

        let fm = FileManager.default
        var trackedLaunchers: Set<String> = []
        for profile in profiles {
            if !profile.isMain {
                let copy = ClaudeLauncher.spec(profile, store: store).app
                try? ClaudeLauncher.setCopyImmutable(copy, immutable: false)
            }
            for path in profile.trackedLauncherPaths {
                trackedLaunchers.insert(path)
            }
        }

        for path in trackedLaunchers {
            let url = URL(fileURLWithPath: path)
            var st = stat()
            guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { continue }
            try? fm.trashItem(at: url, resultingItemURL: nil)
        }

        var rootStat = stat()
        if Darwin.lstat(store.root.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) != S_IFLNK {
            try fm.trashItem(at: store.root, resultingItemURL: nil)
        }
    }
}

// MARK: - CLI Symlink Installer

enum CLISymlinkInstaller {
    static func install(
        cliBinaryURL: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/polr-switch")
    ) throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: cliBinaryURL.path) else {
            throw ProfileError.message("The bundled polr-switch CLI binary was not found inside POLR Switch.app.")
        }

        let candidates: [URL] = [
            URL(fileURLWithPath: "/usr/local/bin/polr-switch"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/polr-switch")
        ]

        var lastError: Error?
        for target in candidates {
            let dir = target.deletingLastPathComponent()
            do {
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                guard fm.isWritableFile(atPath: dir.path) else { continue }
                var st = stat()
                if Darwin.lstat(target.path, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFLNK else {
                        throw ProfileError.message("Refusing to overwrite existing non-symlink file at \(target.path).")
                    }
                    try fm.removeItem(at: target)
                }
                try fm.createSymbolicLink(at: target, withDestinationURL: cliBinaryURL)
                return target
            } catch {
                lastError = error
                if target == candidates.first && (error is ProfileError) {
                    throw error
                }
            }
        }
        throw lastError ?? ProfileError.message("Could not write a symlink to /usr/local/bin or ~/.local/bin.")
    }
}

// MARK: - Error Mapper

enum ErrorMapper {
    static func map(
        _ error: Error,
        title: String,
        canRetry: Bool = false,
        canRestoreBackup: Bool = false,
        releasePageURL: URL? = nil
    ) -> PresentedError {
        var actions: [RecoveryActionKind] = []
        if canRetry { actions.append(.retry) }
        if canRestoreBackup { actions.append(.restoreBackup) }
        if releasePageURL != nil { actions.append(.openReleasePage) }
        actions.append(.copyDiagnostics)

        if let toolErr = error as? LocalToolError {
            let summary: String
            switch toolErr.toolName {
            case "codesign":
                summary = "macOS code signature verification failed. Check that Claude Desktop is intact and try again."
            case "cp":
                summary = "Could not copy files on disk. Check available disk space and folder permissions."
            case "iconutil":
                summary = "Could not build the macOS icon bundle for this profile."
            case "ditto":
                summary = "Could not unpack the downloaded release archive."
            case "spctl":
                summary = "macOS Gatekeeper rejected the downloaded app signature."
            default:
                summary = "A local system command (\(toolErr.toolName)) failed while completing this action."
            }
            let details = "Tool: \(toolErr.toolName)\nExit code: \(toolErr.exitCode)\nOutput:\n\(toolErr.output.isEmpty ? "(no output)" : toolErr.output)"
            if !actions.contains(.copyDetails) { actions.insert(.copyDetails, at: min(1, actions.count)) }
            return PresentedError(
                title: title,
                summary: summary,
                technicalDetails: details,
                recoveryActions: actions,
                releasePageURL: releasePageURL
            )
        }

        if let profileErr = error as? ProfileError {
            let summary = profileErr.localizedDescription
            var finalActions = actions
            if profileErr.isCorruptRegistry && canRestoreBackup && !finalActions.contains(.restoreBackup) {
                finalActions.insert(.restoreBackup, at: 0)
            }
            return PresentedError(
                title: title,
                summary: summary,
                technicalDetails: nil,
                recoveryActions: finalActions,
                releasePageURL: releasePageURL
            )
        }

        if let urlErr = error as? URLError {
            let summary: String
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost:
                summary = "No internet connection is available. Check your network and try again."
            case .timedOut:
                summary = "The network request timed out. Try again shortly."
            default:
                summary = "Could not complete the network request."
            }
            let details = "URLError (\(urlErr.code.rawValue)): \(urlErr.localizedDescription)"
            return PresentedError(
                title: title,
                summary: summary,
                technicalDetails: details,
                recoveryActions: actions,
                releasePageURL: releasePageURL
            )
        }

        let nsErr = error as NSError
        let summary: String
        if nsErr.domain == NSCocoaErrorDomain {
            summary = "macOS could not read or write the required file. Check folder permissions and disk space."
        } else if nsErr.domain.lowercased().contains("servicemanagement") || nsErr.domain.contains("SMAppService") {
            summary = "macOS could not update Login Items. Open System Settings > General > Login Items to manage POLR Switch."
        } else {
            summary = nsErr.localizedDescription
        }
        let details = "Domain: \(nsErr.domain)\nCode: \(nsErr.code)\nDescription: \(nsErr.localizedDescription)"
        return PresentedError(
            title: title,
            summary: summary,
            technicalDetails: details,
            recoveryActions: actions,
            releasePageURL: releasePageURL
        )
    }
}

// MARK: - App Updater

enum UpdateMode: String, CaseIterable, Sendable {
    case automatic = "Automatic"
    case askFirst = "Ask First"
    case off = "Off"
}

struct ReleaseInfo: Equatable, Sendable {
    let version: String
    let zipURL: URL
    let sha256URL: URL?
    let releasePageURL: URL
}

enum AppUpdater {
    private static let modeKey = "UpdateCheckMode"
    private static let lastCheckKey = "LastUpdateCheckDate"
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/polrai-bg/polr-switch/releases/latest")!

    static var mode: UpdateMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: modeKey),
                  let parsed = UpdateMode(rawValue: raw) else {
                return .askFirst
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: modeKey)
        }
    }

    static var shouldRunDailyCheck: Bool {
        guard mode != .off else { return false }
        guard let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date else { return true }
        return Date().timeIntervalSince(last) >= 86_400
    }

    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func parseExpectedSHA256(from text: String) -> String? {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .first
            .map(String.init)
        guard let token, token.count == 64,
              token.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return token.lowercased()
    }

    static func canReplaceCurrentBundle(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent().path
        return FileManager.default.isWritableFile(atPath: parent)
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let html_url: URL
        let assets: [Asset]
    }

    static func checkLatestRelease(currentVersion: String = AppMetadata.displayVersion) async throws -> ReleaseInfo? {
        var request = URLRequest(url: latestReleaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("POLR-Switch/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProfileError.message("Could not reach GitHub Releases to check for updates.")
        }
        UserDefaults.standard.set(Date(), forKey: lastCheckKey)
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        let remoteVersion = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard compareVersions(currentVersion, remoteVersion) == .orderedAscending else {
            return nil
        }
        guard let zipAsset = release.assets.first(where: { $0.name.hasSuffix("-macOS-arm64.zip") }) else {
            return nil
        }
        let shaAsset = release.assets.first(where: { $0.name == zipAsset.name + ".sha256" })
        return ReleaseInfo(
            version: remoteVersion,
            zipURL: zipAsset.browser_download_url,
            sha256URL: shaAsset?.browser_download_url,
            releasePageURL: release.html_url
        )
    }

    static func downloadAndInstall(_ release: ReleaseInfo) async throws {
        let currentBundle = Bundle.main.bundleURL
        guard canReplaceCurrentBundle(bundleURL: currentBundle) else {
            throw ProfileError.message("POLR Switch is running from a read-only or translocated location. Move POLR Switch.app to Applications, or download the update manually from GitHub Releases.")
        }
        guard let shaURL = release.sha256URL else {
            throw ProfileError.message("Release \(release.version) is missing a SHA-256 checksum file and was rejected.")
        }
        let (shaData, _) = try await URLSession.shared.data(from: shaURL)
        guard let expectedHash = parseExpectedSHA256(from: String(decoding: shaData, as: UTF8.self)) else {
            throw ProfileError.message("Release \(release.version) has an invalid SHA-256 checksum file.")
        }
        let (zipData, _) = try await URLSession.shared.data(from: release.zipURL)
        guard sha256Hex(of: zipData) == expectedHash else {
            throw ProfileError.message("Downloaded archive checksum did not match release \(release.version). Update aborted.")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("polr-switch-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let zipFile = tempDir.appendingPathComponent("update.zip")
        try zipData.write(to: zipFile, options: .atomic)
        try await runLocalTool("/usr/bin/ditto", ["-x", "-k", zipFile.path, tempDir.path])

        let extractedApp = tempDir.appendingPathComponent("\(AppMetadata.displayName).app")
        guard fm.fileExists(atPath: extractedApp.path) else {
            throw ProfileError.message("Downloaded update archive did not contain \(AppMetadata.displayName).app.")
        }
        try await runLocalTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", extractedApp.path])
        try await runLocalTool("/usr/sbin/spctl", ["--assess", "--type", "execute", extractedApp.path])

        _ = try fm.replaceItemAt(currentBundle, withItemAt: extractedApp)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: currentBundle, configuration: config)
        await MainActor.run { NSApp.terminate(nil) }
    }
}
