import Foundation
import Darwin

enum IconTextPosition: String, Codable, CaseIterable, Sendable {
    case topLeft, top, topRight
    case left, center, right
    case bottomLeft, bottom, bottomRight
}

enum IconImageUpdate: Equatable, Sendable {
    case keep
    case set(Data)
    case remove
}

struct ProfileIconUpdate: Equatable, Sendable {
    var text: String?
    var position: IconTextPosition
    var image: IconImageUpdate
}

struct ProfileShortcut: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32
    var displayLabel: String
}

struct Profile: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var color: ProfileColor
    var archived = false
    var usesDefaultProfile: Bool? = nil
    var iconText: String? = nil
    var iconTextPosition: IconTextPosition? = nil
    var iconImageToken: String? = nil
    var launcherPaths: [String]? = nil
    var openAtStartup: Bool? = nil
    var shortcut: ProfileShortcut? = nil

    var isMain: Bool { usesDefaultProfile == true }
    var resolvedIconText: String { iconText ?? String(name.prefix(1)).uppercased() }
    var resolvedIconPosition: IconTextPosition { iconTextPosition ?? .center }
    var shouldOpenAtStartup: Bool { openAtStartup == true }
    var trackedLauncherPaths: [String] { launcherPaths ?? [] }
}

struct Registry: Codable, Sendable {
    var version = 2
    var profiles: [Profile]
}

enum ProfileError: LocalizedError, Equatable, Sendable {
    case message(String)
    case corruptRegistry(String)

    var errorDescription: String? {
        switch self {
        case .message(let text), .corruptRegistry(let text): return text
        }
    }

    var isCorruptRegistry: Bool {
        if case .corruptRegistry = self { return true }
        return false
    }
}

enum ProfileColor: String, Codable, CaseIterable, Sendable {
    case blue = "Blue", orange = "Orange", green = "Green", purple = "Purple"
}

enum MCPCopyMode: String, CaseIterable, Sendable {
    case merge = "Merge"
    case replace = "Replace"
}

struct MCPCopyResult: Equatable, Sendable {
    let copiedCount: Int
    let backupFilename: String?
}

final class FileLease {
    private var descriptor: Int32

    init(at url: URL) throws {
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw ProfileError.message("Cannot open the profile operation lock.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw ProfileError.message("Another profile operation is in progress. Try again shortly.")
        }
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

func checkedName(_ name: String) throws -> String {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.count <= 60,
          !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
        throw ProfileError.message("Use a name between 1 and 60 characters, without control characters.")
    }
    return value
}

func validateProfileName(_ name: String, excluding id: UUID? = nil, in profiles: [Profile]) -> String? {
    let trimmed: String
    do {
        trimmed = try checkedName(name)
    } catch {
        return error.localizedDescription
    }
    if profiles.contains(where: {
        !$0.archived && $0.id != id && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
    }) {
        return "An active profile already uses that name."
    }
    return nil
}

func checkedIconText(_ text: String?) throws -> String? {
    guard let text else { return nil }
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.count <= 6,
          !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
        throw ProfileError.message("Use up to 6 characters for the icon label, without control characters.")
    }
    return value
}

func checkedLauncherPath(_ path: String) throws -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed.hasPrefix("/"),
          trimmed.hasSuffix(".app"),
          !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
        throw ProfileError.message("A stored launcher path is invalid.")
    }
    return URL(fileURLWithPath: trimmed).standardizedFileURL.path
}

/// Compares dot-separated version strings numerically (e.g. "1.10.0" > "1.9.0").
func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
    func components(_ value: String) -> [Int] {
        value.split(separator: ".").map { part in
            let digits = part.prefix(while: { $0.isNumber })
            return Int(digits) ?? 0
        }
    }
    let a = components(lhs)
    let b = components(rhs)
    let count = max(a.count, b.count)
    for i in 0..<count {
        let av = i < a.count ? a[i] : 0
        let bv = i < b.count ? b[i] : 0
        if av < bv { return .orderedAscending }
        if av > bv { return .orderedDescending }
    }
    return .orderedSame
}

final class ProfileStore: @unchecked Sendable {
    let root: URL
    private let fm = FileManager.default
    var registryURL: URL { root.appendingPathComponent("profiles.json") }
    var backupsURL: URL { root.appendingPathComponent("backups", isDirectory: true) }
    var backupURL: URL { root.appendingPathComponent("profiles.json.bak") }
    private static let maxBackups = 10
    private static let maxMCPConfigBytes = 5_242_880

    init(root: URL) {
        let standardized = root.standardizedFileURL
        self.root = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(standardized.lastPathComponent, isDirectory: true).standardizedFileURL
    }

    // Keep the preview storage location so existing logins and launchers continue to work.
    static var standard: ProfileStore {
        ProfileStore(root: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude Profiles", isDirectory: true))
    }

    func rejectSymlink(_ url: URL, message: String = "A profile storage path is a symbolic link. Choose a normal local folder.") throws {
        var current = url.standardizedFileURL
        while true {
            var info = stat()
            if Darwin.lstat(current.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK {
                    throw ProfileError.message(message)
                }
            } else if errno != ENOENT {
                throw ProfileError.message(message)
            }
            if current.path == root.path || current.path == "/" { break }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path { break }
            current = parent
        }
    }

    func privateDirectory(_ url: URL) throws {
        try rejectSymlink(url)
        try fm.createDirectory(at: url, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try privateDirectory(root)
        let lease = try FileLease(at: root.appendingPathComponent("registry.lock"))
        defer { lease.release() }
        return try action()
    }

    func operationLease(_ id: UUID) throws -> FileLease {
        try privateDirectory(root)
        return try FileLease(at: root.appendingPathComponent("operation-\(id.uuidString).lock"))
    }

    private func decodeAndValidateRegistry(from url: URL) throws -> Registry {
        try rejectSymlink(url, message: "The profile registry must not be a symbolic link.")
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.intValue ?? Int.max < 1_048_576 else {
            throw ProfileError.corruptRegistry("The profile registry is not a valid small file. It has been left untouched.")
        }
        let registry: Registry
        do { registry = try JSONDecoder().decode(Registry.self, from: Data(contentsOf: url)) }
        catch {
            throw ProfileError.corruptRegistry("The profile registry could not be read. It has been left untouched. Restore profiles.json from a backup (or replace it with profiles.json.bak) before continuing.")
        }
        guard [1, 2].contains(registry.version),
              Set(registry.profiles.map(\.id)).count == registry.profiles.count,
              registry.profiles.filter(\.isMain).count <= 1 else {
            throw ProfileError.corruptRegistry("The profile registry has an unsupported version or duplicate IDs.")
        }
        for p in registry.profiles {
            guard try checkedName(p.name) == p.name else {
                throw ProfileError.corruptRegistry("A stored profile has invalid details. The registry has been left untouched.")
            }
            if let iconText = p.iconText {
                guard try checkedIconText(iconText) == iconText else {
                    throw ProfileError.corruptRegistry("A stored profile has invalid details. The registry has been left untouched.")
                }
            }
            if let token = p.iconImageToken {
                guard !token.isEmpty, token.count <= 64,
                      !token.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw ProfileError.corruptRegistry("A stored profile has invalid details. The registry has been left untouched.")
                }
            }
            if let paths = p.launcherPaths {
                for path in paths {
                    _ = try checkedLauncherPath(path)
                }
            }
        }
        return registry
    }

    private func read() throws -> Registry {
        try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
        guard fm.fileExists(atPath: registryURL.path) else { return Registry(profiles: []) }
        return try decodeAndValidateRegistry(from: registryURL)
    }

    private static func backupTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private func rotateBackupBeforeWrite() throws {
        guard fm.fileExists(atPath: registryURL.path) else { return }
        try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
        let attrs = try fm.attributesOfItem(atPath: registryURL.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { return }
        let existingData = try Data(contentsOf: registryURL)
        try privateDirectory(backupsURL)
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let backupURL = backupsURL.appendingPathComponent("profiles-\(Self.backupTimestamp())-\(suffix).json")
        try rejectSymlink(backupURL)
        try existingData.write(to: backupURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        let existing = backupFiles()
        if existing.count > Self.maxBackups {
            for stale in existing.dropFirst(Self.maxBackups) {
                if (try? rejectSymlink(stale)) != nil {
                    try? fm.removeItem(at: stale)
                }
            }
        }
    }

    func backupFiles() -> [URL] {
        guard (try? rejectSymlink(backupsURL)) != nil,
              let entries = try? fm.contentsOfDirectory(
                at: backupsURL,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        let regular = entries.filter { url in
            guard url.pathExtension == "json",
                  (try? rejectSymlink(url)) != nil,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
                return false
            }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        return regular.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
    }

    func hasValidBackup() -> Bool {
        for candidate in backupFiles() {
            if (try? decodeAndValidateRegistry(from: candidate)) != nil {
                return true
            }
        }
        return false
    }

    @discardableResult
    func restoreLatestBackup() throws -> [Profile] {
        try locked {
            try rejectSymlink(backupsURL)
            for candidate in backupFiles() {
                guard let registry = try? decodeAndValidateRegistry(from: candidate) else { continue }
                if fm.fileExists(atPath: registryURL.path) {
                    try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
                    let aside = root.appendingPathComponent("profiles.corrupt-\(Self.backupTimestamp()).json")
                    try? fm.removeItem(at: aside)
                    try fm.moveItem(at: registryURL, to: aside)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(registry).write(to: registryURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registryURL.path)
                return registry.profiles
            }
            throw ProfileError.message("No valid backup of profiles.json was found.")
        }
    }

    private func write(_ registry: Registry) throws {
        try rotateBackupBeforeWrite()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(registry).write(to: registryURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registryURL.path)
        backUpRegistry()
    }

    /// Call only after a successful read or write. Best effort: the registry is already saved, so a failure here must not report a failed save.
    private func backUpRegistry() {
        do {
            try rejectSymlink(backupURL)
            try Data(contentsOf: registryURL).write(to: backupURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        } catch { }
    }

    func load() throws -> [Profile] { try locked { try read().profiles } }

    func seed() throws {
        try locked {
            var registry = try read()
            if registry.profiles.isEmpty && !fm.fileExists(atPath: registryURL.path) {
                registry.profiles = [Profile(id: UUID(), name: "Personal", color: .blue, usesDefaultProfile: true),
                                     Profile(id: UUID(), name: "Work", color: .orange)]
            } else if !registry.profiles.contains(where: \.isMain) {
                if let i = registry.profiles.firstIndex(where: {
                    !$0.archived && ["personal", "main"].contains($0.name.lowercased())
                }) {
                    registry.profiles[i].usesDefaultProfile = true
                } else {
                    registry.profiles.insert(Profile(id: UUID(), name: "Main", color: .blue, usesDefaultProfile: true), at: 0)
                }
            } else {
                if !fm.fileExists(atPath: backupURL.path) { backUpRegistry() }
                return
            }
            registry.version = 2
            try write(registry)
        }
    }

    private static let maxIconImageBytes = 10_485_760

    func iconImageURL(_ id: UUID) -> URL {
        root.appendingPathComponent("icons/\(id.uuidString).png")
    }

    func loadIconImageData(_ id: UUID) -> Data? {
        let url = iconImageURL(id)
        guard (try? rejectSymlink(url)) != nil,
              fm.fileExists(atPath: url.path),
              let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= Self.maxIconImageBytes else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    @discardableResult
    func save(
        id: UUID? = nil,
        name: String,
        color: ProfileColor,
        icon: ProfileIconUpdate? = nil,
        openAtStartup: Bool? = nil,
        shortcut: ProfileShortcut?? = nil
    ) throws -> UUID {
        let name = try checkedName(name)
        let validatedIconText: String?? = try icon.map { try checkedIconText($0.text) }
        return try locked {
            var registry = try read()
            guard !registry.profiles.contains(where: {
                !$0.archived && $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) else { throw ProfileError.message("An active profile already uses that name.") }
            let result: UUID
            let index: Int
            if let id {
                guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                    throw ProfileError.message("This profile no longer exists. Reopen the manager.")
                }
                registry.profiles[i].name = name
                registry.profiles[i].color = color
                result = id
                index = i
            } else {
                result = UUID()
                registry.profiles.append(Profile(id: result, name: name, color: color))
                index = registry.profiles.count - 1
            }
            if let openAtStartup {
                registry.profiles[index].openAtStartup = openAtStartup ? true : nil
            }
            if let shortcut {
                registry.profiles[index].shortcut = shortcut
            }
            if !registry.profiles[index].isMain, let icon, let checkedText = validatedIconText {
                registry.profiles[index].iconText = checkedText
                registry.profiles[index].iconTextPosition = icon.position == .center ? nil : icon.position
                let iconURL = iconImageURL(result)
                switch icon.image {
                case .keep:
                    break
                case .remove:
                    try rejectSymlink(iconURL)
                    if fm.fileExists(atPath: iconURL.path) {
                        try fm.removeItem(at: iconURL)
                    }
                    registry.profiles[index].iconImageToken = nil
                case .set(let data):
                    guard !data.isEmpty, data.count <= Self.maxIconImageBytes else {
                        throw ProfileError.message("Choose an image under 10 MB.")
                    }
                    try privateDirectory(iconURL.deletingLastPathComponent())
                    try rejectSymlink(iconURL)
                    try data.write(to: iconURL, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: iconURL.path)
                    registry.profiles[index].iconImageToken = UUID().uuidString
                }
            }
            try write(registry)
            return result
        }
    }

    func recordLauncherPath(_ path: String, for id: UUID) throws {
        let normalized = try checkedLauncherPath(path)
        try locked {
            var registry = try read()
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            var paths = registry.profiles[i].launcherPaths ?? []
            if !paths.contains(normalized) {
                paths.append(normalized)
                registry.profiles[i].launcherPaths = paths
                try write(registry)
            }
        }
    }

    func setLauncherPaths(_ paths: [String], for id: UUID) throws {
        var unique: [String] = []
        for path in paths {
            let normalized = try checkedLauncherPath(path)
            if !unique.contains(normalized) {
                unique.append(normalized)
            }
        }
        try locked {
            var registry = try read()
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            let updated: [String]? = unique.isEmpty ? nil : unique
            if registry.profiles[i].launcherPaths != updated {
                registry.profiles[i].launcherPaths = updated
                try write(registry)
            }
        }
    }

    func setArchived(_ id: UUID, _ archived: Bool) throws {
        try locked {
            var registry = try read()
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            guard !registry.profiles[i].isMain else {
                throw ProfileError.message("The main profile represents your regular Claude app and cannot be archived.")
            }
            if !archived && registry.profiles.contains(where: {
                $0.id != id && !$0.archived && $0.name.localizedCaseInsensitiveCompare(registry.profiles[i].name) == .orderedSame
            }) { throw ProfileError.message("Rename the active profile with this name before restoring this one.") }
            registry.profiles[i].archived = archived
            try write(registry)
        }
    }

    func profile(_ id: UUID) throws -> Profile {
        guard let p = try load().first(where: { $0.id == id && !$0.archived }) else {
            throw ProfileError.message("This profile is archived or missing. Open the profile manager to manage it.")
        }
        return p
    }

    func resolveProfile(query: String) throws -> Profile {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ProfileError.message("Provide a valid profile ID or name.")
        }
        let all = try load()
        if let uuid = UUID(uuidString: trimmed) {
            guard let match = all.first(where: { $0.id == uuid }) else {
                throw ProfileError.message("No profile matches ID \(trimmed).")
            }
            guard !match.archived else {
                throw ProfileError.message("Profile \"\(match.name)\" is archived. Restore it before opening.")
            }
            return match
        }
        let activeMatches = all.filter { !$0.archived && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
        if activeMatches.count == 1 {
            return activeMatches[0]
        }
        if all.contains(where: { $0.archived && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw ProfileError.message("Profile \"\(trimmed)\" is archived. Restore it before opening.")
        }
        throw ProfileError.message("No active profile named \"\(trimmed)\" was found.")
    }

    func dataURL(_ id: UUID) -> URL {
        root.appendingPathComponent("profiles/\(id.uuidString)/desktop", isDirectory: true)
    }

    func prepare(_ id: UUID) throws -> URL {
        guard !(try profile(id)).isMain else {
            throw ProfileError.message("The main profile uses Claude's original storage and needs no separate folder.")
        }
        let url = dataURL(id)
        try privateDirectory(url)
        return url
    }

    func mcpConfigURL(for profile: Profile, mainConfigRoot: URL? = nil) -> URL {
        let dir: URL
        if profile.isMain {
            dir = mainConfigRoot ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        } else {
            dir = dataURL(profile.id)
        }
        return dir.appendingPathComponent("claude_desktop_config.json")
    }

    func copyMCPServers(
        from source: Profile,
        to target: Profile,
        mode: MCPCopyMode,
        mainConfigRoot: URL? = nil
    ) throws -> MCPCopyResult {
        guard source.id != target.id else {
            throw ProfileError.message("Choose a different source profile to copy MCP servers from.")
        }
        guard !source.archived && !target.archived else {
            throw ProfileError.message("Restore archived profiles before copying MCP servers.")
        }
        let lease = try operationLease(target.id)
        defer { lease.release() }

        let sourceURL = mcpConfigURL(for: source, mainConfigRoot: mainConfigRoot)
        let targetURL = mcpConfigURL(for: target, mainConfigRoot: mainConfigRoot)
        try rejectSymlink(sourceURL, message: "The source MCP config path must not be a symbolic link.")
        try rejectSymlink(targetURL, message: "The target MCP config path must not be a symbolic link.")

        guard fm.fileExists(atPath: sourceURL.path) else {
            throw ProfileError.message("\(source.name) does not have a claude_desktop_config.json file yet.")
        }
        let sourceAttrs = try fm.attributesOfItem(atPath: sourceURL.path)
        guard sourceAttrs[.type] as? FileAttributeType == .typeRegular,
              let sourceSize = (sourceAttrs[.size] as? NSNumber)?.intValue,
              sourceSize <= Self.maxMCPConfigBytes else {
            throw ProfileError.message("The source claude_desktop_config.json is invalid or too large.")
        }
        let sourceData = try Data(contentsOf: sourceURL)
        guard let sourceObject = try? JSONSerialization.jsonObject(with: sourceData) as? [String: Any] else {
            throw ProfileError.message("The source claude_desktop_config.json is not valid JSON.")
        }
        guard let sourceServers = sourceObject["mcpServers"] as? [String: Any], !sourceServers.isEmpty else {
            throw ProfileError.message("\(source.name) has no MCP servers configured in claude_desktop_config.json.")
        }

        let targetDir = targetURL.deletingLastPathComponent()
        try privateDirectory(targetDir)

        var targetObject: [String: Any] = [:]
        var backupFilename: String?
        if fm.fileExists(atPath: targetURL.path) {
            let targetAttrs = try fm.attributesOfItem(atPath: targetURL.path)
            guard targetAttrs[.type] as? FileAttributeType == .typeRegular,
                  let targetSize = (targetAttrs[.size] as? NSNumber)?.intValue,
                  targetSize <= Self.maxMCPConfigBytes else {
                throw ProfileError.message("The target claude_desktop_config.json is invalid or too large. It was left untouched.")
            }
            let existingTargetData = try Data(contentsOf: targetURL)
            guard let parsedTarget = try? JSONSerialization.jsonObject(with: existingTargetData) as? [String: Any] else {
                throw ProfileError.message("The target claude_desktop_config.json is not valid JSON. It was left untouched.")
            }
            targetObject = parsedTarget

            let baseBackup = "claude_desktop_config.backup-\(Self.backupTimestamp()).json"
            var backupURL = targetDir.appendingPathComponent(baseBackup)
            if fm.fileExists(atPath: backupURL.path) {
                backupURL = targetDir.appendingPathComponent("claude_desktop_config.backup-\(Self.backupTimestamp())-\(UUID().uuidString.prefix(6).lowercased()).json")
            }
            try rejectSymlink(backupURL, message: "The backup path must not be a symbolic link.")
            try existingTargetData.write(to: backupURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            backupFilename = backupURL.lastPathComponent
        }

        switch mode {
        case .merge:
            var merged = (targetObject["mcpServers"] as? [String: Any]) ?? [:]
            for (key, value) in sourceServers {
                merged[key] = value
            }
            targetObject["mcpServers"] = merged
        case .replace:
            targetObject["mcpServers"] = sourceServers
        }

        let outputData = try JSONSerialization.data(withJSONObject: targetObject, options: [.prettyPrinted, .sortedKeys])
        try outputData.write(to: targetURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        return MCPCopyResult(copiedCount: sourceServers.count, backupFilename: backupFilename)
    }
}

struct LaunchSpec: Sendable {
    let app: URL
    let data: URL?
    var executable: URL { app.appendingPathComponent("Contents/MacOS/Claude") }
    var arguments: [String] { data.map { ["--user-data-dir=\($0.path)"] } ?? [] }

    func ownsExecutable(_ path: String) -> Bool {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path
    }

    static func isHelperProcess(_ arguments: [String]) -> Bool {
        arguments.contains(where: { $0.hasPrefix("--type=") })
    }

    func matchesArguments(_ arguments: [String]) -> Bool {
        let flags = arguments.dropFirst().filter { $0.hasPrefix("--user-data-dir=") || $0 == "--user-data-dir" }
        guard !Self.isHelperProcess(arguments) else { return false }
        return data == nil ? flags.isEmpty : flags.count == 1 && flags.first == self.arguments.first
    }

    func matches(_ arguments: [String]) -> Bool {
        guard let first = arguments.first, ownsExecutable(first) else { return false }
        return matchesArguments(arguments)
    }

    /// A profile copy that is running without its own data folder. Main is never drifted.
    func isDriftedArguments(_ arguments: [String]) -> Bool {
        guard data != nil, !Self.isHelperProcess(arguments) else { return false }
        return !matchesArguments(arguments)
    }

    /// A profile copy that is running without its own data folder. Main is never drifted.
    func isDriftedProcess(_ arguments: [String]) -> Bool {
        guard data != nil, let first = arguments.first, ownsExecutable(first), !Self.isHelperProcess(arguments) else { return false }
        return !matchesArguments(arguments)
    }
}

struct ProcessObservation: Sendable {
    let pid: pid_t
    let executablePath: String
}

struct ProcessSnapshotOutput: Sendable {
    var running: Set<UUID> = []
    var drifted: Set<UUID> = []
    var statusError: String? = nil
}

enum ProcessSnapshotMatcher {
    /// Single-pass O(N + M) classification of running and drifted profiles.
    static func match(
        profiles: [Profile],
        specForProfile: (Profile) -> LaunchSpec,
        processes: [ProcessObservation],
        resolvePath: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
        readArguments: (pid_t) throws -> [String],
        isLiveProcess: (pid_t) -> Bool
    ) -> ProcessSnapshotOutput {
        var index: [String: [(Profile, LaunchSpec)]] = [:]
        index.reserveCapacity(profiles.count)
        for profile in profiles {
            let spec = specForProfile(profile)
            let resolved = resolvePath(spec.executable.path)
            index[resolved, default: []].append((profile, spec))
        }

        var output = ProcessSnapshotOutput()
        for process in processes {
            guard isLiveProcess(process.pid) else { continue }
            let resolvedExecutable = resolvePath(process.executablePath)
            guard let candidates = index[resolvedExecutable], !candidates.isEmpty else { continue }

            let arguments: [String]
            do {
                arguments = try readArguments(process.pid)
            } catch {
                if isLiveProcess(process.pid), output.statusError == nil {
                    output.statusError = error.localizedDescription
                }
                continue
            }

            guard !LaunchSpec.isHelperProcess(arguments) else { continue }
            for (profile, spec) in candidates {
                if spec.matchesArguments(arguments) {
                    output.running.insert(profile.id)
                } else if !profile.isMain && !profile.archived && spec.isDriftedArguments(arguments) {
                    output.drifted.insert(profile.id)
                }
            }
        }
        return output
    }
}

enum SwitchURLCommand: Equatable, Sendable {
    case open(profile: String)
    case quit(profile: String)
    case show

    static func parse(_ url: URL) throws -> SwitchURLCommand {
        guard url.scheme?.lowercased() == "polr-switch" else {
            throw ProfileError.message("Unsupported URL scheme.")
        }
        let action = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let profileParam = components?.queryItems?.first(where: { $0.name == "profile" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch action {
        case "show", "":
            return .show
        case "open":
            guard let profileParam, !profileParam.isEmpty else {
                throw ProfileError.message("Missing profile parameter in polr-switch://open URL.")
            }
            return .open(profile: profileParam)
        case "quit":
            guard let profileParam, !profileParam.isEmpty else {
                throw ProfileError.message("Missing profile parameter in polr-switch://quit URL.")
            }
            return .quit(profile: profileParam)
        default:
            throw ProfileError.message("Unknown polr-switch:// command: \(action).")
        }
    }
}

enum ClaudeRelayDecision: Equatable, Sendable {
    case forward(UUID)
    case choose([UUID])
    case noRunningProfiles
}

enum ClaudeRelayRouter {
    static func isSupportedCallbackURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "claude"
    }

    static func decide(armedProfileID: UUID?, runningProfileIDs: [UUID]) -> ClaudeRelayDecision {
        if let armedProfileID {
            return .forward(armedProfileID)
        }
        if runningProfileIDs.count == 1, let only = runningProfileIDs.first {
            return .forward(only)
        }
        if runningProfileIDs.count > 1 {
            return .choose(runningProfileIDs)
        }
        return .noRunningProfiles
    }

    /// Strips query items and fragments so OAuth codes and tokens are never logged or shown.
    static func redactedURLDescription(_ url: URL) -> String {
        let scheme = url.scheme ?? "claude"
        let host = url.host ?? ""
        let path = url.path
        if host.isEmpty && path.isEmpty {
            return "\(scheme)://<redacted>"
        }
        return "\(scheme)://\(host)\(path)"
    }
}

enum ProcessArguments {
    static func decode(_ data: [UInt8]) throws -> [String] {
        guard data.count >= 5 else { throw ProfileError.message("Process details were incomplete.") }
        var count: Int32 = 0
        _ = withUnsafeMutableBytes(of: &count) { data.prefix(4).copyBytes(to: $0) }
        guard count > 0 && count < 16_384 else { throw ProfileError.message("Process argument count was invalid.") }
        var i = 4
        while i < data.count && data[i] != 0 { i += 1 }
        while i < data.count && data[i] == 0 { i += 1 }
        var arguments: [String] = []
        for _ in 0..<Int(count) {
            let start = i
            while i < data.count && data[i] != 0 { i += 1 }
            guard i < data.count, let value = String(bytes: data[start..<i], encoding: .utf8) else {
                throw ProfileError.message("Could not read complete process arguments.")
            }
            arguments.append(value)
            i += 1
        }
        return arguments
    }

    static func read(_ pid: pid_t) throws -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0, size <= 8_388_608 else {
            throw ProfileError.message("Could not inspect a running Claude instance. Try again after it finishes opening or closing.")
        }
        var data = [UInt8](repeating: 0, count: size)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &size, nil, 0) }
        guard result == 0 else { throw ProfileError.message("Could not inspect a running Claude instance.") }
        return try decode(Array(data.prefix(size)))
    }
}
