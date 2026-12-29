import Foundation
import AppKit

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
    }

    static func printUsage() {
        let usage = """
        Usage: polr-switch <command> [options]

        Commands:
          list [--json]             List configured profiles
          status [--json]           Show running status for all active profiles
          open <id-or-name>         Open or focus a profile in Claude Desktop
          quit <id-or-name>         Gracefully quit a running profile
          --help                    Show this help message
        """
        print(usage)
    }

    @MainActor
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(2)
        }
        let store = ProfileStore.standard
        let jsonOutput = args.contains("--json")

        do {
            switch command {
            case "--help", "-h", "help":
                printUsage()
                exit(0)

            case "list", "status":
                let profiles = try store.load()
                let snap = ClaudeLauncher.snapshot(profiles: profiles, store: store)
                let filtered = command == "status" ? profiles.filter { !$0.archived } : profiles
                if jsonOutput {
                    let payload = filtered.map { profile in
                        ProfileStatusJSON(
                            id: profile.id.uuidString,
                            name: profile.name,
                            color: profile.color.rawValue,
                            isMain: profile.isMain,
                            archived: profile.archived,
                            running: snap.running.contains(profile.id),
                            stale: snap.staleProfiles.contains(profile.id),
                            cloneVersion: snap.cloneVersions[profile.id],
                            openAtStartup: profile.shouldOpenAtStartup
                        )
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let data = try encoder.encode(payload)
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    if command == "status" {
                        print("Claude Desktop: \(snap.installedVersion)")
                    }
                    for profile in filtered {
                        let state = profile.archived ? "archived" : (snap.running.contains(profile.id) ? "running" : "closed")
                        let staleNote = snap.staleProfiles.contains(profile.id) ? " [update available]" : ""
                        let mainNote = profile.isMain ? " (Main)" : ""
                        print("\(profile.name)\(mainNote)\t\(state)\(staleNote)\t\(profile.id.uuidString)")
                    }
                }
                exit(0)

            case "open":
                guard args.count >= 2 else {
                    fputs("Error: provide a profile ID or name.\n", stderr)
                    exit(2)
                }
                let query = args.dropFirst().joined(separator: " ")
                let profile = try store.resolveProfile(query: query)
                let pid = try await ClaudeLauncher.open(profile.id, store: store)
                print("Opened \(profile.name) (PID \(pid))")
                exit(0)

            case "quit":
                guard args.count >= 2 else {
                    fputs("Error: provide a profile ID or name.\n", stderr)
                    exit(2)
                }
                let query = args.dropFirst().joined(separator: " ")
                let profile = try store.resolveProfile(query: query)
                try await ClaudeLauncher.quit(profile.id, store: store)
                print("Quit \(profile.name)")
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
