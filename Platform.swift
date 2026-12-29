import AppKit
import Darwin
import ServiceManagement
import Carbon
import CryptoKit

struct RefreshSnapshot: Sendable {
    let running: Set<UUID>
    let drifted: Set<UUID>
    let statusError: String?
    let cloneVersions: [UUID: String]
    let staleProfiles: Set<UUID>
    let installedVersion: String
    let claudeInstalled: Bool
}

enum ClaudeLauncher {
    static let bundleIdentifier = "com.anthropic.claudefordesktop"
    static let defaultApp = URL(fileURLWithPath: "/Applications/Claude.app", isDirectory: true)
    private static let customAppPathKey = "CustomClaudeAppPath"

    static var customAppPath: String? {
        UserDefaults.standard.string(forKey: customAppPathKey)
    }

    static var app: URL {
        if let custom = customAppPath, !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return defaultApp
    }

    static func version(of app: URL) -> String? {
        bundleInfo(app)?["CFBundleShortVersionString"] as? String
    }

    private static func isClaude(_ app: URL) -> Bool {
        bundleInfo(app)?["CFBundleIdentifier"] as? String == bundleIdentifier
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
        let executable = standardized.appendingPathComponent("Contents/MacOS/Claude")
        var execInfo = stat()
        guard Darwin.lstat(executable.path, &execInfo) == 0,
              (execInfo.st_mode & S_IFMT) != S_IFLNK,
              isClaude(standardized),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ProfileError.message("Selected app is not a valid Claude Desktop bundle.")
        }
    }

    static func isValidClaudeApp(at url: URL) -> Bool {
        (try? validateClaudeApp(at: url)) != nil
    }

    static func setCustomAppURL(_ url: URL?) throws {
        guard let url else {
            UserDefaults.standard.removeObject(forKey: customAppPathKey)
            return
        }
        try validateClaudeApp(at: url)
        UserDefaults.standard.set(url.standardizedFileURL.path, forKey: customAppPathKey)
    }

    static var isInstalled: Bool {
        isValidClaudeApp(at: app)
    }

    static var version: String {
        guard isValidClaudeApp(at: app),
              let short = version(of: app),
              !short.isEmpty else {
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
        return LaunchSpec(app: profile.isMain ? app : copy, data: profile.isMain ? nil : store.dataURL(profile.id))
    }

    private static func isLivePID(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid, 0) == 0 || errno != ESRCH
    }

    private static func isLiveProcess(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        return isLivePID(app.processIdentifier)
    }

    private static func runningClaudeApplications() -> [NSRunningApplication] {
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

    static func snapshot(profiles: [Profile], store: ProfileStore) -> RefreshSnapshot {
        let claudeInstalled = isInstalled
        let installedVersion = version
        let observations: [ProcessObservation] = runningClaudeApplications().compactMap { app in
            guard isLiveProcess(app), let path = app.executableURL?.path else { return nil }
            return ProcessObservation(pid: app.processIdentifier, executablePath: path)
        }
        let matched = ProcessSnapshotMatcher.match(
            profiles: profiles,
            specForProfile: { spec($0, store: store) },
            processes: observations,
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

    private static func isUnlocked(_ copy: URL) -> Bool {
        var info = stat()
        return lstat(copy.deletingLastPathComponent().path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) == 0
    }

    static func protectCopies(profiles: [Profile], store: ProfileStore, except: Set<UUID> = []) {
        let fm = FileManager.default
        for profile in profiles where !profile.isMain && !profile.archived && !except.contains(profile.id) {
            let copy = spec(profile, store: store).app
            // Check the flag first, so routine polling never holds a lease that a launcher needs.
            guard fm.fileExists(atPath: copy.path), isUnlocked(copy),
                  let lease = try? store.operationLease(profile.id) else { continue }
            defer { lease.release() }
            try? setCopyImmutable(copy, immutable: true)
        }
    }

    static func protectCopies(_ store: ProfileStore, except: Set<UUID> = []) {
        guard let profiles = try? store.load() else { return }
        protectCopies(profiles: profiles, store: store, except: except)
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
        if isClaude(target),
           let current = version(of: target),
           let sourceVersion = version(of: source),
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
        guard isValidClaudeApp(at: app) else {
            throw ProfileError.message("Install Claude Desktop in Applications before opening a profile.")
        }
        if !profile.isMain { _ = try store.prepare(id) }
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
            let legacy = LaunchSpec(app: app, data: store.dataURL(id))
            guard try running(legacy) == nil else {
                throw ProfileError.message("Quit this profile's older Claude window before opening its updated app copy. Its data is preserved.")
            }
            try await prepareCopy(spec.app, from: app, store: store)
            if try ProfileArtwork.needsApply(for: profile, store: store) {
                // setIcon writes Icon\r beside Claude.app. That needs a writable apps/<id> folder.
                try setCopyImmutable(spec.app, immutable: false)
                defer { try? setCopyImmutable(spec.app, immutable: true) }
                try ProfileArtwork.apply(to: profile, store: store)
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        config.arguments = spec.arguments
        let opened = try await NSWorkspace.shared.openApplication(at: spec.app, configuration: config)
        if let existing, opened.processIdentifier != existing.processIdentifier {
            throw ProfileError.message("macOS selected a different Claude process. Close that extra window and reopen the intended profile from this manager.")
        }
        // shortcut: verify launch identity, not account identity; account checks remain part of setup.
        for _ in 0..<20 {
            if !isLiveProcess(opened) { break }
            if let args = try? ProcessArguments.read(opened.processIdentifier), spec.matches(args) {
                return opened.processIdentifier
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw ProfileError.message("This Claude window did not use the intended profile. Quit that window and reopen it using the manager or its named launcher.")
    }

    @MainActor
    static func relaunchAndUpdate(_ id: UUID, store: ProfileStore) async throws -> pid_t {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        let profile = try store.profile(id)
        guard !profile.isMain else {
            throw ProfileError.message("Main uses the installed Claude app directly and does not need a clone update.")
        }
        guard isValidClaudeApp(at: app) else {
            throw ProfileError.message("Install Claude Desktop in Applications before updating a profile.")
        }
        let spec = spec(profile, store: store)
        let runningApps = try instances(spec)
        if !runningApps.isEmpty {
            try await terminateProcesses(
                runningApps,
                maxPolls: 60,
                terminateError: "Could not ask \(profile.name) to quit for update. Close that window and try again.",
                timeoutError: "\(profile.name) did not close in time. Finish closing that window before updating."
            )
        }
        _ = try store.prepare(id)
        try await prepareCopy(spec.app, from: app, store: store)
        try setCopyImmutable(spec.app, immutable: false)
        defer { try? setCopyImmutable(spec.app, immutable: true) }
        try ProfileArtwork.apply(to: profile, store: store)

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        config.arguments = spec.arguments
        let opened = try await NSWorkspace.shared.openApplication(at: spec.app, configuration: config)
        for _ in 0..<20 {
            if !isLiveProcess(opened) { break }
            if let args = try? ProcessArguments.read(opened.processIdentifier), spec.matches(args) {
                return opened.processIdentifier
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw ProfileError.message("Updated \(profile.name) did not report the expected profile arguments. Reopen it from the manager.")
    }

    @MainActor
    static func setArchived(_ id: UUID, _ archived: Bool, store: ProfileStore) throws {
        let lease = try store.operationLease(id)
        defer { lease.release() }
        guard let profile = try store.load().first(where: { $0.id == id }) else {
            throw ProfileError.message("Profile not found.")
        }
        if archived {
            let legacy = LaunchSpec(app: app, data: profile.isMain ? nil : store.dataURL(id))
            guard try running(spec(profile, store: store)) == nil, try running(legacy) == nil else {
                throw ProfileError.message("Quit this profile's Claude window before archiving it. Its data and saved login will be kept.")
            }
        }
        try store.setArchived(id, archived)
    }
}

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

    @MainActor
    private static let backgroundCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    @MainActor
    private static let badgeCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    @MainActor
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

    @MainActor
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

    static func color(_ color: ProfileColor) -> NSColor {
        switch color {
        case .orange: return .systemOrange
        case .green: return .systemGreen
        case .purple: return .systemPurple
        case .blue: return .systemBlue
        }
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

    private static func renderPNG(size: Int, draw: (CGFloat) -> Void) -> Data? {
        renderBitmap(size: size, draw: draw)?.representation(using: .png, properties: [:])
    }

    private static func drawAspectFill(_ source: NSImage, in rect: NSRect) {
        guard source.size.width > 0, source.size.height > 0 else { return }
        let imgScale = max(rect.width / source.size.width, rect.height / source.size.height)
        let drawW = source.size.width * imgScale
        let drawH = source.size.height * imgScale
        let drawRect = NSRect(x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
        source.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    static func normalizedBackgroundPNG(from url: URL) throws -> Data {
        guard let source = NSImage(contentsOf: url),
              source.size.width > 0, source.size.height > 0 else {
            throw ProfileError.message("Could not read that image file. Choose a PNG, JPEG, or HEIC image.")
        }
        let maxRep = source.representations.max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        let srcW = (maxRep?.pixelsWide ?? 0) > 0 ? CGFloat(maxRep!.pixelsWide) : source.size.width
        let srcH = (maxRep?.pixelsHigh ?? 0) > 0 ? CGFloat(maxRep!.pixelsHigh) : source.size.height
        let side = min(1024, max(1, Int(min(srcW, srcH).rounded())))
        guard let pngData = renderPNG(size: side, draw: { s in
            drawAspectFill(source, in: NSRect(x: 0, y: 0, width: s, height: s))
        }) else {
            throw ProfileError.message("Could not read that image file. Choose a PNG, JPEG, or HEIC image.")
        }
        return pngData
    }

    static func loadBackgroundImage(for profile: Profile, store: ProfileStore) -> NSImage? {
        guard profile.iconImageToken != nil, let data = store.loadIconImageData(profile.id) else {
            return nil
        }
        return NSImage(data: data)
    }

    @MainActor
    static func cachedBackgroundImage(for profile: Profile, store: ProfileStore) -> NSImage? {
        guard let token = profile.iconImageToken else { return nil }
        let key = "\(store.root.path)|\(profile.id.uuidString)|\(token)" as NSString
        if let cached = backgroundCache.object(forKey: key) {
            return cached
        }
        guard let loaded = loadBackgroundImage(for: profile, store: store) else { return nil }
        let cost = Int(loaded.size.width * loaded.size.height * 4)
        backgroundCache.setObject(loaded, forKey: key, cost: max(1, cost))
        return loaded
    }

    @MainActor
    static func cachedBadgeImage(for profile: Profile, store: ProfileStore, size: Int) -> NSImage? {
        let key = "\(store.root.path)|\(profile.id.uuidString)|\(profile.resolvedIconText)|\(profile.resolvedIconPosition.rawValue)|\(profile.color.rawValue)|\(profile.iconImageToken ?? "")|\(size)" as NSString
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

    static func png(profile: Profile, store: ProfileStore, size: Int) -> Data? {
        png(
            text: profile.resolvedIconText,
            position: profile.resolvedIconPosition,
            color: profile.color,
            backgroundImage: loadBackgroundImage(for: profile, store: store),
            size: size
        )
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

                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: NSColor.white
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
                    NSColor.black.withAlphaComponent(0.55).setFill()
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

    static func manager(for launcherIdentifier: String, in candidates: [URL]) -> URL? {
        let identifier = launcherIdentifier.components(separatedBy: ".profile.")[0]
        return candidates.first {
            guard let info = bundleInfo($0) else { return false }
            return info["CFBundleIdentifier"] as? String == identifier && delegates(info)
        }
    }

    static func isOutdated(_ launcher: URL, for profile: Profile) -> Bool {
        guard canReplace(at: launcher), let info = bundleInfo(launcher) else { return false }
        return info["ProfileID"] as? String == profile.id.uuidString && !delegates(info)
    }

    static func outdated(for profile: Profile, identifier: String) -> [URL] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "\(identifier).profile.\(profile.id.uuidString.lowercased())")
            .filter { !$0.pathComponents.contains(".Trash") && isOutdated($0, for: profile) }
    }

    /// Runs the installed manager's code, so a launcher never goes stale when the manager is updated.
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
                if process.terminationStatus == 0 { continuation.resume(); return }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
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
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        let plistURL = destination.appendingPathComponent("Contents/Info.plist")
        guard Darwin.lstat(plistURL.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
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
        let plistURL = destination.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let short = plist["CFBundleShortVersionString"] as? String,
              let build = plist["CFBundleVersion"] as? String else {
            return false
        }
        if compareVersions(short, metadata.shortVersion) == .orderedAscending { return true }
        if compareVersions(build, metadata.bundleVersion) == .orderedAscending { return true }
        return false
    }

    static func export(
        _ profile: Profile,
        to destination: URL,
        store: ProfileStore = .standard,
        executableURL: URL? = Bundle.main.executableURL,
        info: [String: Any]? = Bundle.main.infoDictionary
    ) async throws {
        guard canReplace(at: destination), let source = executableURL else {
            throw ProfileError.message("Choose a new launcher filename. Existing files are never overwritten.")
        }
        let metadata = try AppMetadata(info: info ?? [:])
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager()
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".profile-\(UUID().uuidString).app")
            defer { try? fm.removeItem(at: stage) }
            let macos = stage.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let resources = stage.appendingPathComponent("Contents/Resources", isDirectory: true)
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: macos.appendingPathComponent(metadata.executable))
            let plist = metadata.launcherInfo(profile)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: stage.appendingPathComponent("Contents/Info.plist"))
            let iconset = stage.appendingPathComponent("Profile.iconset", isDirectory: true)
            try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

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
            try await runLocalTool("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("Profile.icns").path])
            try fm.removeItem(at: iconset)
            try await runLocalTool("/usr/bin/codesign", ["--force", "--sign", "-", stage.path])
            try await runLocalTool("/usr/bin/codesign", ["--verify", "--strict", stage.path])
            var existingInfo = stat()
            if Darwin.lstat(destination.path, &existingInfo) == 0 {
                guard canReplace(at: destination) else {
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
            do {
                try await export(profile, to: url, store: store, executableURL: executableURL, info: info)
                report.refreshed.append(path)
            } catch {
                report.failed.append((path, error.localizedDescription))
            }
        }
        return report
    }
}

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

@MainActor
enum OAuthRelayController {
    private static let claudeProbeURL = URL(string: "claude://oauth-check")!

    static func currentHandlerURL() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: claudeProbeURL)
    }

    static func isPOLRSwitchDefaultHandler() -> Bool {
        guard let current = currentHandlerURL()?.standardizedFileURL else { return false }
        return current == Bundle.main.bundleURL.standardizedFileURL
    }

    static func claimScheme() async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "claude")
    }

    static func restoreClaudeHandler() async throws {
        guard ClaudeLauncher.isInstalled else { return }
        try await NSWorkspace.shared.setDefaultApplication(at: ClaudeLauncher.app, toOpenURLsWithScheme: "claude")
    }

    static func forward(_ url: URL, to profile: Profile, store: ProfileStore) async throws {
        guard ClaudeRelayRouter.isSupportedCallbackURL(url) else {
            throw ProfileError.message("Unsupported callback URL scheme.")
        }
        let spec = ClaudeLauncher.spec(profile, store: store)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        config.arguments = spec.arguments
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: spec.app, configuration: config)
        } catch {
            let safeURL = ClaudeRelayRouter.redactedURLDescription(url)
            throw ProfileError.message("Could not deliver sign-in callback (\(safeURL)) to \(profile.name). Try email-code sign-in instead.")
        }
    }
}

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
    private static let digitKeyCodes: [UInt32] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
    private static let mKeyCode: UInt32 = 46

    func configure(
        enabled: Bool,
        profiles: [Profile],
        onTrigger: @escaping (Action) -> Void
    ) {
        unregisterAll()
        self.onTrigger = onTrigger
        guard enabled else { return }
        installHandlerIfNeeded()

        var nextID: UInt32 = 1
        // ⌃⌥⌘M to toggle manager window
        register(
            id: nextID,
            keyCode: Self.mKeyCode,
            modifiers: UInt32(controlKey | optionKey | cmdKey),
            action: .toggleManager
        )
        nextID += 1

        // ⌃⌥1 .. ⌃⌥9 for active profiles in order
        for slot in 0..<Self.digitKeyCodes.count {
            register(
                id: nextID,
                keyCode: Self.digitKeyCodes[slot],
                modifiers: UInt32(controlKey | optionKey),
                action: .openSlot(slot)
            )
            nextID += 1
        }

        // Custom per-profile shortcuts
        for profile in profiles where !profile.archived {
            if let shortcut = profile.shortcut {
                register(
                    id: nextID,
                    keyCode: shortcut.keyCode,
                    modifiers: shortcut.modifiers,
                    action: .openProfile(profile.id)
                )
                nextID += 1
            }
        }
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

    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: Action) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
            actionsByID[id] = action
        }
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
