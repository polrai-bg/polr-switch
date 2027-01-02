import Foundation
import AppKit
import Darwin

@main
struct Tests {
    static func check(_ condition: Bool, line: UInt = #line) { precondition(condition, "Check failed at line \(line)") }
    static func rejects(_ action: () throws -> Void) {
        do { try action(); fatalError("Expected rejection") } catch { }
    }

    @MainActor
    static func main() async throws {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--expect-busy" {
            do {
                let lease = try FileLease(at: URL(fileURLWithPath: CommandLine.arguments[2]))
                lease.release()
                exit(1)
            } catch {
                guard error.localizedDescription.contains("operation is in progress") else { exit(2) }
                exit(0)
            }
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("claude-profiles-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let store = ProfileStore(root: root)
        try store.seed()
        let seeded = try store.load()
        check(seeded.count == 2)
        check(seeded[1].name == "Work")
        check(seeded[0].isMain)
        rejects { _ = try store.prepare(seeded[0].id) }
        rejects { try store.setArchived(seeded[0].id, true) }
        try store.seed()
        check(try store.load().map(\.id) == seeded.map(\.id))
        let id = try store.save(name: "  Work / café $(literal)  ", color: .blue)
        let path = try store.prepare(id)
        check(path.path.contains(id.uuidString))
        check(!path.path.contains("café"))
        check(try store.profile(id).name == "Work / café $(literal)")
        _ = try store.save(id: id, name: "Renamed", color: .green)
        check(store.dataURL(id) == path)
        rejects { _ = try store.save(name: "renamed", color: .orange) }
        rejects { _ = try store.save(name: " ", color: .blue) }
        rejects { _ = try store.save(name: "a\nb", color: .blue) }
        rejects { _ = try JSONDecoder().decode(ProfileColor.self, from: Data("\"Unknown\"".utf8)) }
        try store.setArchived(id, true)
        rejects { _ = try store.prepare(id) }
        check(fm.fileExists(atPath: path.path))
        try store.setArchived(id, false)
        check(try store.profile(id).name == "Renamed")

        let app = URL(fileURLWithPath: "/Applications/Claude.app")
        let mainSpec = LaunchSpec(app: app, data: nil)
        check(mainSpec.arguments.isEmpty)
        check(mainSpec.matches([mainSpec.executable.path]))
        check(!mainSpec.matches([mainSpec.executable.path, "--user-data-dir=/other"]))
        check(!mainSpec.matches([mainSpec.executable.path, "--user-data-dir", "/other"]))
        let spec = LaunchSpec(app: app, data: URL(fileURLWithPath: "/private/tmp/profile with spaces"))
        check(spec.arguments.count == 1)
        check(spec.matches([spec.executable.path] + spec.arguments))
        check(!spec.matches([spec.executable.path]))
        check(!spec.matches([spec.executable.path, spec.arguments[0] + "2"]))
        check(!spec.matches(["/bin/echo"] + spec.arguments))
        check(!spec.matches([spec.executable.path] + spec.arguments + spec.arguments))
        check(!spec.matches([spec.executable.path] + spec.arguments + ["--type=renderer"]))
        check(LaunchSpec.isHelperProcess([spec.executable.path, "--type=renderer"]))
        check(!LaunchSpec.isHelperProcess([spec.executable.path] + spec.arguments))
        check(spec.isDriftedProcess([spec.executable.path]))
        check(spec.isDriftedProcess([spec.executable.path, "--user-data-dir=/other"]))
        check(!spec.isDriftedProcess([spec.executable.path] + spec.arguments))
        check(!spec.isDriftedProcess([spec.executable.path, "--type=renderer"]))
        check(!spec.isDriftedProcess(["/bin/echo"]))
        check(!mainSpec.isDriftedProcess([mainSpec.executable.path]))
        check(!mainSpec.isDriftedProcess([mainSpec.executable.path, "--user-data-dir=/other"]))
        let args = [spec.executable.path, spec.arguments[0], "", "--test"]
        var count = Int32(args.count)
        var buffer = withUnsafeBytes(of: &count) { Array($0) }
        buffer += Array(spec.executable.path.utf8) + [0, 0, 0]
        for arg in args { buffer += Array(arg.utf8) + [0] }
        buffer += Array("SECRET_ENV=not-an-argument".utf8) + [0]
        check(try ProcessArguments.decode(buffer) == args)
        rejects { _ = try ProcessArguments.decode([0, 1]) }
        rejects { _ = try ProcessArguments.decode(Array(buffer.prefix(9))) }

        let fixtureApp = root.appendingPathComponent("Fixture.app")
        let fixtureExecutable = fixtureApp.appendingPathComponent("Contents/MacOS/Claude")
        try fm.createDirectory(at: fixtureExecutable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: fixtureExecutable)
        let fixtureAlias = root.appendingPathComponent("Alias.app")
        try fm.createSymbolicLink(at: fixtureAlias, withDestinationURL: fixtureApp)
        let fixtureSpec = LaunchSpec(app: fixtureApp, data: nil)
        check(fixtureSpec.matches([fixtureAlias.appendingPathComponent("Contents/MacOS/Claude").path]))
        check(!fixtureSpec.matches([fixtureAlias.appendingPathComponent("Contents/MacOS/Other").path]))
        let protectedParent = root.appendingPathComponent("protected-copy", isDirectory: true)
        let protectedApp = protectedParent.appendingPathComponent("Claude.app", isDirectory: true)
        try fm.createDirectory(at: protectedApp, withIntermediateDirectories: true)
        try ClaudeLauncher.setCopyImmutable(protectedApp, immutable: true)
        var protectedInfo = stat()
        check(lstat(protectedParent.path, &protectedInfo) == 0)
        check(protectedInfo.st_flags & UInt32(UF_IMMUTABLE) != 0)
        rejects { try Data("nope".utf8).write(to: protectedParent.appendingPathComponent("ShipIt.app")) }
        rejects { try store.privateDirectory(protectedParent) }
        try ClaudeLauncher.setCopyImmutable(protectedApp, immutable: false)
        check(lstat(protectedParent.path, &protectedInfo) == 0)
        check(protectedInfo.st_flags & UInt32(UF_IMMUTABLE) == 0)
        try store.privateDirectory(protectedParent)
        try Data("ok".utf8).write(to: protectedParent.appendingPathComponent("allowed"))

        let original = try Data(contentsOf: store.registryURL)
        check(try Data(contentsOf: store.backupURL) == original)
        check(try fm.attributesOfItem(atPath: store.backupURL.path)[.posixPermissions] as? Int == 0o600)
        try fm.removeItem(at: store.backupURL)
        try store.seed()
        check(try Data(contentsOf: store.backupURL) == original)
        try Data("broken".utf8).write(to: store.registryURL)
        rejects { _ = try store.save(name: "Will not overwrite", color: .blue) }
        rejects { try store.seed() }
        check(try Data(contentsOf: store.registryURL) == Data("broken".utf8))
        check(try Data(contentsOf: store.backupURL) == original)
        print("PASS: registry backup tracks saves and survives a corrupt registry")
        try original.write(to: store.registryURL)
        let fd = Darwin.open(root.appendingPathComponent("registry.lock").path, O_RDWR)
        check(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
        rejects { _ = try store.load() }
        flock(fd, LOCK_UN)
        Darwin.close(fd)
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: path)
        rejects { try store.privateDirectory(alias) }
        let danglingAlias = root.appendingPathComponent("dangling-alias")
        try fm.createSymbolicLink(at: danglingAlias, withDestinationURL: root.appendingPathComponent("missing-target"))
        rejects { try store.privateDirectory(danglingAlias) }
        rejects { try store.privateDirectory(danglingAlias.appendingPathComponent("nested")) }
        rejects { try ProfileStore(root: alias).seed() }
        let tmpRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent("claude-profiles-tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpRoot) }
        let tmpStore = ProfileStore(root: tmpRoot)
        try tmpStore.seed()
        check(try tmpStore.load().count == 2)
        check(try store.load().count == 3)
        var legacy = Registry(profiles: try store.load())
        legacy.version = 1
        legacy.profiles[0].usesDefaultProfile = nil
        legacy.profiles[1].archived = true
        let savedIDs = legacy.profiles.map(\.id)
        try JSONEncoder().encode(legacy).write(to: store.registryURL)
        try store.seed()
        let migrated = try store.load()
        check(migrated.map(\.id) == savedIDs)
        check(migrated[0].isMain && migrated[1].archived && migrated[2].name == "Renamed")
        let lease = try store.operationLease(id)
        rejects { _ = try ProfileStore(root: root).operationLease(id) }
        rejects { try ClaudeLauncher.setArchived(id, true, store: store) }
        do {
            _ = try await ClaudeLauncher.open(id, store: store)
            fatalError("Concurrent open should be refused before touching Claude")
        } catch { check(error.localizedDescription.contains("operation is in progress")) }
        do {
            try await ClaudeLauncher.quit(id, store: store)
            fatalError("Concurrent quit should be refused before touching Claude")
        } catch { check(error.localizedDescription.contains("operation is in progress")) }
        let independent = try store.operationLease(seeded[0].id)
        independent.release()
        try await runLocalTool(CommandLine.arguments[0], ["--expect-busy", root.appendingPathComponent("operation-\(id.uuidString).lock").path])
        lease.release()
        try store.operationLease(id).release()
        check(try store.profile(id).archived == false)
        try await ClaudeLauncher.quit(id, store: store)
        check(try store.profile(id).archived == false)
        try store.setArchived(id, true)
        do {
            try await ClaudeLauncher.quit(id, store: store)
            fatalError("Quit should refuse an archived profile")
        } catch { check(error.localizedDescription.contains("archived")) }
        try store.setArchived(id, false)

        let plistURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Info.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), options: [], format: nil) as! [String: Any]
        let metadata = try AppMetadata(info: plist)
        let iconProfile = try store.profile(id)
        let iconApp = ClaudeLauncher.spec(iconProfile, store: store).app
        try fm.createDirectory(at: iconApp, withIntermediateDirectories: true)
        let iconTarget = root.appendingPathComponent("protected-icon")
        try Data("untouched".utf8).write(to: iconTarget)
        try fm.createSymbolicLink(at: iconApp.appendingPathComponent("Icon\r"), withDestinationURL: iconTarget)
        rejects { try ProfileArtwork.apply(to: iconProfile, store: store) }
        check(try Data(contentsOf: iconTarget) == Data("untouched".utf8))
        print("PASS: custom Dock icons reject symlinked icon metadata")

        let renamedProfile = try store.profile(id)
        let launcher = metadata.launcherInfo(renamedProfile)
        for key in ["CFBundleName", "CFBundleExecutable", "CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"] {
            check(launcher[key] as? String == plist[key] as? String)
        }
        check(launcher["CFBundleIdentifier"] as? String != plist["CFBundleIdentifier"] as? String)
        check(launcher["ProfileID"] as? String == id.uuidString)
        check(launcher["CFBundleDisplayName"] as? String == "\(metadata.name) Renamed")
        rejects { _ = try AppMetadata(info: [:]) }
        let exportedURL = root.appendingPathComponent("POLR Switch Renamed.app")
        let binaryURL = URL(fileURLWithPath: CommandLine.arguments[0])
        try await LauncherBundle.export(renamedProfile, to: exportedURL, executableURL: binaryURL, info: plist)
        check(LauncherBundle.canReplace(at: exportedURL))
        var updatedProfile = renamedProfile
        updatedProfile.name = "Renamed Again"
        try await LauncherBundle.export(updatedProfile, to: exportedURL, executableURL: binaryURL, info: plist)
        let exportedPlist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: exportedURL.appendingPathComponent("Contents/Info.plist")),
            options: [], format: nil) as! [String: Any]
        check(exportedPlist["CFBundleDisplayName"] as? String == "\(metadata.name) Renamed Again")
        check(!LauncherBundle.canReplace(at: fixtureApp))
        check(!LauncherBundle.canReplace(at: fixtureAlias))
        do {
            try await LauncherBundle.export(updatedProfile, to: fixtureApp, executableURL: binaryURL, info: plist)
            fatalError("Non-launcher bundle should not be overwritten")
        } catch { check(error.localizedDescription.contains("never overwritten")) }
        try await runLocalTool("/usr/bin/true", [])
        do {
            try await runLocalTool("/usr/bin/false", [])
            fatalError("Failed subprocess should be reported")
        } catch { check(error.localizedDescription.contains("exit 1")) }

        // Launchers delegate to the installed manager
        check(!LauncherBundle.isOutdated(exportedURL, for: updatedProfile))
        var oldInfo = plist
        oldInfo["POLRLauncherProtocol"] = nil
        try await LauncherBundle.export(updatedProfile, to: exportedURL, executableURL: binaryURL, info: oldInfo)
        check(LauncherBundle.isOutdated(exportedURL, for: updatedProfile))
        check(!LauncherBundle.isOutdated(exportedURL, for: seeded[1]))
        check(!LauncherBundle.isOutdated(fixtureApp, for: updatedProfile))
        func fakeManager(_ name: String, _ info: [String: Any]) throws -> URL {
            let url = root.appendingPathComponent("\(name).app")
            try fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let oldManager = try fakeManager("OldManager", oldInfo)
        let newManager = try fakeManager("NewManager", plist)
        let launcherID = launcher["CFBundleIdentifier"] as! String
        check(LauncherBundle.manager(for: launcherID, in: [fixtureApp, exportedURL, oldManager, newManager]) == newManager)
        check(LauncherBundle.manager(for: launcherID, in: [oldManager]) == nil)
        let opener = root.appendingPathComponent("opener")
        func writeOpener(_ body: String) throws {
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: opener)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
        }
        try writeOpener("[ \"$1\" = --open-profile ] && [ \"$2\" = \(id.uuidString) ]")
        try await LauncherBundle.runOpener(opener, id)
        try writeOpener("echo noise >&2; echo Quit Claude first.; exit 1")
        do {
            try await LauncherBundle.runOpener(opener, id)
            fatalError("Opener failure should be reported")
        } catch { check(error.localizedDescription == "Quit Claude first.") }
        print("PASS: launchers delegate to a capable manager, report its errors, and outdated launchers are detected")

        // Profile copy refresh, using a signed fixture in place of Claude
        let refreshID = try store.save(name: "Refresh", color: .blue)
        let copy = ClaudeLauncher.spec(try store.profile(refreshID), store: store).app
        let copyParent = copy.deletingLastPathComponent()
        defer {
            for profile in (try? store.load()) ?? [] where !profile.isMain {
                try? ClaudeLauncher.setCopyImmutable(ClaudeLauncher.spec(profile, store: store).app, immutable: false)
            }
        }
        func parentInfo() -> stat {
            var info = stat()
            check(lstat(copyParent.path, &info) == 0)
            return info
        }
        func isLocked() -> Bool { parentInfo().st_flags & UInt32(UF_IMMUTABLE) != 0 }
        let sourceApp = root.appendingPathComponent("Source/Claude.app")
        func installSource(_ version: String) async throws {
            try? fm.removeItem(at: sourceApp)
            let macos = sourceApp.appendingPathComponent("Contents/MacOS")
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.copyItem(at: binaryURL, to: macos.appendingPathComponent("Claude"))
            try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": "com.anthropic.claudefordesktop", "CFBundleExecutable": "Claude",
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version
            ], format: .xml, options: 0).write(to: sourceApp.appendingPathComponent("Contents/Info.plist"))
            try await runLocalTool("/usr/bin/codesign", ["--force", "--sign", "-", sourceApp.path])
        }
        try await installSource("1.0")
        try await ClaudeLauncher.prepareCopy(copy, from: sourceApp, store: store)
        check(ClaudeLauncher.version(of: copy) == "1.0")
        check(isLocked())

        // A manager poll must not lock the folder while another process refreshes it.
        let refreshLease = try store.operationLease(refreshID)
        try ClaudeLauncher.setCopyImmutable(copy, immutable: false)
        ClaudeLauncher.protectCopies(store)
        check(!isLocked())
        let orphan = copyParent.appendingPathComponent("staging-orphan.app")
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        refreshLease.release()
        ClaudeLauncher.protectCopies(store)
        check(isLocked())
        try store.operationLease(refreshID).release()
        let lockedAt = parentInfo().st_ctimespec
        ClaudeLauncher.protectCopies(store)
        check(parentInfo().st_ctimespec.tv_sec == lockedAt.tv_sec && parentInfo().st_ctimespec.tv_nsec == lockedAt.tv_nsec)

        // An update installed while this process runs must be noticed, and leftovers removed.
        try await installSource("2.0")
        try await ClaudeLauncher.prepareCopy(copy, from: sourceApp, store: store)
        check(ClaudeLauncher.version(of: copy) == "2.0")
        check(isLocked())
        check(try fm.contentsOfDirectory(atPath: copyParent.path) == ["Claude.app"])
        let inode = try fm.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? Int
        try await ClaudeLauncher.prepareCopy(copy, from: sourceApp, store: store)
        check(try fm.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? Int == inode)
        print("PASS: profile copies refresh after live updates, respect the lifecycle lease, and clear stale staging")

        // Icon customization tests
        check(try checkedIconText(nil) == nil)
        check(try checkedIconText("") == "")
        check(try checkedIconText("   ") == "")
        check(try checkedIconText("A") == "A")
        check(try checkedIconText("  POLR99  ") == "POLR99")
        rejects { _ = try checkedIconText("1234567") }
        rejects { _ = try checkedIconText("a\nb") }

        let legacyID = UUID()
        let legacyJSON = """
        {"version":2,"profiles":[{"id":"\(legacyID.uuidString)","name":"Alpha","color":"Blue","archived":false}]}
        """
        let decodedLegacy = try JSONDecoder().decode(Registry.self, from: Data(legacyJSON.utf8))
        check(decodedLegacy.profiles.count == 1)
        check(decodedLegacy.profiles[0].iconText == nil)
        check(decodedLegacy.profiles[0].iconTextPosition == nil)
        check(decodedLegacy.profiles[0].iconImageToken == nil)
        check(decodedLegacy.profiles[0].resolvedIconText == "A")
        check(decodedLegacy.profiles[0].resolvedIconPosition == .center)

        func solidPNG(width: Int, height: Int, color: NSColor) -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let ctx = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .png, properties: [:])!
        }

        let wideImageURL = root.appendingPathComponent("wide-logo.png")
        try solidPNG(width: 2400, height: 1200, color: .systemRed).write(to: wideImageURL)
        let normalizedData = try ProfileArtwork.normalizedBackgroundPNG(from: wideImageURL)
        let normalizedRep = NSBitmapImageRep(data: normalizedData)!
        check(normalizedRep.pixelsWide == 1024 && normalizedRep.pixelsHigh == 1024)

        let customID = try store.save(
            name: "Custom Icon",
            color: .blue,
            icon: ProfileIconUpdate(text: "POLR99", position: .topRight, image: .set(normalizedData))
        )
        let customProfile = try store.profile(customID)
        check(customProfile.iconText == "POLR99")
        check(customProfile.iconTextPosition == .topRight)
        check(customProfile.resolvedIconText == "POLR99")
        check(customProfile.resolvedIconPosition == .topRight)
        check(customProfile.iconImageToken != nil)
        check(store.loadIconImageData(customID) == normalizedData)

        let savedToken = customProfile.iconImageToken
        _ = try store.save(id: customID, name: "Custom Icon Updated", color: .purple)
        let preserved = try store.profile(customID)
        check(preserved.iconText == "POLR99")
        check(preserved.iconTextPosition == .topRight)
        check(preserved.iconImageToken == savedToken)

        _ = try store.save(
            id: customID,
            name: "Custom Icon Updated",
            color: .purple,
            icon: ProfileIconUpdate(text: "", position: .center, image: .remove)
        )
        let cleared = try store.profile(customID)
        check(cleared.iconText == "")
        check(cleared.resolvedIconText == "")
        check(cleared.iconTextPosition == nil)
        check(cleared.iconImageToken == nil)
        check(!fm.fileExists(atPath: store.iconImageURL(customID).path))
        check(store.loadIconImageData(customID) == nil)

        try fm.createSymbolicLink(at: store.iconImageURL(customID), withDestinationURL: iconTarget)
        rejects {
            _ = try store.save(
                id: customID,
                name: "Custom Icon Updated",
                color: .purple,
                icon: ProfileIconUpdate(text: nil, position: .center, image: .set(normalizedData))
            )
        }
        rejects {
            _ = try store.save(
                id: customID,
                name: "Custom Icon Updated",
                color: .purple,
                icon: ProfileIconUpdate(text: nil, position: .center, image: .remove)
            )
        }
        check(store.loadIconImageData(customID) == nil)
        check(try Data(contentsOf: iconTarget) == Data("untouched".utf8))
        try fm.removeItem(at: store.iconImageURL(customID))

        func whitePixelCounts(in pngData: Data) -> (upper: Int, lower: Int) {
            let rep = NSBitmapImageRep(data: pngData)!
            var upper = 0
            var lower = 0
            let midY = rep.pixelsHigh / 2
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if c.alphaComponent > 0.85 && c.redComponent > 0.85 && c.greenComponent > 0.85 && c.blueComponent > 0.85 {
                        if y < midY { upper += 1 } else { lower += 1 }
                    }
                }
            }
            return (upper, lower)
        }

        let topPNG = ProfileArtwork.png(text: "TOP", position: .top, color: .blue, size: 256)!
        let topCounts = whitePixelCounts(in: topPNG)
        check(topCounts.upper > 0 && topCounts.lower == 0)

        let bottomPNG = ProfileArtwork.png(text: "BOT", position: .bottom, color: .blue, size: 256)!
        let bottomCounts = whitePixelCounts(in: bottomPNG)
        check(bottomCounts.lower > 0 && bottomCounts.upper == 0)

        let emptyPNG = ProfileArtwork.png(text: "", position: .center, color: .blue, size: 256)!
        let emptyCounts = whitePixelCounts(in: emptyPNG)
        check(emptyCounts.upper == 0 && emptyCounts.lower == 0)

        func darkPixelCounts(in pngData: Data) -> (upper: Int, lower: Int) {
            let rep = NSBitmapImageRep(data: pngData)!
            var upper = 0
            var lower = 0
            let midY = rep.pixelsHigh / 2
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if c.alphaComponent > 0.85 && c.redComponent < 0.25 && c.greenComponent < 0.25 && c.blueComponent < 0.30 {
                        if y < midY { upper += 1 } else { lower += 1 }
                    }
                }
            }
            return (upper, lower)
        }

        let wideTextPNG = ProfileArtwork.png(text: "WWWWWW", position: .bottomRight, color: .orange, size: 256)!
        let wideCounts = darkPixelCounts(in: wideTextPNG)
        check(wideCounts.lower > 0 && wideCounts.upper == 0)

        let redBG = NSImage(data: solidPNG(width: 256, height: 256, color: .systemRed))!
        let bgPNG = ProfileArtwork.png(text: "", position: .center, color: .blue, backgroundImage: redBG, size: 256)!
        let bgRep = NSBitmapImageRep(data: bgPNG)!
        let centerColor = bgRep.colorAt(x: 128, y: 128)!.usingColorSpace(.deviceRGB)!
        check(centerColor.redComponent > 0.7 && centerColor.blueComponent < 0.3)

        let exportCustomID = try store.save(
            name: "Launcher Custom",
            color: .green,
            icon: ProfileIconUpdate(text: "POLR", position: .bottomLeft, image: .set(normalizedData))
        )
        let exportCustomProfile = try store.profile(exportCustomID)
        let customLauncherURL = root.appendingPathComponent("POLR Switch Launcher Custom.app")
        try await LauncherBundle.export(exportCustomProfile, to: customLauncherURL, store: store, executableURL: binaryURL, info: plist)
        let icnsURL = customLauncherURL.appendingPathComponent("Contents/Resources/Profile.icns")
        check(fm.fileExists(atPath: icnsURL.path))
        let icnsAttrs = try fm.attributesOfItem(atPath: icnsURL.path)
        check(((icnsAttrs[.size] as? NSNumber)?.intValue ?? 0) > 0)

        // 1. AppCopy plain macOS vocabulary & formatting checks
        check(AppCopy.runningCountChip(online: 0, total: 3) == "0 / 3 running")
        check(AppCopy.runningCountChip(online: 2, total: 3) == "2 / 3 running")
        check(AppCopy.primaryActionLabel(running: false, opening: false) == "Open Claude")
        check(AppCopy.primaryActionLabel(running: true, opening: false) == "Focus Claude")
        check(AppCopy.primaryActionLabel(running: false, opening: true) == "Opening...")
        check(AppCopy.menuBarOpenLabel(name: "Work", running: false, opening: true) == "Opening Work...")
        check(AppCopy.statusChip(for: .online) == "Running")
        check(AppCopy.statusChip(for: .offline) == "Closed")
        check(AppCopy.statusChip(for: .opening) == "Opening")
        check(AppCopy.statusChip(for: .exporting) == "Exporting")
        let bannedJargon = ["nebula bridge", "warp core", "new core", "cores online", "launch core", "focus bridge", "data vault", "core roster"]
        for copy in AppCopy.allStrings {
            let lowered = copy.lowercased()
            for term in bannedJargon {
                check(!lowered.contains(term))
            }
            check(!copy.contains("\u{25CF}") && !copy.contains("\u{25CB}"))
        }

        // 2. Legacy decoding, launcher path tracking, Main icon lock, and LauncherBundle.refreshAll
        check(decodedLegacy.profiles[0].launcherPaths == nil)
        check(decodedLegacy.profiles[0].openAtStartup == nil)
        check(decodedLegacy.profiles[0].shouldOpenAtStartup == false)
        check(decodedLegacy.profiles[0].shortcut == nil)

        let mainProfileID = try store.load().first(where: \.isMain)!.id
        _ = try store.save(
            id: mainProfileID,
            name: "Personal",
            color: .blue,
            icon: ProfileIconUpdate(text: "IGN", position: .topLeft, image: .set(normalizedData))
        )
        let savedMain = try store.profile(mainProfileID)
        check(savedMain.iconText == nil)
        check(savedMain.iconImageToken == nil)

        try store.recordLauncherPath(customLauncherURL.path, for: exportCustomID)
        try store.recordLauncherPath(customLauncherURL.path, for: exportCustomID)
        let missingLauncherPath = root.appendingPathComponent("Missing Launcher.app").path
        try store.recordLauncherPath(missingLauncherPath, for: exportCustomID)
        try store.recordLauncherPath(fixtureApp.path, for: exportCustomID)
        let tracked = try store.profile(exportCustomID)
        check(tracked.trackedLauncherPaths.count == 3)
        check(LauncherBundle.canReplace(at: customLauncherURL, forProfileID: exportCustomID))
        check(!LauncherBundle.canReplace(at: customLauncherURL, forProfileID: mainProfileID))

        _ = try store.save(id: exportCustomID, name: "Launcher Refreshed", color: .purple)
        let refreshedProfile = try store.profile(exportCustomID)
        let refreshReport = await LauncherBundle.refreshAll(for: refreshedProfile, store: store, executableURL: binaryURL, info: plist)
        check(refreshReport.refreshed.count == 1)
        check(refreshReport.missing == [missingLauncherPath])
        check(refreshReport.failed.count == 1)
        let refreshedPlist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: customLauncherURL.appendingPathComponent("Contents/Info.plist")),
            options: [], format: nil) as! [String: Any]
        check(refreshedPlist["CFBundleDisplayName"] as? String == "\(metadata.name) Launcher Refreshed")
        check(refreshedPlist["CFBundleURLTypes"] == nil)

        // 3. Rotating 10x registry backups & restoreLatestBackup
        let backupStoreRoot = root.appendingPathComponent("backup-test", isDirectory: true)
        let backupStore = ProfileStore(root: backupStoreRoot)
        try backupStore.seed()
        for i in 1...13 {
            _ = try backupStore.save(name: "BackupProfile \(i)", color: .blue)
        }
        check(backupStore.backupFiles().count == 10)
        check(backupStore.hasValidBackup())
        try Data("{corrupt json".utf8).write(to: backupStore.registryURL)
        do {
            _ = try backupStore.load()
            fatalError("Corrupt registry must fail to load")
        } catch let err as ProfileError {
            check(err.isCorruptRegistry)
        }
        let restoredProfiles = try backupStore.restoreLatestBackup()
        check(restoredProfiles.count >= 2)
        check(try backupStore.load().count == restoredProfiles.count)

        // 4. openAtStartup persistence & archived exclusion + LoginItemManager mock seam
        _ = try store.save(id: exportCustomID, name: "Launcher Refreshed", color: .purple, openAtStartup: true)
        check(try store.profile(exportCustomID).shouldOpenAtStartup == true)
        _ = try store.save(id: exportCustomID, name: "Launcher Refreshed", color: .purple)
        check(try store.profile(exportCustomID).shouldOpenAtStartup == true)
        _ = try store.save(id: exportCustomID, name: "Launcher Refreshed", color: .purple, openAtStartup: false)
        check(try store.profile(exportCustomID).openAtStartup == nil)

        final class MockLoginService: LoginItemService {
            var status: LoginItemStatus = .notRegistered
            var openedSettings = false
            func register() throws { status = .enabled }
            func unregister() throws { status = .notRegistered }
            func openSystemSettings() { openedSettings = true }
        }
        let mockLogin = MockLoginService()
        let loginManager = LoginItemManager(service: mockLogin)
        check(!loginManager.isEnabled)
        check(try loginManager.setEnabled(true) == .enabled)
        check(loginManager.isEnabled)
        check(try loginManager.setEnabled(false) == .notRegistered)
        loginManager.openSystemSettings()
        check(mockLogin.openedSettings)

        // 5. MCP server copy (merge, replace, backup, malformed JSON, symlink, busy lease)
        let mcpMainDir = root.appendingPathComponent("mock-main-claude", isDirectory: true)
        try fm.createDirectory(at: mcpMainDir, withIntermediateDirectories: true)
        let mainProfile = try store.profile(mainProfileID)
        let targetProfile = try store.profile(exportCustomID)
        let mainMCPURL = store.mcpConfigURL(for: mainProfile, mainConfigRoot: mcpMainDir)
        let mainMCPContent = """
        {"mcpServers":{"github":{"command":"npx","args":["-y","server-github"]},"fs":{"command":"npx","args":["fs"]}}}
        """
        try Data(mainMCPContent.utf8).write(to: mainMCPURL)
        let firstCopy = try store.copyMCPServers(from: mainProfile, to: targetProfile, mode: .merge, mainConfigRoot: mcpMainDir)
        check(firstCopy.copiedCount == 2 && firstCopy.backupFilename == nil)

        let targetMCPURL = store.mcpConfigURL(for: targetProfile, mainConfigRoot: mcpMainDir)
        let preMergeContent = """
        {"theme":"dark","mcpServers":{"local":{"command":"node","args":["local.js"]}}}
        """
        try Data(preMergeContent.utf8).write(to: targetMCPURL)
        let mergeResult = try store.copyMCPServers(from: mainProfile, to: targetProfile, mode: .merge, mainConfigRoot: mcpMainDir)
        check(mergeResult.copiedCount == 2 && mergeResult.backupFilename != nil)
        let backupMCPURL = targetMCPURL.deletingLastPathComponent().appendingPathComponent(mergeResult.backupFilename!)
        check(try Data(contentsOf: backupMCPURL) == Data(preMergeContent.utf8))
        let mergedJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: targetMCPURL)) as! [String: Any]
        check(mergedJSON["theme"] as? String == "dark")
        let mergedServers = mergedJSON["mcpServers"] as! [String: Any]
        check(mergedServers["local"] != nil && mergedServers["github"] != nil && mergedServers["fs"] != nil)

        let replaceResult = try store.copyMCPServers(from: mainProfile, to: targetProfile, mode: .replace, mainConfigRoot: mcpMainDir)
        check(replaceResult.copiedCount == 2 && replaceResult.backupFilename != nil)
        let replacedJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: targetMCPURL)) as! [String: Any]
        check(replacedJSON["theme"] as? String == "dark")
        let replacedServers = replacedJSON["mcpServers"] as! [String: Any]
        check(replacedServers["local"] == nil && replacedServers["github"] != nil)

        try Data("not json".utf8).write(to: targetMCPURL)
        rejects { _ = try store.copyMCPServers(from: mainProfile, to: targetProfile, mode: .merge, mainConfigRoot: mcpMainDir) }
        check(try Data(contentsOf: targetMCPURL) == Data("not json".utf8))

        let busyMCPLease = try store.operationLease(targetProfile.id)
        rejects { _ = try store.copyMCPServers(from: mainProfile, to: targetProfile, mode: .merge, mainConfigRoot: mcpMainDir) }
        busyMCPLease.release()

        // 6. URL scheme parser, OAuth relay router, and token redaction
        check(try SwitchURLCommand.parse(URL(string: "polr-switch://open?profile=Work")!) == .open(profile: "Work"))
        check(try SwitchURLCommand.parse(URL(string: "polr-switch://quit?profile=Work")!) == .quit(profile: "Work"))
        check(try SwitchURLCommand.parse(URL(string: "polr-switch://show")!) == .show)
        rejects { _ = try SwitchURLCommand.parse(URL(string: "polr-switch://open")!) }
        rejects { _ = try SwitchURLCommand.parse(URL(string: "https://example.com")!) }
        check(ClaudeRelayRouter.isSupportedCallbackURL(URL(string: "claude://oauth?code=secret123")!))
        check(!ClaudeRelayRouter.isSupportedCallbackURL(URL(string: "https://claude.ai")!))
        let redacted = ClaudeRelayRouter.redactedURLDescription(URL(string: "claude://auth/callback?code=SUPERSECRET&state=xyz#frag")!)
        check(!redacted.contains("SUPERSECRET") && !redacted.contains("xyz") && !redacted.contains("frag"))
        check(ClaudeRelayRouter.decide(armedProfileID: exportCustomID, runningProfileIDs: [mainProfileID, exportCustomID]) == .forward(exportCustomID))
        check(ClaudeRelayRouter.decide(armedProfileID: nil, runningProfileIDs: [mainProfileID]) == .forward(mainProfileID))
        check(ClaudeRelayRouter.decide(armedProfileID: nil, runningProfileIDs: [mainProfileID, exportCustomID]) == .choose([mainProfileID, exportCustomID]))
        check(ClaudeRelayRouter.decide(armedProfileID: nil, runningProfileIDs: []) == .noRunningProfiles)

        // 7. runLocalTool stderr capture
        do {
            try await runLocalTool("/bin/sh", ["-c", "echo 'specific tool failure' >&2; exit 7"])
            fatalError("Expected failure")
        } catch {
            check(error.localizedDescription.contains("exit 7"))
            check(error.localizedDescription.contains("specific tool failure"))
        }

        // 8. Numeric version comparison, custom Claude validation, and protectCopies without registry.lock
        check(compareVersions("1.9.0", "1.10.0") == .orderedAscending)
        check(compareVersions("1.10.0", "1.9.0") == .orderedDescending)
        check(compareVersions("2.0", "2.0.0") == .orderedSame)
        check(ClaudeLauncher.isCloneStale(cloneVersion: "1.9.0", installedVersion: "1.10.0"))
        check(!ClaudeLauncher.isCloneStale(cloneVersion: "1.10.0", installedVersion: "1.10.0"))
        rejects { try ClaudeLauncher.validateClaudeApp(at: fixtureAlias) }
        rejects { try ClaudeLauncher.validateClaudeApp(at: fixtureApp) }

        // protectCopies(profiles:store:) must NOT acquire registry.lock
        let lockFD = Darwin.open(root.appendingPathComponent("registry.lock").path, O_RDWR)
        check(lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        ClaudeLauncher.protectCopies(profiles: [refreshedProfile], store: store)
        flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        // 9. O(N + M) ProcessSnapshotMatcher linear scaling test
        var synthProfiles: [Profile] = []
        for i in 0..<20 {
            synthProfiles.append(Profile(id: UUID(), name: "Synth \(i)", color: .blue, usesDefaultProfile: i == 0 ? true : nil))
        }
        var synthProcesses: [ProcessObservation] = []
        for i in 0..<20 {
            let p = synthProfiles[i]
            let s = ClaudeLauncher.spec(p, store: store)
            synthProcesses.append(ProcessObservation(pid: pid_t(1000 + i), executablePath: s.executable.path))
            synthProcesses.append(ProcessObservation(pid: pid_t(2000 + i), executablePath: "/Applications/Unrelated\(i).app/Contents/MacOS/App"))
        }
        var resolveCount = 0
        var argReadCount = 0
        let snapResult = ProcessSnapshotMatcher.match(
            profiles: synthProfiles,
            specForProfile: { ClaudeLauncher.spec($0, store: store) },
            processes: synthProcesses,
            resolvePath: { path in
                resolveCount += 1
                return path
            },
            readArguments: { pid in
                argReadCount += 1
                let idx = Int(pid - 1000)
                let s = ClaudeLauncher.spec(synthProfiles[idx], store: store)
                if idx == 5 { return [s.executable.path] } // drifted non-main
                if idx == 6 { return [s.executable.path, "--type=renderer"] } // helper
                return [s.executable.path] + s.arguments
            },
            isLiveProcess: { _ in true }
        )
        check(resolveCount <= synthProfiles.count + synthProcesses.count)
        check(argReadCount == synthProfiles.count)
        check(snapResult.running.contains(synthProfiles[0].id))
        check(snapResult.drifted.contains(synthProfiles[5].id))
        check(!snapResult.running.contains(synthProfiles[6].id))

        // 10. Direct NSImage parity, cache hit/invalidation, and IconStamp needsApply
        ProfileArtwork.clearCaches()
        let directImg = ProfileArtwork.image(text: "OK", position: .center, color: .green, size: 128)!
        let pngData = ProfileArtwork.png(text: "OK", position: .center, color: .green, size: 128)!
        let directRep = NSBitmapImageRep(data: directImg.tiffRepresentation!)!
        let pngRep = NSBitmapImageRep(data: pngData)!
        check(directRep.pixelsWide == pngRep.pixelsWide && directRep.pixelsHigh == pngRep.pixelsHigh)
        let cached1 = ProfileArtwork.cachedBadgeImage(for: refreshedProfile, store: store, size: 80)
        let cached2 = ProfileArtwork.cachedBadgeImage(for: refreshedProfile, store: store, size: 80)
        check(cached1 != nil && cached1 === cached2)

        let stampApp = ClaudeLauncher.spec(refreshedProfile, store: store).app
        try fm.createDirectory(at: stampApp, withIntermediateDirectories: true)
        check(try ProfileArtwork.needsApply(for: refreshedProfile, store: store) == true)
        try ProfileArtwork.apply(to: refreshedProfile, store: store)
        check(try ProfileArtwork.needsApply(for: refreshedProfile, store: store) == false)
        var changedColorProfile = refreshedProfile
        changedColorProfile.color = .orange
        check(try ProfileArtwork.needsApply(for: changedColorProfile, store: store) == true)

        // 11. AppUpdater SHA-256 verification helpers
        let sampleHash = AppUpdater.sha256Hex(of: Data("polr-switch".utf8))
        check(sampleHash.count == 64)
        check(AppUpdater.parseExpectedSHA256(from: "\(sampleHash)  POLR-Switch-0.2.2-macOS-arm64.zip\n") == sampleHash)
        check(AppUpdater.parseExpectedSHA256(from: "not-a-hash") == nil)

        // 12. NebulaPalette WCAG 2.1 AA contrast across all 4 modes + ProfileArtwork badges
        for isDark in [false, true] {
            for isHC in [false, true] {
                let p = NebulaPalette(isDark: isDark, isHighContrast: isHC, reduceTransparency: false)
                check(p.star.contrastRatio(against: p.void) >= 4.5)
                check(p.star.contrastRatio(against: p.deck) >= 4.5)
                check(p.star.contrastRatio(against: p.card) >= 4.5)
                check(p.muted.contrastRatio(against: p.void) >= 4.5)
                check(p.muted.contrastRatio(against: p.deck) >= 4.5)
                check(p.muted.contrastRatio(against: p.card) >= 4.5)
                check(p.onRose.contrastRatio(against: p.accentFill) >= 4.5)
                check(p.accentText.contrastRatio(against: p.void) >= 4.5)
                check(p.accentText.contrastRatio(against: p.deck) >= 4.5)
                check(p.accentText.contrastRatio(against: p.card) >= 4.5)
                check(p.mintInk.contrastRatio(against: p.mint) >= 4.5)
                check(p.warning.contrastRatio(against: p.warningSurface) >= 4.5)
                check(p.danger.contrastRatio(against: p.dangerSurface) >= 4.5)
                check(p.info.contrastRatio(against: p.infoSurface) >= 4.5)
                check(p.line.contrastRatio(against: p.void) >= 3.0)
                check(p.line.contrastRatio(against: p.deck) >= 3.0)
                check(p.focusRing.contrastRatio(against: p.deck) >= 3.0)
                let opaque = NebulaPalette(isDark: isDark, isHighContrast: isHC, reduceTransparency: true)
                check(opaque.accentFillHover.opacity == 1.0)
                check(opaque.accentSubtleSurface.opacity == 1.0)
                check(opaque.dangerSurfaceHover.opacity == 1.0)
                check(opaque.disabledBorder.opacity == 1.0)
            }
        }
        for color in ProfileColor.allCases {
            let ref = NebulaPalette.badgeReferenceColors(for: color)
            check(ref.ink.contrastRatio(against: ref.fill) >= 4.5)
        }

        // 13. ProfileStore.reorder, setLauncherPathsBatch, customClaudeAppPath, and resolveProfile
        let reorderRoot = root.appendingPathComponent("reorder-test", isDirectory: true)
        let reorderStore = ProfileStore(root: reorderRoot)
        try reorderStore.seed()
        let alphaID = try reorderStore.save(name: "Alpha Team", color: .blue)
        let apexID = try reorderStore.save(name: "Apex Labs", color: .green)
        let betaID = try reorderStore.save(name: "Beta Ops", color: .orange)
        let initialOrder = try reorderStore.load().map(\.id)
        let reversedActive = Array(initialOrder.reversed())
        try reorderStore.reorder(reversedActive)
        check(try reorderStore.load().map(\.id) == reversedActive)
        // Slot resolution (1-based)
        check(try reorderStore.resolveProfile(query: "1").id == reversedActive[0])
        // Unique prefix resolution
        check(try reorderStore.resolveProfile(query: "bet").id == betaID)
        // Ambiguous prefix throws
        rejects { _ = try reorderStore.resolveProfile(query: "a") }
        // Archived profile excluded by default, found with includeArchived: true
        try reorderStore.setArchived(apexID, true)
        rejects { _ = try reorderStore.resolveProfile(query: "Apex Labs") }
        check(try reorderStore.resolveProfile(query: "Apex Labs", includeArchived: true).id == apexID)
        // Batched launcher path updates & custom Claude path
        try reorderStore.setLauncherPathsBatch([alphaID: ["/Applications/A.app"], betaID: ["/Applications/B.app"]])
        check(try reorderStore.profile(alphaID).trackedLauncherPaths == ["/Applications/A.app"])
        check(try reorderStore.profile(betaID).trackedLauncherPaths == ["/Applications/B.app"])
        try reorderStore.setCustomClaudeAppPath("/Applications/CustomClaude.app")
        check(reorderStore.customClaudeAppPath() == "/Applications/CustomClaude.app")
        try reorderStore.setCustomClaudeAppPath(nil)
        check(reorderStore.customClaudeAppPath() == nil)

        // 14. SwitchURLCommand path & query syntax
        check(try SwitchURLCommand.parse(URL(string: "polr-switch://open/Work")!) == .open(profile: "Work"))
        check(try SwitchURLCommand.parse(URL(string: "polr-switch://quit/Work")!) == .quit(profile: "Work"))

        // 15. DiagnosticsRedactor & PrioritizedBannerQueue
        let redactedDiag = DiagnosticsRedactor.redact("Error at /Users/alice/Library for Work Alpha", homePath: "/Users/alice", profileNames: ["Work Alpha"])
        check(!redactedDiag.contains("/Users/alice") && !redactedDiag.contains("Work Alpha"))
        check(redactedDiag.contains("~/Library") && redactedDiag.contains("<profile>"))
        let bannerItems = [
            BannerQueueItem(id: "inline", priority: .inlineNotice, dedupeKey: "k1"),
            BannerQueueItem(id: "startup", priority: .startupError, dedupeKey: "k2"),
            BannerQueueItem(id: "dup", priority: .appUpdate, dedupeKey: "k1"),
            BannerQueueItem(id: "stale", priority: .staleProfiles, dedupeKey: "k3")
        ]
        let bannerSel = PrioritizedBannerQueue.select(from: bannerItems, maxVisible: 2, expanded: false)
        check(bannerSel.visible.map(\.id) == ["startup", "stale"])
        check(bannerSel.hiddenCount == 1)

        // 16. Selective MCP copy, mcpInventory, Desktop Extensions copy & traversal rejection
        let extSrcID = try reorderStore.save(name: "ExtSrc", color: .blue)
        let extDstID = try reorderStore.save(name: "ExtDst", color: .purple)
        let extSrc = try reorderStore.profile(extSrcID)
        let extDst = try reorderStore.profile(extDstID)
        _ = try reorderStore.prepare(extSrcID)
        _ = try reorderStore.prepare(extDstID)
        let srcCfgURL = reorderStore.mcpConfigURL(for: extSrc)
        let srcCfgJSON = """
        {"mcpServers":{"s1":{"command":"npx","env":{"API_KEY":"secret"}},"s2":{"url":"https://example.com"}}}
        """
        try Data(srcCfgJSON.utf8).write(to: srcCfgURL)
        let extDir = reorderStore.dataURL(extSrcID).appendingPathComponent("Claude Extensions/ext.demo", isDirectory: true)
        try fm.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: extDir.appendingPathComponent("manifest.json"))
        let extSettingsDir = reorderStore.dataURL(extSrcID).appendingPathComponent("Claude Extensions Settings", isDirectory: true)
        try fm.createDirectory(at: extSettingsDir, withIntermediateDirectories: true)
        try Data("{\"enabled\":true}".utf8).write(to: extSettingsDir.appendingPathComponent("ext.demo.json"))

        let inv = reorderStore.mcpInventory(for: extSrc)
        check(inv.servers.count == 2)
        check(inv.servers.first(where: { $0.name == "s1" })?.hasCredentials == true)
        check(inv.servers.first(where: { $0.name == "s2" })?.hasCredentials == false)
        check(inv.extensions.count == 1 && inv.extensions[0].id == "ext.demo" && inv.extensions[0].hasSettingsFile)

        let selCopy = try reorderStore.copyMCPServers(from: extSrc, to: extDst, mode: .merge, selectedServers: ["s2"])
        check(selCopy.copiedCount == 1)
        check(reorderStore.mcpInventory(for: extDst).servers.map(\.name) == ["s2"])

        let extCopied = try reorderStore.copyDesktopExtensions(from: extSrc, to: extDst, extensionIDs: ["ext.demo"])
        check(extCopied == 1)
        check(reorderStore.mcpInventory(for: extDst).extensions.map(\.id) == ["ext.demo"])
        rejects { _ = try reorderStore.copyDesktopExtensions(from: extSrc, to: extDst, extensionIDs: ["../escape"]) }

        // 17. Claude Code isolation & openConfiguration
        let isoID = try reorderStore.save(name: "IsolatedDev", color: .green, claudeCodeIsolation: .isolated)
        let isoProfile = try reorderStore.profile(isoID)
        let isoSpec = ClaudeLauncher.spec(isoProfile, store: reorderStore)
        check(isoSpec.environment["CLAUDE_CONFIG_DIR"] == reorderStore.claudeConfigURL(isoID).path)
        let isoOpenCfg = ClaudeLauncher.openConfiguration(for: isoSpec)
        check(isoOpenCfg.environment["CLAUDE_CONFIG_DIR"] == reorderStore.claudeConfigURL(isoID).path)
        let isoDir = try reorderStore.prepareClaudeConfig(isoID, seedNonSensitivePreferences: false)
        check(fm.fileExists(atPath: isoDir.path))

        // 18. LocalUsageTracker JSONL parsing, malformed recovery, incremental offset cache & cost aggregation
        let usageDir = root.appendingPathComponent("usage-jsonl", isDirectory: true)
        try fm.createDirectory(at: usageDir, withIntermediateDirectories: true)
        let jsonlFile = usageDir.appendingPathComponent("session.jsonl")
        let nowDate = Date()
        let isoFmt = ISO8601DateFormatter()
        let tsNow = isoFmt.string(from: nowDate)
        let line1 = "{\"timestamp\":\"\(tsNow)\",\"message\":{\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":1000,\"output_tokens\":500,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":200}}}\n"
        let lineBad = "{corrupt json line\n"
        try Data((line1 + lineBad).utf8).write(to: jsonlFile)
        let tracker = LocalUsageTracker()
        let parsedDirect = LocalUsageTracker.parseJSONLLine(Data(line1.utf8))
        precondition(parsedDirect != nil, "Direct parseJSONLLine failed for: \(line1)")
        let scan1 = tracker.scan(profiles: [isoProfile], store: reorderStore, days: 7, now: nowDate, overrideDirectories: [isoProfile.id: [usageDir]])
        let symlinkOK = (try? reorderStore.rejectSymlink(usageDir)) != nil
        let filesInDir = (try? fm.contentsOfDirectory(atPath: usageDir.path)) ?? []
        precondition(scan1[isoProfile.id]?.today.totalTokens == 1700, "scan1 mismatch: \(String(describing: scan1[isoProfile.id])) symlinkOK=\(symlinkOK) files=\(filesInDir)")
        check((scan1[isoProfile.id]?.today.estimatedCostUSD ?? 0) > 0)
        // Append another record and ensure incremental scan picks it up
        let line2 = "{\"timestamp\":\"\(tsNow)\",\"message\":{\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":300,\"output_tokens\":100}}}\n"
        let fh = try FileHandle(forWritingTo: jsonlFile)
        try fh.seekToEnd()
        try fh.write(contentsOf: Data(line2.utf8))
        try fh.close()
        let scan2 = tracker.scan(profiles: [isoProfile], store: reorderStore, days: 7, now: nowDate.addingTimeInterval(1), overrideDirectories: [isoProfile.id: [usageDir]])
        check(scan2[isoProfile.id]?.today.totalTokens == 2100)

        // 19. NotificationRouteTracker & UserNotedLogParser
        let postLine = "usernoted: com.anthropic.claudefordesktop identifier=notif-123 pid=4242 title=\"Private message\""
        check(UserNotedLogParser.parseLine(postLine) == .posted(identifier: "notif-123", pid: 4242))
        let clickLine = "usernoted: com.anthropic.claudefordesktop didActivate identifier=notif-123"
        check(UserNotedLogParser.parseLine(clickLine) == .clicked(identifier: "notif-123"))
        var routeTracker = NotificationRouteTracker(maxEntries: 2, ttl: 60)
        routeTracker.recordPost(identifier: "a", pid: 100, now: nowDate)
        routeTracker.recordPost(identifier: "b", pid: 200, now: nowDate)
        routeTracker.recordPost(identifier: "c", pid: 300, now: nowDate)
        check(routeTracker.count == 2)
        check(routeTracker.consumeClick(identifier: "a", now: nowDate) == nil)
        check(routeTracker.consumeClick(identifier: "c", now: nowDate) == 300)
        check(routeTracker.consumeClick(identifier: "b", now: nowDate.addingTimeInterval(120)) == nil)

        // 20. HealthChecker: profiles.json.bak fallback, Dock pins, worktree reaping repair
        let healthRoot = root.appendingPathComponent("health-test", isDirectory: true)
        let healthStore = ProfileStore(root: healthRoot)
        try healthStore.seed()
        let hProfID = try healthStore.save(name: "HealthProf", color: .blue)
        // Verify profiles.json.bak fallback when backups/ is empty
        let bakData = try Data(contentsOf: healthStore.registryURL)
        try bakData.write(to: healthStore.backupURL)
        for b in healthStore.backupFiles() { try? fm.removeItem(at: b) }
        check(healthStore.hasValidBackup())
        try Data("broken".utf8).write(to: healthStore.registryURL)
        _ = try healthStore.restoreLatestBackup()
        check(try healthStore.load().contains(where: { $0.id == hProfID }))

        // Bad Dock pin detection & repair
        let mockDockURL = root.appendingPathComponent("mock-dock.plist")
        let badPinEntry: [String: Any] = [
            "tile-data": [
                "file-data": [
                    "_CFURLString": "file:///Users/test/Library/Application%20Support/Claude%20Profiles/apps/\(hProfID.uuidString)/Claude.app"
                ]
            ]
        ]
        let goodPinEntry: [String: Any] = [
            "tile-data": ["file-data": ["_CFURLString": "file:///Applications/Safari.app"]]
        ]
        let dockDict: [String: Any] = ["persistent-apps": [badPinEntry, goodPinEntry]]
        let dockData = try PropertyListSerialization.data(fromPropertyList: dockDict, format: .binary, options: 0)
        try dockData.write(to: mockDockURL)
        let healthMainDir = root.appendingPathComponent("health-main", isDirectory: true)
        try fm.createDirectory(at: healthMainDir, withIntermediateDirectories: true)
        let hReport1 = HealthChecker.run(store: healthStore, mainConfigRoot: healthMainDir, dockPlistURL: mockDockURL)
        check(hReport1.checks.first(where: { $0.id == .dockPins })?.severity == .warning)
        check(hReport1.checks.first(where: { $0.id == .worktreeReaping })?.severity == .warning)
        _ = try await HealthChecker.repair(checkID: .dockPins, store: healthStore, mainConfigRoot: healthMainDir, dockPlistURL: mockDockURL, restartDock: false)
        _ = try await HealthChecker.repair(checkID: .worktreeReaping, store: healthStore, mainConfigRoot: healthMainDir, dockPlistURL: mockDockURL, restartDock: false)
        let hReport2 = HealthChecker.run(store: healthStore, mainConfigRoot: healthMainDir, dockPlistURL: mockDockURL)
        check(hReport2.checks.first(where: { $0.id == .dockPins })?.severity == .ok)
        check(hReport2.checks.first(where: { $0.id == .worktreeReaping })?.severity == .ok)

        // 21. profileStorageBytes, removeProfile, discoverImportableFolders, ErrorMapper, AppCopy helpers
        check(reorderStore.profileStorageBytes(extSrcID) > 0)
        let importScanDir = root.appendingPathComponent("import-scan", isDirectory: true)
        try fm.createDirectory(at: importScanDir.appendingPathComponent("Claude-ClientX", isDirectory: true), withIntermediateDirectories: true)
        let discovered = reorderStore.discoverImportableFolders(in: importScanDir)
        check(discovered.count == 1 && discovered[0].suggestedName == "ClientX")
        let trackedBeforeRemove = try reorderStore.removeProfile(betaID)
        check(trackedBeforeRemove == ["/Applications/B.app"])
        check(try !reorderStore.load().contains(where: { $0.id == betaID }))

        let toolMapped = ErrorMapper.map(LocalToolError(toolName: "codesign", exitCode: 1, output: "bad sig"), title: "Failed")
        check(toolMapped.summary.contains("code signature"))
        check(toolMapped.technicalDetails?.contains("codesign") == true)
        check(AppCopy.menuBarActiveProfileLabel("Very Long Client Workspace Name", maxLength: 16).count == 16)
        check(CoreState.updating.chip == "Updating" && CoreState.updating.isInProgress)

        // 22. ProcessSnapshotMatcher empty-process fast path & frontmostPID
        let emptySnap = ProcessSnapshotMatcher.match(
            profiles: synthProfiles,
            specForProfile: { ClaudeLauncher.spec($0, store: store) },
            processes: [],
            resolvePath: { fatalError("Should not resolve paths when process list is empty: \($0)") },
            readArguments: { _ in fatalError("Should not read arguments when process list is empty") },
            isLiveProcess: { _ in true }
        )
        check(emptySnap.running.isEmpty && emptySnap.activeProfileID == nil)
        let activeSnap = ProcessSnapshotMatcher.match(
            profiles: [synthProfiles[0]],
            specForProfile: { ClaudeLauncher.spec($0, store: store) },
            processes: [synthProcesses[0]],
            frontmostPID: synthProcesses[0].pid,
            resolvePath: { $0 },
            readArguments: { _ in [synthProcesses[0].executablePath] },
            isLiveProcess: { _ in true }
        )
        check(activeSnap.activeProfileID == synthProfiles[0].id)

        print("PASS: NebulaPalette WCAG AA, reorder, resolveProfile, selective MCP/extensions, Claude Code isolation, usage tracker, notification router, HealthChecker, ErrorMapper")
        print("PASS: AppCopy, launcher sync, rotating backups, MCP copy, URL/relay routing, O(N+M) snapshot, direct NSImage cache, icon stamps, and updater checks")
        print("PASS: custom icon text, 9-position placement, background images, normalization, symlink rejection, and launcher export")
        print("PASS: cross-process lifecycle exclusion, archive/open coordination, metadata inheritance, and async tool errors")
        print("PASS: registry integrity, stable IDs, names, archive/restore, exact launch matching, process parsing, locking, and symlink rejection")
    }
}
