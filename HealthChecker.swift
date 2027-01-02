import Foundation
import AppKit

enum HealthSeverity: String, Codable, Equatable, Sendable {
    case ok
    case warning
    case error
}

enum HealthCheckID: String, Codable, CaseIterable, Equatable, Sendable {
    case claudeApp
    case registryAndBackups
    case launchers
    case cloneLocks
    case dockPins
    case worktreeReaping
}

struct HealthCheckItem: Identifiable, Codable, Equatable, Sendable {
    let id: HealthCheckID
    let title: String
    let severity: HealthSeverity
    let message: String
    let canRepair: Bool
    let repairLabel: String?
}

struct HealthReport: Codable, Equatable, Sendable {
    let checks: [HealthCheckItem]

    var hasErrors: Bool { checks.contains(where: { $0.severity == .error }) }
    var hasWarnings: Bool { checks.contains(where: { $0.severity == .warning }) }
    var isHealthy: Bool { !hasErrors }
}

enum HealthChecker {
    static let recommendedWorktreeReapHours = 720 // 30 days to prevent 24-hour multi-instance reaping

    static func defaultDockPlistURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.dock.plist")
    }

    static func run(
        store: ProfileStore,
        mainConfigRoot: URL? = nil,
        dockPlistURL: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        metadata: AppMetadata? = (Bundle.main.infoDictionary.flatMap { try? AppMetadata(info: $0) })
    ) -> HealthReport {
        var checks: [HealthCheckItem] = []

        // 1. Claude.app installation & bundle validation
        let resolvedApp = ClaudeLauncher.resolvedAppURL(store: store)
        do {
            try ClaudeLauncher.validateClaudeApp(at: resolvedApp)
            let ver = ClaudeLauncher.version(of: resolvedApp) ?? "unknown"
            checks.append(HealthCheckItem(
                id: .claudeApp,
                title: "Claude Desktop",
                severity: .ok,
                message: "Valid Claude.app (\(ver)) at \(resolvedApp.path).",
                canRepair: false,
                repairLabel: nil
            ))
        } catch {
            checks.append(HealthCheckItem(
                id: .claudeApp,
                title: "Claude Desktop",
                severity: .error,
                message: error.localizedDescription,
                canRepair: false,
                repairLabel: nil
            ))
        }

        // 2. Registry validity & backup availability (including profiles.json.bak fallback)
        var loadedProfiles: [Profile] = []
        do {
            loadedProfiles = try store.load()
            let backupCount = store.backupFiles().count
            let hasFallback = FileManager.default.fileExists(atPath: store.backupURL.path)
            checks.append(HealthCheckItem(
                id: .registryAndBackups,
                title: "Profile Registry & Backups",
                severity: .ok,
                message: "\(loadedProfiles.count) profile(s) loaded; \(backupCount) rotating backup(s)\(hasFallback ? " + profiles.json.bak" : "").",
                canRepair: false,
                repairLabel: nil
            ))
        } catch {
            let canRestore = store.hasValidBackup()
            checks.append(HealthCheckItem(
                id: .registryAndBackups,
                title: "Profile Registry & Backups",
                severity: .error,
                message: error.localizedDescription,
                canRepair: canRestore,
                repairLabel: canRestore ? "Restore Backup" : nil
            ))
        }

        // 3. Outdated or stale exported launchers
        var staleCount = 0
        var outdatedCount = 0
        for profile in loadedProfiles where !profile.archived {
            if let identifier = bundleIdentifier {
                outdatedCount += LauncherBundle.outdated(for: profile, identifier: identifier).count
            }
            if let metadata {
                for path in profile.trackedLauncherPaths {
                    let url = URL(fileURLWithPath: path)
                    if FileManager.default.fileExists(atPath: url.path),
                       LauncherBundle.isStale(at: url, comparedTo: metadata) {
                        staleCount += 1
                    }
                }
            }
        }
        if outdatedCount > 0 || staleCount > 0 {
            checks.append(HealthCheckItem(
                id: .launchers,
                title: "Exported Dock Launchers",
                severity: .warning,
                message: "\(outdatedCount) outdated and \(staleCount) stale exported launcher(s) found.",
                canRepair: true,
                repairLabel: "Refresh Launchers"
            ))
        } else {
            checks.append(HealthCheckItem(
                id: .launchers,
                title: "Exported Dock Launchers",
                severity: .ok,
                message: "All tracked launchers are up to date.",
                canRepair: false,
                repairLabel: nil
            ))
        }

        // 4. UF_IMMUTABLE (uchg) clone folder lock status
        var unlockedProfiles: [Profile] = []
        let fm = FileManager.default
        for profile in loadedProfiles where !profile.isMain && !profile.archived {
            let copy = ClaudeLauncher.spec(profile, store: store).app
            if fm.fileExists(atPath: copy.path), !ClaudeLauncher.isCopyLocked(copy) {
                unlockedProfiles.append(profile)
            }
        }
        if !unlockedProfiles.isEmpty {
            checks.append(HealthCheckItem(
                id: .cloneLocks,
                title: "Profile Clone Protection (uchg)",
                severity: .warning,
                message: "\(unlockedProfiles.count) profile clone folder(s) are unlocked and could be overwritten by Claude's updater.",
                canRepair: true,
                repairLabel: "Lock Folders"
            ))
        } else {
            checks.append(HealthCheckItem(
                id: .cloneLocks,
                title: "Profile Clone Protection (uchg)",
                severity: .ok,
                message: "All existing profile clone folders are locked.",
                canRepair: false,
                repairLabel: nil
            ))
        }

        // 5. Wrongly pinned runtime-clone Dock tiles
        let dockURL = dockPlistURL ?? defaultDockPlistURL()
        let badDockPaths = findBadDockPins(in: dockURL, store: store)
        if !badDockPaths.isEmpty {
            checks.append(HealthCheckItem(
                id: .dockPins,
                title: "Dock Pins",
                severity: .warning,
                message: "\(badDockPaths.count) runtime Claude clone(s) are pinned directly to the Dock. Pin exported launchers instead so profile arguments are preserved.",
                canRepair: true,
                repairLabel: "Unpin Runtime Clones"
            ))
        } else {
            checks.append(HealthCheckItem(
                id: .dockPins,
                title: "Dock Pins",
                severity: .ok,
                message: "No runtime Claude clones are pinned directly to the Dock.",
                canRepair: false,
                repairLabel: nil
            ))
        }

        // 6. Multi-instance worktree reaping guard (ccWorktreeReapAfterHours)
        let activeProfiles = loadedProfiles.filter { !$0.archived }
        var missingWorktreeGuard: [Profile] = []
        if activeProfiles.count >= 2 {
            for profile in activeProfiles {
                let configURL = store.mcpConfigURL(for: profile, mainConfigRoot: mainConfigRoot)
                if !hasSafeWorktreeReapConfig(at: configURL, store: store) {
                    missingWorktreeGuard.append(profile)
                }
            }
        }
        if !missingWorktreeGuard.isEmpty {
            checks.append(HealthCheckItem(
                id: .worktreeReaping,
                title: "Multi-Instance Worktree Guard",
                severity: .warning,
                message: "\(missingWorktreeGuard.count) active profile(s) lack a raised ccWorktreeReapAfterHours threshold (prevents 24-hour worktree reaping across profiles).",
                canRepair: true,
                repairLabel: "Configure Guard"
            ))
        } else {
            checks.append(HealthCheckItem(
                id: .worktreeReaping,
                title: "Multi-Instance Worktree Guard",
                severity: .ok,
                message: activeProfiles.count < 2
                    ? "Not needed with a single active profile."
                    : "All active profiles configure a safe worktree reaping threshold.",
                canRepair: false,
                repairLabel: nil
            ))
        }

        return HealthReport(checks: checks)
    }

    static func findBadDockPins(in dockPlistURL: URL, store: ProfileStore) -> [String] {
        guard let data = try? Data(contentsOf: dockPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let persistentApps = plist["persistent-apps"] as? [[String: Any]] else {
            return []
        }
        let managedAppsMarker = "Library/Application Support/Claude Profiles/apps/"
        let storeAppsPrefix = store.root.appendingPathComponent("apps", isDirectory: true).standardizedFileURL.path
        var matches: [String] = []
        for entry in persistentApps {
            guard let tileData = entry["tile-data"] as? [String: Any],
                  let fileData = tileData["file-data"] as? [String: Any],
                  let rawURL = fileData["_CFURLString"] as? String else {
                continue
            }
            let decoded = URL(string: rawURL)?.standardizedFileURL.path ?? rawURL
            if decoded.contains(managedAppsMarker) || decoded.hasPrefix(storeAppsPrefix) {
                matches.append(decoded)
            }
        }
        return matches
    }

    private static func hasSafeWorktreeReapConfig(at url: URL, store: ProfileStore) -> Bool {
        guard (try? store.rejectSymlink(url)) != nil,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hours = (obj["ccWorktreeReapAfterHours"] as? NSNumber)?.intValue else {
            return false
        }
        return hours >= recommendedWorktreeReapHours
    }

    static func repair(
        checkID: HealthCheckID,
        store: ProfileStore,
        mainConfigRoot: URL? = nil,
        dockPlistURL: URL? = nil,
        restartDock: Bool = true
    ) async throws -> String {
        switch checkID {
        case .claudeApp:
            throw ProfileError.message("Locate or install Claude Desktop to resolve this issue.")

        case .registryAndBackups:
            let restored = try store.restoreLatestBackup()
            return "Restored \(restored.count) profile(s) from backup."

        case .launchers:
            let profiles = try store.load().filter { !$0.archived }
            var refreshedCount = 0
            for profile in profiles {
                if !profile.trackedLauncherPaths.isEmpty {
                    let report = await LauncherBundle.refreshAll(for: profile, store: store)
                    refreshedCount += report.refreshed.count
                }
                if let identifier = Bundle.main.bundleIdentifier {
                    for url in LauncherBundle.outdated(for: profile, identifier: identifier) {
                        try await LauncherBundle.export(profile, to: url, store: store)
                        refreshedCount += 1
                    }
                }
            }
            return "Refreshed \(refreshedCount) exported launcher(s)."

        case .cloneLocks:
            let profiles = try store.load().filter { !$0.isMain && !$0.archived }
            var lockedCount = 0
            let fm = FileManager.default
            for profile in profiles {
                let copy = ClaudeLauncher.spec(profile, store: store).app
                guard fm.fileExists(atPath: copy.path), !ClaudeLauncher.isCopyLocked(copy) else { continue }
                let lease = try store.operationLease(profile.id)
                defer { lease.release() }
                try ClaudeLauncher.setCopyImmutable(copy, immutable: true)
                lockedCount += 1
            }
            return "Locked \(lockedCount) profile clone folder(s)."

        case .dockPins:
            let dockURL = dockPlistURL ?? defaultDockPlistURL()
            try store.rejectSymlink(dockURL, message: "Dock preferences path must not be a symbolic link.")
            let data = try Data(contentsOf: dockURL)
            guard var plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let persistentApps = plist["persistent-apps"] as? [[String: Any]] else {
                throw ProfileError.message("Could not read Dock preferences.")
            }
            let backupURL = dockURL.deletingLastPathComponent().appendingPathComponent("com.apple.dock.plist.polr-backup")
            try data.write(to: backupURL, options: .atomic)

            let managedAppsMarker = "Library/Application Support/Claude Profiles/apps/"
            let storeAppsPrefix = store.root.appendingPathComponent("apps", isDirectory: true).standardizedFileURL.path
            let filtered = persistentApps.filter { entry in
                guard let tileData = entry["tile-data"] as? [String: Any],
                      let fileData = tileData["file-data"] as? [String: Any],
                      let rawURL = fileData["_CFURLString"] as? String else {
                    return true
                }
                let decoded = URL(string: rawURL)?.standardizedFileURL.path ?? rawURL
                return !decoded.contains(managedAppsMarker) && !decoded.hasPrefix(storeAppsPrefix)
            }
            let removedCount = persistentApps.count - filtered.count
            guard removedCount > 0 else { return "No bad Dock pins needed removal." }
            plist["persistent-apps"] = filtered
            let updated = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            try updated.write(to: dockURL, options: .atomic)
            if restartDock {
                try? await runLocalTool("/usr/bin/killall", ["Dock"])
            }
            return "Removed \(removedCount) runtime clone pin(s) from the Dock."

        case .worktreeReaping:
            let profiles = try store.load().filter { !$0.archived }
            let fm = FileManager.default
            var updatedCount = 0
            for profile in profiles {
                let configURL = store.mcpConfigURL(for: profile, mainConfigRoot: mainConfigRoot)
                if hasSafeWorktreeReapConfig(at: configURL, store: store) { continue }
                let lease = try store.operationLease(profile.id)
                defer { lease.release() }
                try store.rejectSymlink(configURL, message: "The profile config path must not be a symbolic link.")
                let parent = configURL.deletingLastPathComponent()
                try store.privateDirectory(parent)

                var obj: [String: Any] = [:]
                if fm.fileExists(atPath: configURL.path) {
                    let existing = try Data(contentsOf: configURL)
                    guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                        throw ProfileError.message("\(profile.name)'s claude_desktop_config.json is not valid JSON.")
                    }
                    obj = parsed
                    let backup = parent.appendingPathComponent("claude_desktop_config.backup-\(UUID().uuidString.prefix(8).lowercased()).json")
                    try existing.write(to: backup, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                }
                obj["ccWorktreeReapAfterHours"] = recommendedWorktreeReapHours
                let encoded = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
                try encoded.write(to: configURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
                updatedCount += 1
            }
            return "Configured worktree reaping guard on \(updatedCount) profile(s)."
        }
    }

    static func repairAllSafe(
        store: ProfileStore,
        mainConfigRoot: URL? = nil,
        dockPlistURL: URL? = nil,
        includeDock: Bool = false
    ) async -> [String] {
        let report = run(store: store, mainConfigRoot: mainConfigRoot, dockPlistURL: dockPlistURL)
        var actions: [String] = []
        for check in report.checks where check.canRepair && check.severity != .ok {
            if check.id == .dockPins && !includeDock { continue }
            do {
                let note = try await repair(
                    checkID: check.id,
                    store: store,
                    mainConfigRoot: mainConfigRoot,
                    dockPlistURL: dockPlistURL,
                    restartDock: includeDock
                )
                actions.append(note)
            } catch {
                actions.append("\(check.title): \(error.localizedDescription)")
            }
        }
        return actions
    }
}
