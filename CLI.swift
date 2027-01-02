import Foundation

@main
struct POLRSwitchCLI {
    struct ProfileStatusJSON: Encodable {
        let id: String
        let name: String
        let color: String
        let isMain: Bool
        let archived: Bool
        let running: Bool
        let stale: Bool
        let cloneVersion: String?
        let openAtStartup: Bool
        let claudeCodeIsolation: String
        let claudeConfigDir: String?
        let todayTokens: Int?
        let todayCostUSD: Double?
        let fiveHourTokens: Int?
        let fiveHourCostUSD: Double?
    }

    struct MCPServerJSON: Encodable {
        let name: String
        let transportSummary: String
        let hasCredentials: Bool
    }

    struct DesktopExtensionJSON: Encodable {
        let id: String
        let hasSettingsFile: Bool
    }

    struct MCPInventoryJSON: Encodable {
        let servers: [MCPServerJSON]
        let extensions: [DesktopExtensionJSON]
    }

    struct MCPCopyJSON: Encodable {
        let serversCopied: Int
        let extensionsCopied: Int
        let backupFilename: String?
    }

    struct DoctorJSON: Encodable {
        let healthy: Bool
        let checks: [HealthCheckItem]
        let repairs: [String]
    }

    static func printUsage() {
        let usage = """
        Usage: polr-switch [--claude-app <path>] <command> [options]

        Commands:
          list [--json]                                  List configured profiles (with 1-based slot numbers)
          status [--json]                                Show running status and local usage summary
          open <profile>                                 Open or focus a profile (name, UUID, slot #, or unique prefix)
          quit <profile>                                 Gracefully quit a running profile
          add <name> [--color <blue|green|orange|purple>] [--isolation <shared|isolated>] [--open-at-startup]
          rename <profile> <new-name>                    Rename a profile
          archive <profile>                              Archive a non-Main profile
          restore <profile>                              Restore an archived profile
          export <profile> [destination.app]             Create or update a Dock launcher app
          update [<profile>|--all]                       Update a profile's Claude copy (or all outdated copies)
          copy-mcp <from> <to> [--mode merge|replace]    Copy all MCP servers between profiles
          mcp list <profile> [--json]                    List MCP servers and Desktop Extensions
          mcp copy <from> <to> [selection] [--mode merge|replace] [--json]
                                                         Selection: --servers a,b | --all-servers | --extensions a,b | --all-extensions
          usage [--days N] [--json]                      Show local-only token & estimated API cost summary
          import <folder> --name <name> [--color <c>]    Import an existing Claude data folder into a new profile
          duplicate <source> --name <name> [--color <c>] Duplicate an existing profile into a new profile
          doctor [--fix] [--json]                        Run health checks and optionally apply safe repairs
          code <profile> [-- <args...>]                  Launch Claude Code CLI with the profile's CLAUDE_CONFIG_DIR
          env <profile>                                  Print shell export command for CLAUDE_CONFIG_DIR
          completions <zsh|bash|fish>                    Print shell completion script
          --help                                         Show this help message
        """
        print(usage)
    }

    private static func extractGlobalOptions(_ rawArgs: [String]) -> (claudeApp: String?, args: [String]) {
        var claudeApp: String?
        var remaining: [String] = []
        var i = 0
        while i < rawArgs.count {
            let arg = rawArgs[i]
            if arg == "--claude-app" {
                if i + 1 < rawArgs.count {
                    claudeApp = rawArgs[i + 1]
                    i += 2
                    continue
                } else {
                    fputs("Error: --claude-app requires a path argument.\n", stderr)
                    exit(2)
                }
            } else if arg.hasPrefix("--claude-app=") {
                claudeApp = String(arg.dropFirst("--claude-app=".count))
                i += 1
                continue
            }
            remaining.append(arg)
            i += 1
        }
        return (claudeApp, remaining)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        for i in 0..<args.count {
            if args[i] == flag, i + 1 < args.count {
                return args[i + 1]
            }
            if args[i].hasPrefix(flag + "=") {
                return String(args[i].dropFirst(flag.count + 1))
            }
        }
        return nil
    }

    private static func positionalArgs(in args: [String], valueFlags: Set<String>, boolFlags: Set<String>) -> [String] {
        var result: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            if valueFlags.contains(where: { arg.hasPrefix($0 + "=") }) {
                i += 1
                continue
            }
            if boolFlags.contains(arg) {
                i += 1
                continue
            }
            result.append(arg)
            i += 1
        }
        return result
    }

    private static func parseColor(_ raw: String?) throws -> ProfileColor {
        guard let raw else { return .blue }
        guard let color = ProfileColor.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }) else {
            throw ProfileError.message("Unknown color \"\(raw)\". Choose blue, green, orange, or purple.")
        }
        return color
    }

    private static func parseIsolation(_ raw: String?) throws -> ClaudeCodeIsolation {
        guard let raw else { return .shared }
        guard let isolation = ClaudeCodeIsolation(rawValue: raw.lowercased()) else {
            throw ProfileError.message("Unknown isolation mode \"\(raw)\". Choose shared or isolated.")
        }
        return isolation
    }

    private static func parseMCPMode(_ raw: String?) throws -> MCPCopyMode {
        guard let raw else { return .merge }
        guard let mode = MCPCopyMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }) else {
            throw ProfileError.message("Unknown mode \"\(raw)\". Choose merge or replace.")
        }
        return mode
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    private static func resolveBundledAppResources() -> (executable: URL, infoPlist: URL)? {
        let cliURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let macOSDir = cliURL.deletingLastPathComponent()
        let contentsDir = macOSDir.deletingLastPathComponent()
        let infoPlist = contentsDir.appendingPathComponent("Info.plist")
        let appExecutable = macOSDir.appendingPathComponent("POLRSwitch")
        let fm = FileManager.default
        if fm.fileExists(atPath: appExecutable.path), fm.fileExists(atPath: infoPlist.path) {
            return (appExecutable, infoPlist)
        }
        return nil
    }

    @MainActor
    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let parsed = extractGlobalOptions(rawArgs)
        if let claudeApp = parsed.claudeApp {
            let expanded = (claudeApp as NSString).expandingTildeInPath
            ClaudeLauncher.overrideAppURL = URL(fileURLWithPath: expanded)
        }
        let args = parsed.args
        guard let command = args.first else {
            printUsage()
            exit(2)
        }
        let store = ProfileStore.standard
        let subArgs = Array(args.dropFirst())
        let jsonOutput = subArgs.contains("--json")

        do {
            switch command {
            case "--help", "-h", "help":
                printUsage()
                exit(0)

            case "list", "status":
                let profiles = try store.load()
                let snap = ClaudeLauncher.snapshot(profiles: profiles, store: store)
                let activeProfiles = profiles.filter { !$0.archived }
                let slotByID = Dictionary(uniqueKeysWithValues: activeProfiles.enumerated().map { ($0.element.id, $0.offset + 1) })
                let filtered = command == "status" ? activeProfiles : profiles
                let usageByID = command == "status"
                    ? LocalUsageTracker().scan(profiles: activeProfiles, store: store, days: 7)
                    : [:]

                if jsonOutput {
                    let payload = filtered.map { profile in
                        let summary = usageByID[profile.id]
                        let configDir: String? = (!profile.isMain && profile.resolvedClaudeCodeIsolation == .isolated)
                            ? store.claudeConfigURL(profile.id).path
                            : nil
                        return ProfileStatusJSON(
                            id: profile.id.uuidString,
                            name: profile.name,
                            color: profile.color.rawValue,
                            isMain: profile.isMain,
                            archived: profile.archived,
                            running: snap.running.contains(profile.id),
                            stale: snap.staleProfiles.contains(profile.id),
                            cloneVersion: snap.cloneVersions[profile.id],
                            openAtStartup: profile.shouldOpenAtStartup,
                            claudeCodeIsolation: profile.resolvedClaudeCodeIsolation.rawValue,
                            claudeConfigDir: configDir,
                            todayTokens: summary?.today.totalTokens,
                            todayCostUSD: summary?.today.estimatedCostUSD,
                            fiveHourTokens: summary?.last5Hours.totalTokens,
                            fiveHourCostUSD: summary?.last5Hours.estimatedCostUSD
                        )
                    }
                    print(try encodeJSON(payload))
                } else {
                    if command == "status" {
                        print("Claude Desktop: \(snap.installedVersion)")
                    }
                    for profile in filtered {
                        let slotLabel = slotByID[profile.id].map { "\($0)." } ?? "-"
                        let state = profile.archived ? "archived" : (snap.running.contains(profile.id) ? "running" : "closed")
                        let staleNote = snap.staleProfiles.contains(profile.id) ? " [update available]" : ""
                        let mainNote = profile.isMain ? " (Main)" : ""
                        var usageNote = ""
                        if let summary = usageByID[profile.id], summary.today.totalTokens > 0 {
                            usageNote = String(format: "\ttoday: %@ (~$%.2f)", formatTokens(summary.today.totalTokens), summary.today.estimatedCostUSD)
                        }
                        print("\(slotLabel)\t\(profile.name)\(mainNote)\t\(state)\(staleNote)\(usageNote)\t\(profile.id.uuidString)")
                    }
                }
                exit(0)

            case "open":
                guard !subArgs.isEmpty else {
                    fputs("Error: provide a profile ID, name, or slot number.\n", stderr)
                    exit(2)
                }
                let query = subArgs.joined(separator: " ")
                let profile = try store.resolveProfile(query: query)
                let pid = try await ClaudeLauncher.open(profile.id, store: store)
                print("Opened \(profile.name) (PID \(pid))")
                exit(0)

            case "quit":
                guard !subArgs.isEmpty else {
                    fputs("Error: provide a profile ID, name, or slot number.\n", stderr)
                    exit(2)
                }
                let query = subArgs.joined(separator: " ")
                let profile = try store.resolveProfile(query: query)
                try await ClaudeLauncher.quit(profile.id, store: store)
                print("Quit \(profile.name)")
                exit(0)

            case "add":
                let pos = positionalArgs(in: subArgs, valueFlags: ["--color", "--isolation"], boolFlags: ["--open-at-startup"])
                guard let name = pos.first, !name.isEmpty else {
                    fputs("Error: provide a profile name.\n", stderr)
                    exit(2)
                }
                let color = try parseColor(optionValue("--color", in: subArgs))
                let isolation = try parseIsolation(optionValue("--isolation", in: subArgs))
                let openAtStartup = subArgs.contains("--open-at-startup")
                let id = try store.save(
                    id: nil,
                    name: name,
                    color: color,
                    openAtStartup: openAtStartup,
                    claudeCodeIsolation: isolation
                )
                print("Created profile \"\(name)\" (\(id.uuidString))")
                exit(0)

            case "rename":
                guard subArgs.count >= 2 else {
                    fputs("Error: usage: polr-switch rename <profile> <new-name>\n", stderr)
                    exit(2)
                }
                let profile = try store.resolveProfile(query: subArgs[0])
                let newName = subArgs.dropFirst().joined(separator: " ")
                try store.save(id: profile.id, name: newName, color: profile.color)
                print("Renamed \"\(profile.name)\" to \"\(newName)\"")
                exit(0)

            case "archive":
                guard !subArgs.isEmpty else {
                    fputs("Error: provide a profile to archive.\n", stderr)
                    exit(2)
                }
                let profile = try store.resolveProfile(query: subArgs.joined(separator: " "))
                let snap = ClaudeLauncher.snapshot(profiles: [profile], store: store)
                if snap.running.contains(profile.id) {
                    throw ProfileError.message("Quit \"\(profile.name)\" before archiving it.")
                }
                try store.setArchived(profile.id, true)
                print("Archived \"\(profile.name)\"")
                exit(0)

            case "restore":
                guard !subArgs.isEmpty else {
                    fputs("Error: provide an archived profile to restore.\n", stderr)
                    exit(2)
                }
                let profile = try store.resolveProfile(query: subArgs.joined(separator: " "), includeArchived: true)
                try store.setArchived(profile.id, false)
                print("Restored \"\(profile.name)\"")
                exit(0)

            case "export":
                guard !subArgs.isEmpty else {
                    fputs("Error: usage: polr-switch export <profile> [destination.app]\n", stderr)
                    exit(2)
                }
                let profile = try store.resolveProfile(query: subArgs[0])
                let destination: URL
                if subArgs.count >= 2 {
                    let expanded = (subArgs[1] as NSString).expandingTildeInPath
                    destination = URL(fileURLWithPath: expanded)
                } else {
                    let appsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
                    let safeName = profile.name.replacingOccurrences(of: "/", with: "-")
                    destination = appsDir.appendingPathComponent("\(AppMetadata.displayName) \(safeName).app")
                }
                guard let bundled = resolveBundledAppResources(),
                      let infoData = try? Data(contentsOf: bundled.infoPlist),
                      let infoDict = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
                    throw ProfileError.message("Could not locate POLR Switch.app bundle next to polr-switch CLI. Export launchers from the POLR Switch app or run the CLI from inside POLR Switch.app/Contents/MacOS/polr-switch.")
                }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await LauncherBundle.export(
                    profile,
                    to: destination,
                    store: store,
                    executableURL: bundled.executable,
                    info: infoDict
                )
                try? store.recordLauncherPath(destination.path, for: profile.id)
                print("Exported launcher to \(destination.path)")
                exit(0)

            case "update":
                let profiles = try store.load().filter { !$0.archived }
                let snap = ClaudeLauncher.snapshot(profiles: profiles, store: store)
                if subArgs.contains("--all") || subArgs.isEmpty {
                    let targets = profiles.filter { !$0.isMain && snap.staleProfiles.contains($0.id) }
                    if targets.isEmpty {
                        print("All profile copies are already up to date with Claude Desktop \(snap.installedVersion).")
                        exit(0)
                    }
                    for profile in targets {
                        let wasRunning = snap.running.contains(profile.id)
                        try await ClaudeLauncher.relaunchAndUpdate(profile.id, store: store, reopen: wasRunning)
                        print("Updated \"\(profile.name)\"")
                    }
                    exit(0)
                } else {
                    let profile = try store.resolveProfile(query: subArgs.joined(separator: " "))
                    let wasRunning = snap.running.contains(profile.id)
                    try await ClaudeLauncher.relaunchAndUpdate(profile.id, store: store, reopen: wasRunning)
                    print("Updated \"\(profile.name)\"")
                    exit(0)
                }

            case "copy-mcp":
                let pos = positionalArgs(in: subArgs, valueFlags: ["--mode"], boolFlags: ["--json"])
                guard pos.count >= 2 else {
                    fputs("Error: usage: polr-switch copy-mcp <from> <to> [--mode merge|replace]\n", stderr)
                    exit(2)
                }
                let source = try store.resolveProfile(query: pos[0])
                let target = try store.resolveProfile(query: pos[1])
                let mode = try parseMCPMode(optionValue("--mode", in: subArgs))
                let snap = ClaudeLauncher.snapshot(profiles: [target], store: store)
                if snap.running.contains(target.id) {
                    throw ProfileError.message("Quit \"\(target.name)\" before copying MCP servers into it.")
                }
                let result = try store.copyMCPServers(from: source, to: target, mode: mode)
                print("Copied \(result.copiedCount) MCP server(s) from \"\(source.name)\" to \"\(target.name)\".")
                exit(0)

            case "mcp":
                guard let action = subArgs.first else {
                    fputs("Error: usage: polr-switch mcp <list|copy> ...\n", stderr)
                    exit(2)
                }
                let rest = Array(subArgs.dropFirst())
                switch action {
                case "list":
                    let pos = positionalArgs(in: rest, valueFlags: [], boolFlags: ["--json"])
                    guard let query = pos.first else {
                        fputs("Error: usage: polr-switch mcp list <profile> [--json]\n", stderr)
                        exit(2)
                    }
                    let profile = try store.resolveProfile(query: query)
                    let inventory = store.mcpInventory(for: profile)
                    if jsonOutput {
                        let payload = MCPInventoryJSON(
                            servers: inventory.servers.map { MCPServerJSON(name: $0.name, transportSummary: $0.transportSummary, hasCredentials: $0.hasCredentials) },
                            extensions: inventory.extensions.map { DesktopExtensionJSON(id: $0.id, hasSettingsFile: $0.hasSettingsFile) }
                        )
                        print(try encodeJSON(payload))
                    } else {
                        print("MCP Servers (\(inventory.servers.count)):")
                        for server in inventory.servers {
                            let credNote = server.hasCredentials ? " [has env/credentials]" : ""
                            let detail = server.transportSummary.isEmpty ? "" : " (\(server.transportSummary))"
                            print("  - \(server.name)\(credNote)\(detail)")
                        }
                        print("Desktop Extensions (\(inventory.extensions.count)):")
                        for ext in inventory.extensions {
                            let cfg = ext.hasSettingsFile ? " [has settings]" : ""
                            print("  - \(ext.id)\(cfg)")
                        }
                    }
                    exit(0)

                case "copy":
                    let pos = positionalArgs(
                        in: rest,
                        valueFlags: ["--servers", "--extensions", "--mode"],
                        boolFlags: ["--all-servers", "--all-extensions", "--json"]
                    )
                    guard pos.count >= 2 else {
                        fputs("Error: usage: polr-switch mcp copy <from> <to> [--servers a,b|--all-servers] [--extensions a,b|--all-extensions] [--mode merge|replace] [--json]\n", stderr)
                        exit(2)
                    }
                    let serversRaw = optionValue("--servers", in: rest)
                    let extensionsRaw = optionValue("--extensions", in: rest)
                    let allServers = rest.contains("--all-servers")
                    let allExtensions = rest.contains("--all-extensions")
                    if serversRaw == nil && extensionsRaw == nil && !allServers && !allExtensions {
                        fputs("Error: specify at least one of --servers, --all-servers, --extensions, or --all-extensions.\n", stderr)
                        exit(2)
                    }
                    let source = try store.resolveProfile(query: pos[0])
                    let target = try store.resolveProfile(query: pos[1])
                    let mode = try parseMCPMode(optionValue("--mode", in: rest))
                    let snap = ClaudeLauncher.snapshot(profiles: [target], store: store)
                    if snap.running.contains(target.id) {
                        throw ProfileError.message("Quit \"\(target.name)\" before copying MCP servers or extensions into it.")
                    }

                    var serverResult = MCPCopyResult(copiedCount: 0, backupFilename: nil, copiedExtensionsCount: 0)
                    if allServers || serversRaw != nil {
                        let selected: Set<String>? = allServers
                            ? nil
                            : Set((serversRaw ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                        serverResult = try store.copyMCPServers(from: source, to: target, mode: mode, selectedServers: selected)
                    }

                    var extCopied = 0
                    if allExtensions || extensionsRaw != nil {
                        let inv = store.mcpInventory(for: source)
                        let ids: Set<String> = allExtensions
                            ? Set(inv.extensions.map(\.id))
                            : Set((extensionsRaw ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                        extCopied = try store.copyDesktopExtensions(from: source, to: target, extensionIDs: ids)
                    }

                    if jsonOutput {
                        let payload = MCPCopyJSON(
                            serversCopied: serverResult.copiedCount,
                            extensionsCopied: extCopied,
                            backupFilename: serverResult.backupFilename
                        )
                        print(try encodeJSON(payload))
                    } else {
                        print("Copied from \"\(source.name)\" to \"\(target.name)\": \(serverResult.copiedCount) server(s), \(extCopied) extension(s).")
                    }
                    exit(0)

                default:
                    fputs("Error: unknown mcp subcommand '\(action)'. Use 'list' or 'copy'.\n", stderr)
                    exit(2)
                }

            case "usage":
                let days = Int(optionValue("--days", in: subArgs) ?? "30") ?? 30
                let profiles = try store.load().filter { !$0.archived }
                let tracker = LocalUsageTracker()
                let summaries = tracker.scan(profiles: profiles, store: store, days: max(1, days))
                let ordered = profiles.compactMap { summaries[$0.id] }
                if jsonOutput {
                    print(try encodeJSON(ordered))
                } else {
                    print("Local Usage Summary (API-equivalent estimate from local transcripts; not live subscription quota)")
                    for item in ordered {
                        print(String(
                            format: "%@\t5h: %@ (~$%.2f)\ttoday: %@ (~$%.2f)\t%dd: %@ (~$%.2f)",
                            item.profileName,
                            formatTokens(item.last5Hours.totalTokens),
                            item.last5Hours.estimatedCostUSD,
                            formatTokens(item.today.totalTokens),
                            item.today.estimatedCostUSD,
                            item.windowDays,
                            formatTokens(item.windowTotal.totalTokens),
                            item.windowTotal.estimatedCostUSD
                        ))
                    }
                }
                exit(0)

            case "import":
                let pos = positionalArgs(in: subArgs, valueFlags: ["--name", "--color"], boolFlags: [])
                guard let folderPath = pos.first, let name = optionValue("--name", in: subArgs), !name.isEmpty else {
                    fputs("Error: usage: polr-switch import <folder> --name <name> [--color <c>]\n", stderr)
                    exit(2)
                }
                let color = try parseColor(optionValue("--color", in: subArgs))
                let sourceURL = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath)
                let id = try store.save(id: nil, name: name, color: color)
                do {
                    let dest = try store.prepare(id)
                    try FileManager.default.removeItem(at: dest)
                    try await ClaudeLauncher.copyFolderAPFS(from: sourceURL, to: dest, store: store)
                    print("Imported \"\(sourceURL.path)\" into profile \"\(name)\" (\(id.uuidString))")
                    exit(0)
                } catch {
                    _ = try? store.removeProfile(id)
                    throw error
                }

            case "duplicate":
                let pos = positionalArgs(in: subArgs, valueFlags: ["--name", "--color"], boolFlags: [])
                guard let sourceQuery = pos.first, let name = optionValue("--name", in: subArgs), !name.isEmpty else {
                    fputs("Error: usage: polr-switch duplicate <source> --name <name> [--color <c>]\n", stderr)
                    exit(2)
                }
                let source = try store.resolveProfile(query: sourceQuery)
                let snap = ClaudeLauncher.snapshot(profiles: [source], store: store)
                if snap.running.contains(source.id) {
                    throw ProfileError.message("Quit \"\(source.name)\" before duplicating it to ensure a clean copy.")
                }
                let color = try parseColor(optionValue("--color", in: subArgs) ?? source.color.rawValue)
                let sourceData = store.dataRootURL(for: source)
                let id = try store.save(id: nil, name: name, color: color, claudeCodeIsolation: source.resolvedClaudeCodeIsolation)
                do {
                    let dest = try store.prepare(id)
                    if FileManager.default.fileExists(atPath: sourceData.path) {
                        try FileManager.default.removeItem(at: dest)
                        try await ClaudeLauncher.copyFolderAPFS(from: sourceData, to: dest, store: store)
                    }
                    print("Duplicated \"\(source.name)\" to \"\(name)\" (\(id.uuidString))")
                    exit(0)
                } catch {
                    _ = try? store.removeProfile(id)
                    throw error
                }

            case "doctor":
                let fix = subArgs.contains("--fix")
                var repairs: [String] = []
                if fix {
                    repairs = await HealthChecker.repairAllSafe(store: store)
                }
                let report = HealthChecker.run(store: store)
                if jsonOutput {
                    print(try encodeJSON(DoctorJSON(healthy: report.isHealthy, checks: report.checks, repairs: repairs)))
                } else {
                    if !repairs.isEmpty {
                        print("Repairs applied:")
                        for note in repairs {
                            print("  * \(note)")
                        }
                    }
                    for check in report.checks {
                        let tag: String
                        switch check.severity {
                        case .ok: tag = "[OK]"
                        case .warning: tag = "[WARN]"
                        case .error: tag = "[ERROR]"
                        }
                        print("\(tag) \(check.title): \(check.message)")
                    }
                }
                exit(report.isHealthy ? 0 : 1)

            case "env":
                guard !subArgs.isEmpty else {
                    fputs("Error: usage: polr-switch env <profile>\n", stderr)
                    exit(2)
                }
                let profile = try store.resolveProfile(query: subArgs.joined(separator: " "))
                if profile.isMain || profile.resolvedClaudeCodeIsolation == .shared {
                    print("# Profile \"\(profile.name)\" uses the shared Claude Code config (~/.claude)")
                } else {
                    let dir = try store.prepareClaudeConfig(profile.id)
                    print("export CLAUDE_CONFIG_DIR=\(shellSingleQuote(dir.path))")
                }
                exit(0)

            case "code":
                guard !subArgs.isEmpty else {
                    fputs("Error: usage: polr-switch code <profile> [-- <claude-args...>]\n", stderr)
                    exit(2)
                }
                let separatorIndex = subArgs.firstIndex(of: "--")
                let queryTokens = separatorIndex.map { Array(subArgs[..<$0]) } ?? [subArgs[0]]
                let passThroughArgs = separatorIndex.map { Array(subArgs[subArgs.index(after: $0)...]) } ?? Array(subArgs.dropFirst())
                let profile = try store.resolveProfile(query: queryTokens.joined(separator: " "))

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = ["claude"] + passThroughArgs
                var env = ProcessInfo.processInfo.environment
                if !profile.isMain && profile.resolvedClaudeCodeIsolation == .isolated {
                    let dir = try store.prepareClaudeConfig(profile.id)
                    env["CLAUDE_CONFIG_DIR"] = dir.path
                }
                process.environment = env
                process.standardInput = FileHandle.standardInput
                process.standardOutput = FileHandle.standardOutput
                process.standardError = FileHandle.standardError
                try process.run()
                process.waitUntilExit()
                exit(process.terminationStatus)

            case "completions":
                guard let shell = subArgs.first?.lowercased() else {
                    fputs("Error: usage: polr-switch completions <zsh|bash|fish>\n", stderr)
                    exit(2)
                }
                switch shell {
                case "zsh":
                    print("""
                    #compdef polr-switch
                    _polr_switch() {
                      local -a commands
                      commands=(
                        'list:List configured profiles'
                        'status:Show running status and usage'
                        'open:Open or focus a profile'
                        'quit:Quit a running profile'
                        'add:Create a new profile'
                        'rename:Rename a profile'
                        'archive:Archive a profile'
                        'restore:Restore an archived profile'
                        'export:Export a Dock launcher app'
                        'update:Update Claude copies'
                        'copy-mcp:Copy all MCP servers'
                        'mcp:Inspect or selectively copy MCP servers and extensions'
                        'usage:Show local token usage summary'
                        'import:Import an existing Claude data folder'
                        'duplicate:Duplicate an existing profile'
                        'doctor:Run health checks and optional repairs'
                        'code:Launch Claude Code CLI for a profile'
                        'env:Print CLAUDE_CONFIG_DIR shell export'
                        'completions:Print shell completion script'
                      )
                      if (( CURRENT == 2 )); then
                        _describe 'command' commands
                      else
                        local -a profiles
                        profiles=(${(f)"$(polr-switch list 2>/dev/null | cut -f2)"})
                        _describe 'profile' profiles
                      fi
                    }
                    compdef _polr_switch polr-switch
                    """)
                case "bash":
                    print("""
                    _polr_switch_completions() {
                      local cur="${COMP_WORDS[COMP_CWORD]}"
                      if [[ $COMP_CWORD -eq 1 ]]; then
                        COMPREPLY=($(compgen -W "list status open quit add rename archive restore export update copy-mcp mcp usage import duplicate doctor code env completions" -- "$cur"))
                      else
                        local profiles
                        profiles=$(polr-switch list 2>/dev/null | cut -f2)
                        COMPREPLY=($(compgen -W "$profiles" -- "$cur"))
                      fi
                    }
                    complete -F _polr_switch_completions polr-switch
                    """)
                case "fish":
                    print("""
                    complete -c polr-switch -f
                    for cmd in list status open quit add rename archive restore export update copy-mcp mcp usage import duplicate doctor code env completions
                      complete -c polr-switch -n "__fish_use_subcommand" -a "$cmd"
                    end
                    complete -c polr-switch -n "not __fish_use_subcommand" -a "(polr-switch list 2>/dev/null | cut -f2)"
                    """)
                default:
                    fputs("Error: unsupported shell '\(shell)'. Choose zsh, bash, or fish.\n", stderr)
                    exit(2)
                }
                exit(0)

            default:
                fputs("Error: unknown command '\(command)'.\n", stderr)
                printUsage()
                exit(2)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
