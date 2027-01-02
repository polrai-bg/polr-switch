import Foundation
import Darwin

// MARK: - Core Profile & Error Types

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

enum ClaudeCodeIsolation: String, Codable, CaseIterable, Sendable {
    case shared = "shared"
    case isolated = "isolated"

    var displayName: String {
        switch self {
        case .shared: return "Shared (~/.claude)"
        case .isolated: return "Isolated (per profile)"
        }
    }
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
    var claudeCodeIsolation: ClaudeCodeIsolation? = nil

    var isMain: Bool { usesDefaultProfile == true }
    var resolvedIconText: String { iconText ?? String(name.prefix(1)).uppercased() }
    var resolvedIconPosition: IconTextPosition { iconTextPosition ?? .center }
    var shouldOpenAtStartup: Bool { openAtStartup == true }
    var trackedLauncherPaths: [String] { launcherPaths ?? [] }
    var resolvedClaudeCodeIsolation: ClaudeCodeIsolation {
        isMain ? .shared : (claudeCodeIsolation ?? .shared)
    }
}

struct Registry: Codable, Sendable {
    var version = 2
    var profiles: [Profile]
}

struct StoreSettings: Codable, Equatable, Sendable {
    var customClaudeAppPath: String? = nil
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

enum RecoveryActionKind: String, Equatable, Hashable, Sendable {
    case retry
    case copyDetails
    case copyDiagnostics
    case restoreBackup
    case openReleasePage
    case openHealthCheck
    case openSettings
}

struct PresentedError: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let summary: String
    let technicalDetails: String?
    let recoveryActions: [RecoveryActionKind]
    let releasePageURL: URL?

    init(
        id: UUID = UUID(),
        title: String,
        summary: String,
        technicalDetails: String? = nil,
        recoveryActions: [RecoveryActionKind] = [.copyDiagnostics],
        releasePageURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.technicalDetails = technicalDetails
        self.recoveryActions = recoveryActions
        self.releasePageURL = releasePageURL
    }
}

enum ProfileColor: String, Codable, CaseIterable, Sendable {
    case blue = "Blue", orange = "Orange", green = "Green", purple = "Purple"
}

enum MCPCopyMode: String, CaseIterable, Sendable {
    case merge = "Merge"
    case replace = "Replace"
}

struct MCPServerInfo: Identifiable, Equatable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let transportSummary: String
    let hasCredentials: Bool
}

struct DesktopExtensionInfo: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let hasSettingsFile: Bool
}

struct MCPInventory: Equatable, Sendable {
    let servers: [MCPServerInfo]
    let extensions: [DesktopExtensionInfo]

    static let empty = MCPInventory(servers: [], extensions: [])
    var isEmpty: Bool { servers.isEmpty && extensions.isEmpty }
}

struct MCPCopyResult: Equatable, Sendable {
    let copiedCount: Int
    let backupFilename: String?
    let copiedExtensionsCount: Int

    init(copiedCount: Int, backupFilename: String?, copiedExtensionsCount: Int = 0) {
        self.copiedCount = copiedCount
        self.backupFilename = backupFilename
        self.copiedExtensionsCount = copiedExtensionsCount
    }
}

struct ImportableFolder: Identifiable, Equatable, Sendable {
    var id: String { url.path }
    let url: URL
    let suggestedName: String
}

// MARK: - File Locking & Validation Helpers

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

private let cachedControlCharacters = CharacterSet.controlCharacters

func containsControlCharacters(_ value: String) -> Bool {
    value.unicodeScalars.contains(where: { cachedControlCharacters.contains($0) })
}

func hasActiveNameConflict(_ trimmedName: String, excluding id: UUID? = nil, in profiles: [Profile]) -> Bool {
    profiles.contains(where: {
        !$0.archived && $0.id != id && $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame
    })
}

func checkedName(_ name: String) throws -> String {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.count <= 60, !containsControlCharacters(value) else {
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
    if hasActiveNameConflict(trimmed, excluding: id, in: profiles) {
        return "An active profile already uses that name."
    }
    return nil
}

func checkedIconText(_ text: String?) throws -> String? {
    guard let text else { return nil }
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.count <= 6, !containsControlCharacters(value) else {
        throw ProfileError.message("Use up to 6 characters for the icon label, without control characters.")
    }
    return value
}

func checkedLauncherPath(_ path: String) throws -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed.hasPrefix("/"),
          trimmed.hasSuffix(".app"),
          !containsControlCharacters(trimmed) else {
        throw ProfileError.message("A stored launcher path is invalid.")
    }
    return URL(fileURLWithPath: trimmed).standardizedFileURL.path
}

func checkedExtensionID(_ id: String) throws -> String {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.contains("/"),
          !trimmed.contains("\\"),
          !trimmed.contains(".."),
          !trimmed.hasPrefix("."),
          !containsControlCharacters(trimmed) else {
        throw ProfileError.message("Invalid Desktop Extension identifier.")
    }
    return trimmed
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

private final class CachedTimestampFormatter: @unchecked Sendable {
    static let shared = CachedTimestampFormatter()
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    func string(from date: Date = Date()) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

// MARK: - ProfileStore

final class ProfileStore: @unchecked Sendable {
    let root: URL
    private let fm = FileManager.default
    var registryURL: URL { root.appendingPathComponent("profiles.json") }
    var backupsURL: URL { root.appendingPathComponent("backups", isDirectory: true) }
    var backupURL: URL { root.appendingPathComponent("profiles.json.bak") }
    var settingsURL: URL { root.appendingPathComponent("settings.json") }
    private static let maxBackups = 10
    private static let maxMCPConfigBytes = 5_242_880
    private static let maxIconImageBytes = 10_485_760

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
        var current = url.standardized
        let rootPath = root.standardized.path
        while true {
            var info = stat()
            if Darwin.lstat(current.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK {
                    throw ProfileError.message(message)
                }
            } else if errno != ENOENT {
                throw ProfileError.message(message)
            }
            if current.path == rootPath
                || current.path == "/"
                || current.path == "/private/tmp"
                || current.path == "/private/var" {
                break
            }
            let parent = current.deletingLastPathComponent().standardized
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

    private func writePrivateFile(
        _ data: Data,
        to url: URL,
        symlinkMessage: String = "A profile storage path is a symbolic link. Choose a normal local folder."
    ) throws {
        try rejectSymlink(url, message: symlinkMessage)
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func encodeRegistry(_ registry: Registry) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(registry)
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

    // MARK: - Shared Settings (Custom Claude.app Path)

    func loadSettings() -> StoreSettings {
        guard (try? rejectSymlink(settingsURL)) != nil,
              fm.fileExists(atPath: settingsURL.path),
              let data = try? Data(contentsOf: settingsURL),
              let settings = try? JSONDecoder().decode(StoreSettings.self, from: data) else {
            return StoreSettings()
        }
        return settings
    }

    func customClaudeAppPath() -> String? {
        guard let raw = loadSettings().customClaudeAppPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    func setCustomClaudeAppPath(_ path: String?) throws {
        try locked {
            var settings = loadSettings()
            if let path {
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.customClaudeAppPath = trimmed.isEmpty ? nil : URL(fileURLWithPath: trimmed).standardizedFileURL.path
            } else {
                settings.customClaudeAppPath = nil
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            try writePrivateFile(data, to: settingsURL)
        }
    }

    // MARK: - Registry Read / Write / Backups

    private func decodeAndValidateRegistry(from url: URL) throws -> (registry: Registry, data: Data) {
        try rejectSymlink(url, message: "The profile registry must not be a symbolic link.")
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.intValue ?? Int.max < 1_048_576 else {
            throw ProfileError.corruptRegistry("The profile registry is not a valid small file. It has been left untouched.")
        }
        let data = try Data(contentsOf: url)
        let registry: Registry
        do { registry = try JSONDecoder().decode(Registry.self, from: data) }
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
                guard !token.isEmpty, token.count <= 64, !containsControlCharacters(token) else {
                    throw ProfileError.corruptRegistry("A stored profile has invalid details. The registry has been left untouched.")
                }
            }
            if let paths = p.launcherPaths {
                for path in paths {
                    _ = try checkedLauncherPath(path)
                }
            }
        }
        return (registry, data)
    }

    private func readWithData() throws -> (registry: Registry, data: Data?) {
        try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
        guard fm.fileExists(atPath: registryURL.path) else { return (Registry(profiles: []), nil) }
        let decoded = try decodeAndValidateRegistry(from: registryURL)
        return (decoded.registry, decoded.data)
    }

    private func read() throws -> Registry {
        try readWithData().registry
    }

    private static func backupTimestamp() -> String {
        CachedTimestampFormatter.shared.string()
    }

    private func rotateBackupBeforeWrite(existingData: Data? = nil) throws {
        let dataToSave: Data
        if let existingData {
            dataToSave = existingData
        } else {
            guard fm.fileExists(atPath: registryURL.path) else { return }
            try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
            let attrs = try fm.attributesOfItem(atPath: registryURL.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { return }
            dataToSave = try Data(contentsOf: registryURL)
        }
        try privateDirectory(backupsURL)
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let rotatedURL = backupsURL.appendingPathComponent("profiles-\(Self.backupTimestamp())-\(suffix).json")
        try writePrivateFile(dataToSave, to: rotatedURL)
        let existing = backupFiles()
        if existing.count > Self.maxBackups {
            for stale in existing.dropFirst(Self.maxBackups) {
                var st = stat()
                if Darwin.lstat(stale.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFLNK {
                    try? fm.removeItem(at: stale)
                }
            }
        }
    }

    func backupFiles() -> [URL] {
        guard (try? rejectSymlink(backupsURL)) != nil,
              let entries = try? fm.contentsOfDirectory(
                at: backupsURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        var candidates: [(url: URL, modDate: Date)] = []
        candidates.reserveCapacity(entries.count)
        for url in entries where url.pathExtension == "json" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else {
                continue
            }
            candidates.append((url, values.contentModificationDate ?? .distantPast))
        }
        candidates.sort { lhs, rhs in
            if lhs.modDate != rhs.modDate { return lhs.modDate > rhs.modDate }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }
        return candidates.map(\.url)
    }

    /// Candidate backup URLs in newest-first order, with `profiles.json.bak` as fallback.
    private func allBackupCandidates() -> [URL] {
        var candidates = backupFiles()
        if fm.fileExists(atPath: backupURL.path) {
            candidates.append(backupURL)
        }
        return candidates
    }

    func hasValidBackup() -> Bool {
        for candidate in allBackupCandidates() {
            if (try? decodeAndValidateRegistry(from: candidate)) != nil {
                return true
            }
        }
        return false
    }

    @discardableResult
    func restoreLatestBackup() throws -> [Profile] {
        try locked {
            for candidate in allBackupCandidates() {
                guard let decoded = try? decodeAndValidateRegistry(from: candidate) else { continue }
                if fm.fileExists(atPath: registryURL.path) {
                    try rejectSymlink(registryURL, message: "The profile registry must not be a symbolic link.")
                    let aside = root.appendingPathComponent("profiles.corrupt-\(Self.backupTimestamp()).json")
                    try? fm.removeItem(at: aside)
                    try fm.moveItem(at: registryURL, to: aside)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
                }
                let encoded = try encodeRegistry(decoded.registry)
                try writePrivateFile(encoded, to: registryURL, symlinkMessage: "The profile registry must not be a symbolic link.")
                backUpRegistry(encoded)
                return decoded.registry.profiles
            }
            throw ProfileError.message("No valid backup of profiles.json was found.")
        }
    }

    private func write(_ registry: Registry, previousData: Data? = nil) throws {
        try rotateBackupBeforeWrite(existingData: previousData)
        let encoded = try encodeRegistry(registry)
        try writePrivateFile(encoded, to: registryURL, symlinkMessage: "The profile registry must not be a symbolic link.")
        backUpRegistry(encoded)
    }

    /// Call only after a successful read or write. Best effort: the registry is already saved, so a failure here must not report a failed save.
    private func backUpRegistry(_ preEncodedData: Data? = nil) {
        do {
            let data = try preEncodedData ?? Data(contentsOf: registryURL)
            try writePrivateFile(data, to: backupURL)
        } catch { }
    }

    func load() throws -> [Profile] { try locked { try read().profiles } }

    func seed() throws {
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            if registry.profiles.isEmpty && loaded.data == nil {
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
                if !fm.fileExists(atPath: backupURL.path) { backUpRegistry(loaded.data) }
                return
            }
            registry.version = 2
            try write(registry, previousData: loaded.data)
        }
    }

    // MARK: - Profile Icons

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

    // MARK: - Profile CRUD & Reordering

    @discardableResult
    func save(
        id: UUID? = nil,
        name: String,
        color: ProfileColor,
        icon: ProfileIconUpdate? = nil,
        openAtStartup: Bool? = nil,
        shortcut: ProfileShortcut?? = nil,
        claudeCodeIsolation: ClaudeCodeIsolation? = nil
    ) throws -> UUID {
        let name = try checkedName(name)
        let validatedIconText: String?? = try icon.map { try checkedIconText($0.text) }
        return try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            guard !hasActiveNameConflict(name, excluding: id, in: registry.profiles) else {
                throw ProfileError.message("An active profile already uses that name.")
            }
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
            if !registry.profiles[index].isMain, let claudeCodeIsolation {
                registry.profiles[index].claudeCodeIsolation = claudeCodeIsolation == .shared ? nil : claudeCodeIsolation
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
                    try writePrivateFile(data, to: iconURL)
                    registry.profiles[index].iconImageToken = UUID().uuidString
                }
            }
            try write(registry, previousData: loaded.data)
            return result
        }
    }

    func reorder(_ ids: [UUID]) throws {
        guard Set(ids).count == ids.count else {
            throw ProfileError.message("Duplicate profile IDs cannot be reordered.")
        }
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            let byID = Dictionary(uniqueKeysWithValues: registry.profiles.map { ($0.id, $0) })
            var reordered: [Profile] = []
            reordered.reserveCapacity(registry.profiles.count)
            for id in ids {
                guard let profile = byID[id] else {
                    throw ProfileError.message("Cannot reorder an unknown profile.")
                }
                reordered.append(profile)
            }
            let specified = Set(ids)
            for profile in registry.profiles where !specified.contains(profile.id) {
                reordered.append(profile)
            }
            if reordered.map(\.id) != registry.profiles.map(\.id) {
                registry.profiles = reordered
                try write(registry, previousData: loaded.data)
            }
        }
    }

    func recordLauncherPath(_ path: String, for id: UUID) throws {
        let normalized = try checkedLauncherPath(path)
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            var paths = registry.profiles[i].launcherPaths ?? []
            if !paths.contains(normalized) {
                paths.append(normalized)
                registry.profiles[i].launcherPaths = paths
                try write(registry, previousData: loaded.data)
            }
        }
    }

    func setLauncherPaths(_ paths: [String], for id: UUID) throws {
        try setLauncherPathsBatch([id: paths])
    }

    func setLauncherPathsBatch(_ updates: [UUID: [String]]) throws {
        guard !updates.isEmpty else { return }
        var normalizedMap: [UUID: [String]?] = [:]
        for (id, paths) in updates {
            var unique: [String] = []
            for path in paths {
                let normalized = try checkedLauncherPath(path)
                if !unique.contains(normalized) {
                    unique.append(normalized)
                }
            }
            normalizedMap[id] = unique.isEmpty ? nil : unique
        }
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            var changed = false
            for (id, updated) in normalizedMap {
                guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                    if updates.count == 1 {
                        throw ProfileError.message("Profile not found.")
                    }
                    continue
                }
                if registry.profiles[i].launcherPaths != updated {
                    registry.profiles[i].launcherPaths = updated
                    changed = true
                }
            }
            if changed {
                try write(registry, previousData: loaded.data)
            }
        }
    }

    func setArchived(_ id: UUID, _ archived: Bool) throws {
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            guard !registry.profiles[i].isMain else {
                throw ProfileError.message("The main profile represents your regular Claude app and cannot be archived.")
            }
            if !archived && hasActiveNameConflict(registry.profiles[i].name, excluding: id, in: registry.profiles) {
                throw ProfileError.message("Rename the active profile with this name before restoring this one.")
            }
            registry.profiles[i].archived = archived
            try write(registry, previousData: loaded.data)
        }
    }

    /// Removes a non-Main profile from the registry and returns its tracked launcher paths.
    @discardableResult
    func removeProfile(_ id: UUID) throws -> [String] {
        try locked {
            let loaded = try readWithData()
            var registry = loaded.registry
            guard let i = registry.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfileError.message("Profile not found.")
            }
            guard !registry.profiles[i].isMain else {
                throw ProfileError.message("The main profile represents your regular Claude app and cannot be removed.")
            }
            let tracked = registry.profiles[i].trackedLauncherPaths
            registry.profiles.remove(at: i)
            try write(registry, previousData: loaded.data)
            return tracked
        }
    }

    func profile(_ id: UUID) throws -> Profile {
        guard let p = try load().first(where: { $0.id == id && !$0.archived }) else {
            throw ProfileError.message("This profile is archived or missing. Open the profile manager to manage it.")
        }
        return p
    }

    /// Resolves a profile query in precedence order:
    /// 1. Exact UUID
    /// 2. Exact case-insensitive name
    /// 3. 1-based active slot index
    /// 4. Unique case-insensitive prefix (throws listing all conflicts if ambiguous)
    func resolveProfile(query: String, includeArchived: Bool = false) throws -> Profile {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsControlCharacters(trimmed) else {
            throw ProfileError.message("Provide a valid profile ID or name.")
        }
        let all = try load()
        let active = all.filter { !$0.archived }
        let searchPool = includeArchived ? all : active

        // 1. Exact UUID
        if let uuid = UUID(uuidString: trimmed) {
            guard let match = all.first(where: { $0.id == uuid }) else {
                throw ProfileError.message("No profile matches ID \(trimmed).")
            }
            if !includeArchived && match.archived {
                throw ProfileError.message("Profile \"\(match.name)\" is archived. Restore it before opening.")
            }
            return match
        }

        // 2. Exact case-insensitive name
        let exactActive = active.filter { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
        if exactActive.count == 1 {
            return exactActive[0]
        }
        let exactArchived = all.filter { $0.archived && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
        if !exactArchived.isEmpty {
            if includeArchived {
                if exactArchived.count == 1 { return exactArchived[0] }
                let names = exactArchived.map { "\($0.name) (\($0.id.uuidString.prefix(8)))" }.joined(separator: ", ")
                throw ProfileError.message("Multiple archived profiles match \"\(trimmed)\": \(names). Use the profile UUID.")
            }
            throw ProfileError.message("Profile \"\(trimmed)\" is archived. Restore it before opening.")
        }

        // 3. 1-based active slot number
        if let slot = Int(trimmed), slot >= 1, slot <= active.count {
            return active[slot - 1]
        }

        // 4. Unique case-insensitive prefix
        let lowered = trimmed.lowercased()
        let prefixMatches = searchPool.filter { $0.name.lowercased().hasPrefix(lowered) }
        if prefixMatches.count == 1 {
            return prefixMatches[0]
        }
        if prefixMatches.count > 1 {
            let names = prefixMatches.map(\.name).joined(separator: ", ")
            throw ProfileError.message("Profile prefix \"\(trimmed)\" is ambiguous. Matches: \(names).")
        }

        if !includeArchived {
            let archivedPrefix = all.filter { $0.archived && $0.name.lowercased().hasPrefix(lowered) }
            if archivedPrefix.count == 1 {
                throw ProfileError.message("Profile \"\(archivedPrefix[0].name)\" is archived. Restore it before opening.")
            }
        }

        throw ProfileError.message("No \(includeArchived ? "" : "active ")profile named \"\(trimmed)\" was found.")
    }

    // MARK: - Storage Paths & Disk Usage

    func profileFolderURL(_ id: UUID) -> URL {
        root.appendingPathComponent("profiles/\(id.uuidString)", isDirectory: true)
    }

    func appCopyFolderURL(_ id: UUID) -> URL {
        root.appendingPathComponent("apps/\(id.uuidString)", isDirectory: true)
    }

    func dataURL(_ id: UUID) -> URL {
        root.appendingPathComponent("profiles/\(id.uuidString)/desktop", isDirectory: true)
    }

    func claudeConfigURL(_ id: UUID) -> URL {
        root.appendingPathComponent("profiles/\(id.uuidString)/claude-code", isDirectory: true)
    }

    func dataRootURL(for profile: Profile, mainConfigRoot: URL? = nil) -> URL {
        if profile.isMain {
            return mainConfigRoot ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        }
        return dataURL(profile.id)
    }

    func prepare(_ id: UUID) throws -> URL {
        guard !(try profile(id)).isMain else {
            throw ProfileError.message("The main profile uses Claude's original storage and needs no separate folder.")
        }
        let url = dataURL(id)
        try privateDirectory(url)
        return url
    }

    @discardableResult
    func prepareClaudeConfig(_ id: UUID, seedNonSensitivePreferences: Bool = true) throws -> URL {
        guard !(try profile(id)).isMain else {
            throw ProfileError.message("The main profile uses ~/.claude directly.")
        }
        let url = claudeConfigURL(id)
        let isNew = !fm.fileExists(atPath: url.path)
        try privateDirectory(url)
        if isNew && seedNonSensitivePreferences {
            let sourceSettings = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
            let targetSettings = url.appendingPathComponent("settings.json")
            if !fm.fileExists(atPath: targetSettings.path),
               (try? rejectSymlink(sourceSettings)) != nil,
               let data = try? Data(contentsOf: sourceSettings),
               let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Only seed safe non-sensitive UI preferences (never auth, tokens, history, or CLAUDE.md).
                let allowedKeys: Set<String> = ["theme", "preferredNotifChannel", "verbose", "autoUpdates"]
                let filtered = raw.filter { allowedKeys.contains($0.key) }
                if !filtered.isEmpty,
                   let encoded = try? JSONSerialization.data(withJSONObject: filtered, options: [.prettyPrinted, .sortedKeys]) {
                    try? writePrivateFile(encoded, to: targetSettings)
                }
            }
        }
        return url
    }

    /// Computes total regular-file bytes under `profiles/<id>` and `apps/<id>`, skipping symlinks.
    func profileStorageBytes(_ id: UUID) -> Int64 {
        let roots = [profileFolderURL(id), appCopyFolderURL(id)]
        var total: Int64 = 0
        for dir in roots {
            guard (try? rejectSymlink(dir)) != nil,
                  fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: []
                  ) else {
                continue
            }
            for case let fileURL as URL in enumerator {
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else {
                    continue
                }
                if values.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                if values.isRegularFile == true, let size = values.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// Scans `~/Library/Application Support/` for existing `Claude-*` folders not managed by POLR Switch.
    func discoverImportableFolders(in applicationSupportURL: URL? = nil) -> [ImportableFolder] {
        let base = applicationSupportURL
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let excludedNames: Set<String> = ["Claude", "Claude Profiles"]
        var found: [ImportableFolder] = []
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix("Claude-"),
                  !excludedNames.contains(name),
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }
            let suffix = String(name.dropFirst("Claude-".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let suggested = suffix.isEmpty ? name : suffix
            found.append(ImportableFolder(url: url, suggestedName: String(suggested.prefix(60))))
        }
        return found.sorted { $0.suggestedName.localizedCaseInsensitiveCompare($1.suggestedName) == .orderedAscending }
    }

    // MARK: - MCP & Desktop Extensions Inspection and Selective Copy

    func mcpConfigURL(for profile: Profile, mainConfigRoot: URL? = nil) -> URL {
        dataRootURL(for: profile, mainConfigRoot: mainConfigRoot)
            .appendingPathComponent("claude_desktop_config.json")
    }

    private func readMCPConfig(
        at url: URL,
        role: String,
        missingError: String? = nil,
        leaveUntouchedSuffix: Bool = false
    ) throws -> (data: Data, object: [String: Any])? {
        try rejectSymlink(url, message: "The \(role) MCP config path must not be a symbolic link.")
        guard fm.fileExists(atPath: url.path) else {
            if let missingError {
                throw ProfileError.message(missingError)
            }
            return nil
        }
        let suffix = leaveUntouchedSuffix ? " It was left untouched." : ""
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= Self.maxMCPConfigBytes else {
            throw ProfileError.message("The \(role) claude_desktop_config.json is invalid or too large.\(suffix)")
        }
        let data = try Data(contentsOf: url)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProfileError.message("The \(role) claude_desktop_config.json is not valid JSON.\(suffix)")
        }
        return (data, object)
    }

    func mcpInventory(for profile: Profile, mainConfigRoot: URL? = nil) -> MCPInventory {
        let baseDir = dataRootURL(for: profile, mainConfigRoot: mainConfigRoot)
        var servers: [MCPServerInfo] = []
        let configURL = baseDir.appendingPathComponent("claude_desktop_config.json")
        if let parsed = try? readMCPConfig(at: configURL, role: "profile"),
           let map = parsed.object["mcpServers"] as? [String: Any] {
            for name in map.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
                let entry = map[name] as? [String: Any] ?? [:]
                let command = entry["command"] as? String
                let urlStr = entry["url"] as? String
                let transport: String
                if let command, !command.isEmpty {
                    transport = command
                } else if let urlStr, !urlStr.isEmpty {
                    transport = "HTTP/SSE"
                } else {
                    transport = "Custom"
                }
                let envMap = entry["env"] as? [String: Any]
                let headersMap = entry["headers"] as? [String: Any]
                let hasCreds = (envMap?.isEmpty == false) || (headersMap?.isEmpty == false)
                servers.append(MCPServerInfo(name: name, transportSummary: transport, hasCredentials: hasCreds))
            }
        }

        var extensions: [DesktopExtensionInfo] = []
        let extDir = baseDir.appendingPathComponent("Claude Extensions", isDirectory: true)
        let extSettingsDir = baseDir.appendingPathComponent("Claude Extensions Settings", isDirectory: true)
        if (try? rejectSymlink(extDir)) != nil,
           let entries = try? fm.contentsOfDirectory(
            at: extDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
           ) {
            for entry in entries {
                guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true,
                      values.isSymbolicLink != true,
                      let extID = try? checkedExtensionID(entry.lastPathComponent) else {
                    continue
                }
                let settingsFile = extSettingsDir.appendingPathComponent("\(extID).json")
                let hasSettings = (try? rejectSymlink(settingsFile)) != nil && fm.fileExists(atPath: settingsFile.path)
                extensions.append(DesktopExtensionInfo(id: extID, hasSettingsFile: hasSettings))
            }
            extensions.sort { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
        }
        return MCPInventory(servers: servers, extensions: extensions)
    }

    func copyMCPServers(
        from source: Profile,
        to target: Profile,
        mode: MCPCopyMode,
        selectedServers: Set<String>? = nil,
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
        guard let sourceParsed = try readMCPConfig(
            at: sourceURL,
            role: "source",
            missingError: "\(source.name) does not have a claude_desktop_config.json file yet."
        ) else {
            throw ProfileError.message("\(source.name) does not have a claude_desktop_config.json file yet.")
        }
        guard let allSourceServers = sourceParsed.object["mcpServers"] as? [String: Any], !allSourceServers.isEmpty else {
            throw ProfileError.message("\(source.name) has no MCP servers configured in claude_desktop_config.json.")
        }

        let chosenServers: [String: Any]
        if let selectedServers {
            chosenServers = allSourceServers.filter { selectedServers.contains($0.key) }
            guard !chosenServers.isEmpty else {
                throw ProfileError.message("Select at least one MCP server to copy.")
            }
        } else {
            chosenServers = allSourceServers
        }

        let targetDir = targetURL.deletingLastPathComponent()
        try privateDirectory(targetDir)

        var targetObject: [String: Any] = [:]
        var backupFilename: String?
        if let targetParsed = try readMCPConfig(at: targetURL, role: "target", leaveUntouchedSuffix: true) {
            targetObject = targetParsed.object
            let baseBackup = "claude_desktop_config.backup-\(Self.backupTimestamp()).json"
            var candidateBackup = targetDir.appendingPathComponent(baseBackup)
            if fm.fileExists(atPath: candidateBackup.path) {
                candidateBackup = targetDir.appendingPathComponent("claude_desktop_config.backup-\(Self.backupTimestamp())-\(UUID().uuidString.prefix(6).lowercased()).json")
            }
            try writePrivateFile(targetParsed.data, to: candidateBackup, symlinkMessage: "The backup path must not be a symbolic link.")
            backupFilename = candidateBackup.lastPathComponent
        }

        switch mode {
        case .merge:
            var merged = (targetObject["mcpServers"] as? [String: Any]) ?? [:]
            for (key, value) in chosenServers {
                merged[key] = value
            }
            targetObject["mcpServers"] = merged
        case .replace:
            targetObject["mcpServers"] = chosenServers
        }

        let outputData = try JSONSerialization.data(withJSONObject: targetObject, options: [.prettyPrinted, .sortedKeys])
        try writePrivateFile(outputData, to: targetURL, symlinkMessage: "The target MCP config path must not be a symbolic link.")
        return MCPCopyResult(copiedCount: chosenServers.count, backupFilename: backupFilename)
    }

    /// Copies selected Claude Desktop Extensions (`Claude Extensions/<id>/` + `Claude Extensions Settings/<id>.json`).
    func copyDesktopExtensions(
        from source: Profile,
        to target: Profile,
        extensionIDs: Set<String>,
        mainConfigRoot: URL? = nil
    ) throws -> Int {
        guard source.id != target.id else {
            throw ProfileError.message("Choose a different source profile to copy extensions from.")
        }
        guard !source.archived && !target.archived else {
            throw ProfileError.message("Restore archived profiles before copying extensions.")
        }
        guard !extensionIDs.isEmpty else { return 0 }

        let validatedIDs = try extensionIDs.map { try checkedExtensionID($0) }.sorted()
        let lease = try operationLease(target.id)
        defer { lease.release() }

        let sourceBase = dataRootURL(for: source, mainConfigRoot: mainConfigRoot)
        let targetBase = dataRootURL(for: target, mainConfigRoot: mainConfigRoot)
        let sourceExtRoot = sourceBase.appendingPathComponent("Claude Extensions", isDirectory: true)
        let targetExtRoot = targetBase.appendingPathComponent("Claude Extensions", isDirectory: true)
        let sourceSettingsRoot = sourceBase.appendingPathComponent("Claude Extensions Settings", isDirectory: true)
        let targetSettingsRoot = targetBase.appendingPathComponent("Claude Extensions Settings", isDirectory: true)

        try rejectSymlink(sourceExtRoot, message: "The source extensions folder must not be a symbolic link.")
        try privateDirectory(targetExtRoot)

        var copied = 0
        for extID in validatedIDs {
            let srcFolder = sourceExtRoot.appendingPathComponent(extID, isDirectory: true)
            let dstFolder = targetExtRoot.appendingPathComponent(extID, isDirectory: true)
            try rejectSymlink(srcFolder, message: "An extension folder must not be a symbolic link.")
            try rejectSymlink(dstFolder, message: "The destination extension folder must not be a symbolic link.")
            guard fm.fileExists(atPath: srcFolder.path) else {
                throw ProfileError.message("Extension \"\(extID)\" was not found in \(source.name).")
            }
            // Reject any nested symlinks inside the source extension directory.
            if let enumerator = fm.enumerator(at: srcFolder, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) {
                for case let child as URL in enumerator {
                    if let vals = try? child.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                        throw ProfileError.message("Extension \"\(extID)\" contains a symbolic link and cannot be copied safely.")
                    }
                }
            }
            let stageFolder = targetExtRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: stageFolder) }
            try fm.copyItem(at: srcFolder, to: stageFolder)
            if fm.fileExists(atPath: dstFolder.path) {
                _ = try fm.replaceItemAt(dstFolder, withItemAt: stageFolder)
            } else {
                try fm.moveItem(at: stageFolder, to: dstFolder)
            }

            let srcSettings = sourceSettingsRoot.appendingPathComponent("\(extID).json")
            if fm.fileExists(atPath: srcSettings.path) {
                try rejectSymlink(srcSettings, message: "Extension settings must not be a symbolic link.")
                try privateDirectory(targetSettingsRoot)
                let dstSettings = targetSettingsRoot.appendingPathComponent("\(extID).json")
                let settingsData = try Data(contentsOf: srcSettings)
                try writePrivateFile(settingsData, to: dstSettings, symlinkMessage: "The destination extension settings path must not be a symbolic link.")
            }
            copied += 1
        }
        return copied
    }
}

// MARK: - LaunchSpec & Optimized ProcessSnapshotMatcher

struct LaunchSpec: Sendable {
    let app: URL
    let data: URL?
    let environment: [String: String]

    init(app: URL, data: URL?, environment: [String: String] = [:]) {
        self.app = app
        self.data = data
        self.environment = environment
    }

    var executable: URL { app.appendingPathComponent("Contents/MacOS/Claude") }
    var arguments: [String] { data.map { ["--user-data-dir=\($0.path)"] } ?? [] }

    func ownsExecutable(_ path: String) -> Bool {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path
    }

    static func isHelperProcess(_ arguments: [String]) -> Bool {
        arguments.contains(where: { $0.hasPrefix("--type=") })
    }

    /// Single-pass classification of process arguments.
    static func classifyArguments(_ arguments: [String]) -> (isHelper: Bool, userDataDirFlags: [String]) {
        var flags: [String] = []
        var isFirst = true
        for arg in arguments {
            if arg.hasPrefix("--type=") {
                return (true, [])
            }
            if isFirst {
                isFirst = false
                continue
            }
            if arg.hasPrefix("--user-data-dir=") || arg == "--user-data-dir" {
                flags.append(arg)
            }
        }
        return (false, flags)
    }

    func matchesFlags(_ flags: [String]) -> Bool {
        data == nil ? flags.isEmpty : flags.count == 1 && flags.first == self.arguments.first
    }

    func matchesArguments(_ arguments: [String]) -> Bool {
        let classified = Self.classifyArguments(arguments)
        guard !classified.isHelper else { return false }
        return matchesFlags(classified.userDataDirFlags)
    }

    func matches(_ arguments: [String]) -> Bool {
        guard let first = arguments.first, ownsExecutable(first) else { return false }
        return matchesArguments(arguments)
    }

    /// A profile copy that is running without its own data folder. Main is never drifted.
    func isDriftedArguments(_ arguments: [String]) -> Bool {
        let classified = Self.classifyArguments(arguments)
        guard data != nil, !classified.isHelper else { return false }
        return !matchesFlags(classified.userDataDirFlags)
    }

    /// A profile copy that is running without its own data folder. Main is never drifted.
    func isDriftedProcess(_ arguments: [String]) -> Bool {
        guard data != nil, let first = arguments.first, ownsExecutable(first) else { return false }
        return isDriftedArguments(arguments)
    }
}

struct ProcessObservation: Sendable {
    let pid: pid_t
    let executablePath: String
}

struct ProcessSnapshotOutput: Sendable {
    var running: Set<UUID> = []
    var drifted: Set<UUID> = []
    var profileByPID: [pid_t: UUID] = [:]
    var activeProfileID: UUID? = nil
    var statusError: String? = nil
}

enum ProcessSnapshotMatcher {
    /// Single-pass O(N + M) classification of running, drifted, and active frontmost profiles.
    static func match(
        profiles: [Profile],
        specForProfile: (Profile) -> LaunchSpec,
        processes: [ProcessObservation],
        frontmostPID: pid_t? = nil,
        resolvePath: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
        readArguments: (pid_t) throws -> [String],
        isLiveProcess: (pid_t) -> Bool
    ) -> ProcessSnapshotOutput {
        // Fast path: if no Claude processes are running, skip all path resolution and indexing.
        guard !processes.isEmpty else { return ProcessSnapshotOutput() }

        var resolvedCache: [String: String] = [:]
        resolvedCache.reserveCapacity(profiles.count + processes.count)
        func memoizedResolve(_ path: String) -> String {
            if let cached = resolvedCache[path] { return cached }
            let resolved = resolvePath(path)
            resolvedCache[path] = resolved
            return resolved
        }

        var index: [String: [(Profile, LaunchSpec)]] = [:]
        index.reserveCapacity(profiles.count)
        for profile in profiles {
            let spec = specForProfile(profile)
            let resolved = memoizedResolve(spec.executable.path)
            index[resolved, default: []].append((profile, spec))
        }

        var output = ProcessSnapshotOutput()
        for process in processes {
            guard isLiveProcess(process.pid) else { continue }
            let resolvedExecutable = memoizedResolve(process.executablePath)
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

            let classified = LaunchSpec.classifyArguments(arguments)
            guard !classified.isHelper else { continue }

            for (profile, spec) in candidates {
                if spec.matchesFlags(classified.userDataDirFlags) {
                    output.running.insert(profile.id)
                    output.profileByPID[process.pid] = profile.id
                    if let frontmostPID, process.pid == frontmostPID {
                        output.activeProfileID = profile.id
                    }
                } else if !profile.isMain && !profile.archived && spec.data != nil {
                    output.drifted.insert(profile.id)
                }
            }
        }
        return output
    }
}

// MARK: - URL Scheme & OAuth Relay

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
        let queryProfile = components?.queryItems?.first(where: { $0.name == "profile" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pathProfile: String? = {
            let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmedPath.isEmpty else { return nil }
            let firstSegment = trimmedPath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            let decoded = firstSegment.removingPercentEncoding ?? firstSegment
            let cleaned = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }()
        let profileParam = (queryProfile?.isEmpty == false) ? queryProfile : pathProfile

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

// MARK: - Process Arguments (Zero-Copy Slice Decoding)

enum ProcessArguments {
    static func decode(_ data: ArraySlice<UInt8>) throws -> [String] {
        guard data.count >= 5 else { throw ProfileError.message("Process details were incomplete.") }
        var count: Int32 = 0
        _ = withUnsafeMutableBytes(of: &count) { data.prefix(4).copyBytes(to: $0) }
        guard count > 0 && count < 16_384 else { throw ProfileError.message("Process argument count was invalid.") }
        var i = data.index(data.startIndex, offsetBy: 4)
        let end = data.endIndex
        while i < end && data[i] != 0 { i = data.index(after: i) }
        while i < end && data[i] == 0 { i = data.index(after: i) }
        var arguments: [String] = []
        arguments.reserveCapacity(Int(count))
        for _ in 0..<Int(count) {
            let start = i
            while i < end && data[i] != 0 { i = data.index(after: i) }
            guard i < end, let value = String(bytes: data[start..<i], encoding: .utf8) else {
                throw ProfileError.message("Could not read complete process arguments.")
            }
            arguments.append(value)
            i = data.index(after: i)
        }
        return arguments
    }

    static func decode(_ data: [UInt8]) throws -> [String] {
        try decode(data[...])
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
        return try decode(data[0..<size])
    }
}

// MARK: - Diagnostics Redactor

enum DiagnosticsRedactor {
    static func redact(_ text: String, homePath: String, profileNames: [String]) -> String {
        var sanitized = text
        if !homePath.isEmpty && homePath != "/" {
            let normalizedHome = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
            sanitized = sanitized.replacingOccurrences(of: normalizedHome, with: "~")
        }
        let orderedNames = profileNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }
        for name in orderedNames {
            sanitized = sanitized.replacingOccurrences(of: name, with: "<profile>", options: .caseInsensitive)
        }
        return sanitized
    }
}

// MARK: - Prioritized Banner Queue

enum BannerPriority: Int, Comparable, Sendable {
    case startupError = 0
    case claudeMissing = 1
    case statusError = 2
    case relayActive = 3
    case staleProfiles = 4
    case outdatedLaunchers = 5
    case appUpdate = 6
    case inlineNotice = 7

    static func < (lhs: BannerPriority, rhs: BannerPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct BannerQueueItem: Identifiable, Equatable, Sendable {
    let id: String
    let priority: BannerPriority
    let dedupeKey: String
}

enum PrioritizedBannerQueue {
    static func select(
        from items: [BannerQueueItem],
        maxVisible: Int = 2,
        expanded: Bool = false
    ) -> (visible: [BannerQueueItem], hiddenCount: Int) {
        var seen: Set<String> = []
        let sorted = items.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.id < rhs.id
        }
        var deduped: [BannerQueueItem] = []
        deduped.reserveCapacity(sorted.count)
        for item in sorted {
            if seen.insert(item.dedupeKey).inserted {
                deduped.append(item)
            }
        }
        if expanded || deduped.count <= maxVisible {
            return (deduped, 0)
        }
        return (Array(deduped.prefix(maxVisible)), deduped.count - maxVisible)
    }
}

// MARK: - Notification Click Router Pure State & Metadata-Only Parser

enum NotificationLogEvent: Equatable, Sendable {
    case posted(identifier: String, pid: pid_t)
    case clicked(identifier: String)
}

enum UserNotedLogParser {
    /// Parses metadata-only `usernoted` log lines for `com.anthropic.claudefordesktop`.
    /// Never extracts or returns notification titles, subtitles, or message bodies.
    static func parseLine(_ line: String) -> NotificationLogEvent? {
        guard line.contains("com.anthropic.claudefordesktop") else { return nil }
        guard let identifier = extractValue(forKeys: ["identifier=", "recordID=", "notificationID=", "id="], in: line),
              !identifier.isEmpty else {
            return nil
        }
        let lowered = line.lowercased()
        if lowered.contains("didactivate") || lowered.contains("response") || lowered.contains("clicked") || lowered.contains("deliveraction") {
            return .clicked(identifier: identifier)
        }
        if let pidStr = extractValue(forKeys: ["pid=", "clientPID=", "senderPID="], in: line),
           let pid = pid_t(pidStr), pid > 0 {
            return .posted(identifier: identifier, pid: pid)
        }
        return nil
    }

    private static func extractValue(forKeys keys: [String], in line: String) -> String? {
        for key in keys {
            guard let range = line.range(of: key) else { continue }
            let rest = line[range.upperBound...]
            let trimmed: Substring
            if rest.first == "\"" || rest.first == "'" {
                let quote = rest.first!
                let inner = rest.dropFirst()
                if let endQuote = inner.firstIndex(of: quote) {
                    trimmed = inner[..<endQuote]
                } else {
                    continue
                }
            } else {
                trimmed = rest.prefix(while: { !$0.isWhitespace && $0 != "," && $0 != ";" && $0 != ")" && $0 != "]" && $0 != "}" })
            }
            if !trimmed.isEmpty {
                return String(trimmed)
            }
        }
        return nil
    }
}

struct NotificationRouteTracker: Sendable {
    private struct Entry: Sendable {
        let pid: pid_t
        let recordedAt: Date
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    let maxEntries: Int
    let ttl: TimeInterval

    init(maxEntries: Int = 256, ttl: TimeInterval = 3600) {
        self.maxEntries = max(1, maxEntries)
        self.ttl = max(1, ttl)
    }

    var count: Int { entries.count }

    mutating func prune(now: Date = Date()) {
        let expiredKeys = entries.compactMap { key, entry in
            now.timeIntervalSince(entry.recordedAt) > ttl ? key : nil
        }
        for key in expiredKeys {
            entries.removeValue(forKey: key)
        }
        if !expiredKeys.isEmpty {
            let expiredSet = Set(expiredKeys)
            order.removeAll { expiredSet.contains($0) }
        }
    }

    mutating func recordPost(identifier: String, pid: pid_t, now: Date = Date()) {
        prune(now: now)
        if entries[identifier] == nil {
            order.append(identifier)
        }
        entries[identifier] = Entry(pid: pid, recordedAt: now)
        while entries.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    /// Returns the posting PID for a clicked notification if known and unexpired.
    mutating func consumeClick(identifier: String, now: Date = Date()) -> pid_t? {
        prune(now: now)
        guard let entry = entries.removeValue(forKey: identifier) else { return nil }
        order.removeAll { $0 == identifier }
        return entry.pid
    }
}

// MARK: - Local-Only JSONL Token & Cost Tracker

struct UsageTokenCounts: Equatable, Codable, Sendable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheCreationTokens: Int = 0
    var cacheReadTokens: Int = 0
    var estimatedCostUSD: Double = 0

    var totalTokens: Int {
        inputTokens + outputTokens + cacheCreationTokens + cacheReadTokens
    }

    mutating func add(_ other: UsageTokenCounts) {
        inputTokens += other.inputTokens
        outputTokens += other.outputTokens
        cacheCreationTokens += other.cacheCreationTokens
        cacheReadTokens += other.cacheReadTokens
        estimatedCostUSD += other.estimatedCostUSD
    }
}

struct UsageRecord: Equatable, Sendable {
    let timestamp: Date
    let model: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheCreationTokens: Int
    let cacheReadTokens: Int
}

struct ProfileUsageSummary: Equatable, Codable, Sendable {
    let profileID: UUID
    let profileName: String
    var last5Hours: UsageTokenCounts
    var today: UsageTokenCounts
    var last7Days: UsageTokenCounts
    var windowDays: Int
    var windowTotal: UsageTokenCounts
    var byModel: [String: UsageTokenCounts]

    var hasData: Bool {
        windowTotal.totalTokens > 0 || last7Days.totalTokens > 0 || today.totalTokens > 0
    }
}

enum ModelPricing {
    /// Static local USD per-million-token pricing estimates (zero network).
    static func estimateCostUSD(
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreationTokens: Int,
        cacheReadTokens: Int
    ) -> Double {
        let lower = model.lowercased()
        let rates: (input: Double, output: Double, cacheWrite: Double, cacheRead: Double)
        if lower.contains("opus") {
            rates = (15.0, 75.0, 18.75, 1.50)
        } else if lower.contains("haiku") {
            rates = (0.80, 4.0, 1.00, 0.08)
        } else {
            // Sonnet default
            rates = (3.0, 15.0, 3.75, 0.30)
        }
        let million = 1_000_000.0
        return (Double(inputTokens) * rates.input
                + Double(outputTokens) * rates.output
                + Double(cacheCreationTokens) * rates.cacheWrite
                + Double(cacheReadTokens) * rates.cacheRead) / million
    }

    static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    static func formatUSD(_ cost: Double) -> String {
        if cost < 0.01 && cost > 0 {
            return "<$0.01"
        }
        return String(format: "$%.2f", cost)
    }
}

final class LocalUsageTracker: @unchecked Sendable {
    private struct FileCacheEntry {
        var modDate: Date
        var byteOffset: UInt64
        var records: [UsageRecord]
    }

    private let lock = NSLock()
    private var fileCache: [String: FileCacheEntry] = [:]

    /// Parses numeric token metadata from a single JSONL line; ignores all message text and malformed lines.
    static func parseJSONLLine(_ data: Data) -> UsageRecord? {
        guard !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let message = json["message"] as? [String: Any]
        let usage = (message?["usage"] as? [String: Any]) ?? (json["usage"] as? [String: Any])
        guard let usage else { return nil }

        let input = (usage["input_tokens"] as? NSNumber)?.intValue ?? 0
        let output = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheCreate = (usage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheRead = (usage["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0
        guard input + output + cacheCreate + cacheRead > 0 else { return nil }

        let model = (message?["model"] as? String) ?? (json["model"] as? String) ?? "claude-sonnet"
        let timestamp: Date
        if let tsStr = json["timestamp"] as? String, let parsed = parseISO8601(tsStr) {
            timestamp = parsed
        } else if let tsNum = json["timestamp"] as? NSNumber {
            let secs = tsNum.doubleValue > 10_000_000_000 ? tsNum.doubleValue / 1000.0 : tsNum.doubleValue
            timestamp = Date(timeIntervalSince1970: secs)
        } else {
            timestamp = Date()
        }
        return UsageRecord(
            timestamp: timestamp,
            model: model,
            inputTokens: max(0, input),
            outputTokens: max(0, output),
            cacheCreationTokens: max(0, cacheCreate),
            cacheReadTokens: max(0, cacheRead)
        )
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    func transcriptDirectories(for profile: Profile, store: ProfileStore, homeURL: URL? = nil) -> [URL] {
        let home = homeURL ?? FileManager.default.homeDirectoryForCurrentUser
        if profile.isMain {
            return [
                home.appendingPathComponent(".claude/projects", isDirectory: true),
                home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
            ]
        }
        var dirs = [store.dataURL(profile.id)]
        if profile.resolvedClaudeCodeIsolation == .isolated {
            dirs.append(store.claudeConfigURL(profile.id).appendingPathComponent("projects", isDirectory: true))
        }
        return dirs
    }

    func scan(
        profiles: [Profile],
        store: ProfileStore,
        days: Int = 30,
        now: Date = Date(),
        homeURL: URL? = nil,
        overrideDirectories: [UUID: [URL]]? = nil
    ) -> [UUID: ProfileUsageSummary] {
        var result: [UUID: ProfileUsageSummary] = [:]
        for profile in profiles where !profile.archived {
            let dirs = overrideDirectories?[profile.id] ?? transcriptDirectories(for: profile, store: store, homeURL: homeURL)
            let records = loadRecords(in: dirs, store: store)
            result[profile.id] = Self.aggregate(
                records: records,
                profileID: profile.id,
                profileName: profile.name,
                days: days,
                now: now
            )
        }
        return result
    }

    private func loadRecords(in directories: [URL], store: ProfileStore) -> [UsageRecord] {
        let fm = FileManager()
        var allRecords: [UsageRecord] = []
        for dir in directories {
            guard (try? store.rejectSymlink(dir)) != nil,
                  fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
                    options: []
                  ) else {
                continue
            }
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]) else {
                    continue
                }
                if vals.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                guard vals.isRegularFile == true, fileURL.pathExtension == "jsonl" else { continue }
                let modDate = vals.contentModificationDate ?? .distantPast
                let fileSize = UInt64(max(0, vals.fileSize ?? 0))
                let records = readIncremental(fileURL: fileURL, modDate: modDate, fileSize: fileSize)
                allRecords.append(contentsOf: records)
            }
        }
        return allRecords
    }

    private func readIncremental(fileURL: URL, modDate: Date, fileSize: UInt64) -> [UsageRecord] {
        let path = fileURL.path
        lock.lock()
        let cached = fileCache[path]
        lock.unlock()

        if let cached, cached.modDate == modDate && cached.byteOffset == fileSize {
            return cached.records
        }

        var records: [UsageRecord]
        var startOffset: UInt64 = 0
        if let cached, fileSize >= cached.byteOffset {
            records = cached.records
            startOffset = cached.byteOffset
        } else {
            records = []
            startOffset = 0
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return records
        }
        defer { try? handle.close() }
        if startOffset > 0 {
            do { try handle.seek(toOffset: startOffset) } catch { return records }
        }
        let appended = (try? handle.readToEnd()) ?? Data()
        if !appended.isEmpty {
            let newline: UInt8 = 0x0A
            var lineStart = appended.startIndex
            for idx in appended.indices {
                if appended[idx] == newline {
                    if let record = Self.parseJSONLLine(Data(appended[lineStart..<idx])) {
                        records.append(record)
                    }
                    lineStart = appended.index(after: idx)
                }
            }
            if lineStart < appended.endIndex {
                if let record = Self.parseJSONLLine(Data(appended[lineStart..<appended.endIndex])) {
                    records.append(record)
                }
            }
        }
        let newOffset = startOffset + UInt64(appended.count)
        lock.lock()
        fileCache[path] = FileCacheEntry(modDate: modDate, byteOffset: newOffset, records: records)
        lock.unlock()
        return records
    }

    static func aggregate(
        records: [UsageRecord],
        profileID: UUID,
        profileName: String,
        days: Int = 30,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ProfileUsageSummary {
        let safeDays = max(1, days)
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        let startOfToday = calendar.startOfDay(for: now)
        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        let windowStart = now.addingTimeInterval(-Double(safeDays) * 86_400)

        var last5h = UsageTokenCounts()
        var today = UsageTokenCounts()
        var last7d = UsageTokenCounts()
        var windowTotal = UsageTokenCounts()
        var byModel: [String: UsageTokenCounts] = [:]

        for rec in records {
            let cost = ModelPricing.estimateCostUSD(
                model: rec.model,
                inputTokens: rec.inputTokens,
                outputTokens: rec.outputTokens,
                cacheCreationTokens: rec.cacheCreationTokens,
                cacheReadTokens: rec.cacheReadTokens
            )
            let counts = UsageTokenCounts(
                inputTokens: rec.inputTokens,
                outputTokens: rec.outputTokens,
                cacheCreationTokens: rec.cacheCreationTokens,
                cacheReadTokens: rec.cacheReadTokens,
                estimatedCostUSD: cost
            )
            if rec.timestamp >= fiveHoursAgo { last5h.add(counts) }
            if rec.timestamp >= startOfToday { today.add(counts) }
            if rec.timestamp >= sevenDaysAgo { last7d.add(counts) }
            if rec.timestamp >= windowStart {
                windowTotal.add(counts)
                var modelEntry = byModel[rec.model] ?? UsageTokenCounts()
                modelEntry.add(counts)
                byModel[rec.model] = modelEntry
            }
        }

        return ProfileUsageSummary(
            profileID: profileID,
            profileName: profileName,
            last5Hours: last5h,
            today: today,
            last7Days: last7d,
            windowDays: safeDays,
            windowTotal: windowTotal,
            byModel: byModel
        )
    }
}
