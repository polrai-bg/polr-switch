import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
final class ProfilesModel: ObservableObject {
    static let shared = ProfilesModel()
    let store = ProfileStore.standard
    @Published var profiles: [Profile] = []
    @Published var selected: UUID?
    @Published var running: Set<UUID> = []
    @Published var opening: Set<UUID> = []
    @Published var quitting: Set<UUID> = []
    @Published var exporting: Set<UUID> = []
    private var lastDriftRecovery: [UUID: Date] = [:]
    private var driftWarned: Set<UUID> = []
    @Published var error: String?
    @Published var statusError: String?
    @Published var available = false
    @Published var showArchived = false {
        didSet { ensureValidSelection() }
    }
    @Published var version = ClaudeLauncher.version
    @Published var outdatedLaunchers: [(profile: Profile, url: URL)] = []
    @Published var updatingLaunchers = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    var visibleProfiles: [Profile] {
        profiles.filter { showArchived || !$0.archived }
    }

    private func ensureValidSelection() {
        if !visibleProfiles.contains(where: { $0.id == selected }) {
            selected = visibleProfiles.first?.id
        }
    }

    func start() {
        do { try store.seed(); try reload(); available = true }
        catch { self.error = error.localizedDescription }
        refresh()
        findOutdatedLaunchers()
        guard timer == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in self.refresh() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in self.refresh() }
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
                for item in outdatedLaunchers { try await LauncherBundle.export(item.profile, to: item.url, store: store) }
            } catch { self.error = error.localizedDescription }
        }
    }

    func reload() throws {
        profiles = try store.load()
        ensureValidSelection()
    }

    func refresh() {
        version = ClaudeLauncher.version
        do {
            var found = Set<UUID>()
            for p in profiles {
                if try ClaudeLauncher.running(ClaudeLauncher.spec(p, store: store)) != nil {
                    found.insert(p.id)
                }
            }
            running = found
            statusError = nil
        } catch { statusError = error.localizedDescription }
        ClaudeLauncher.protectCopies(store)
        recoverDrifted()
    }

    /// Claude's updater can restart a profile copy without its data folder. Put that window back on the profile.
    private func recoverDrifted() {
        let now = Date()
        for profile in profiles where !profile.isMain && !profile.archived && canOpen(profile) {
            let spec = ClaudeLauncher.spec(profile, store: store)
            guard let drifted = try? ClaudeLauncher.driftedInstances(spec), !drifted.isEmpty else { continue }
            if let previous = lastDriftRecovery[profile.id], now.timeIntervalSince(previous) < 45 {
                if !driftWarned.contains(profile.id) {
                    driftWarned.insert(profile.id)
                    error = "\(profile.name) restarted without its account and did it again. Quit that Claude window, then open the profile from the manager."
                }
                continue
            }
            driftWarned.remove(profile.id)
            lastDriftRecovery[profile.id] = now
            opening.insert(profile.id)
            let id = profile.id
            Task {
                defer { opening.remove(id); refresh() }
                do { _ = try await ClaudeLauncher.open(id, store: store) }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func canOpen(_ profile: Profile) -> Bool {
        available && !profile.archived && !opening.contains(profile.id) && !quitting.contains(profile.id)
    }

    func canQuit(_ profile: Profile) -> Bool {
        !profile.archived && running.contains(profile.id) && !opening.contains(profile.id) && !quitting.contains(profile.id)
    }

    func open(_ profile: Profile) {
        guard canOpen(profile) else { return }
        opening.insert(profile.id)
        Task {
            defer { opening.remove(profile.id); refresh() }
            do { _ = try await ClaudeLauncher.open(profile.id, store: store) }
            catch { self.error = error.localizedDescription }
        }
    }

    func quit(_ profile: Profile) {
        guard canQuit(profile) else { return }
        quitting.insert(profile.id)
        Task {
            defer { quitting.remove(profile.id); refresh() }
            do { try await ClaudeLauncher.quit(profile.id, store: store) }
            catch { self.error = error.localizedDescription }
        }
    }

    func save(_ profile: Profile?, name: String, color: ProfileColor, icon: ProfileIconUpdate) -> Profile? {
        do {
            let id = try store.save(id: profile?.id, name: name, color: color, icon: icon)
            selected = id
            try reload()
            return profiles.first(where: { $0.id == id })
        } catch { self.error = error.localizedDescription; return nil }
    }

    func archive(_ profile: Profile) {
        do {
            try ClaudeLauncher.setArchived(profile.id, !profile.archived, store: store)
            try reload()
        } catch { self.error = error.localizedDescription }
    }

    func reveal(_ profile: Profile) {
        do {
            let url = profile.isMain ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude") : try store.prepare(profile.id)
            NSWorkspace.shared.open(url)
        }
        catch { self.error = error.localizedDescription }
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
            let panel = NSSavePanel()
            panel.title = "Save profile launcher"
            panel.prompt = "Create launcher"
            panel.nameFieldStringValue = "\(AppMetadata.displayName) \(profile.name.replacingOccurrences(of: "/", with: "-" )).app"
            panel.allowedContentTypes = [.applicationBundle]
            panel.canCreateDirectories = true
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        }
        exporting.insert(profile.id)
        Task {
            defer { exporting.remove(profile.id) }
            do {
                try await LauncherBundle.export(profile, to: url, store: store)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.error = error.localizedDescription }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let text = Bundle.main.object(forInfoDictionaryKey: "ProfileID") as? String {
            Task {
                do {
                    guard let id = UUID(uuidString: text) else { throw ProfileError.message("This launcher has an invalid profile ID.") }
                    try await LauncherBundle.openThroughManager(id)
                } catch {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "Could not open Claude profile"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
                NSApp.terminate(nil)
            }
        } else {
            ProfilesModel.shared.start()
            NSApp.activate(ignoringOtherApps: true)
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
        .defaultSize(width: 1040, height: 900)
        .defaultLaunchBehavior(isLauncher ? .suppressed : .presented)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
        MenuBarExtra(AppMetadata.displayName, systemImage: "square.stack.3d.up", isInserted: .constant(!isLauncher)) {
            ForEach(model.profiles.filter { !$0.archived }) { profile in
                Button { model.open(profile) } label: {
                    Label("\(model.running.contains(profile.id) ? "Focus" : "Open") \(profile.name)",
                          systemImage: model.running.contains(profile.id) ? "circle.fill" : "circle")
                }
                .disabled(!model.canOpen(profile))
                if model.running.contains(profile.id) || model.quitting.contains(profile.id) {
                    Button(model.quitting.contains(profile.id) ? "Quitting \(profile.name)..." : "Quit \(profile.name)") {
                        model.quit(profile)
                    }
                    .disabled(!model.canQuit(profile))
                }
            }
            if let issue = model.statusError ?? (!model.available ? model.error : nil) {
                Divider()
                Text(issue)
                Button("Retry status check") { model.refresh() }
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
        Button("Show profiles") { openWindow(id: "profiles"); NSApp.activate(ignoringOtherApps: true) }
    }
}

private enum Nebula {
    static let void = Color(hex: 0x0E091A)
    static let deck = Color(hex: 0x18112B)
    static let card = Color(hex: 0x241A3E)
    static let line = Color(hex: 0x3B2D60)
    static let star = Color(hex: 0xF8FAFC)
    static let muted = Color(hex: 0xCBD5E1)
    static let rose = Color(hex: 0xE11D48)
    static let onRose = Color.white
    static let mintInk = Color(hex: 0x99F6E4)
    static let mint = Color(hex: 0x134E4A)

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("Geist Mono", size: size).weight(weight)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

private enum CoreState {
    case online, offline, quitting, archived

    var chip: String {
        switch self {
        case .online: return "ONLINE"
        case .offline: return "OFFLINE"
        case .quitting: return "QUITTING"
        case .archived: return "ARCHIVED"
        }
    }

    var statusLine: String {
        switch self {
        case .online: return "\u{25CF} Claude is running"
        case .offline: return "\u{25CB} Claude is closed"
        case .quitting: return "Quitting Claude"
        case .archived: return "Archived"
        }
    }

    var isOnline: Bool {
        switch self {
        case .online: return true
        case .offline, .quitting, .archived: return false
        }
    }
}

private struct NebulaButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Nebula.font(13, .semibold))
            .foregroundStyle(prominent ? Nebula.onRose : Nebula.star)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(prominent ? Nebula.rose : Nebula.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(prominent ? Color.clear : Nebula.line))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.8 : 1)
    }
}

private struct NebulaChip: View {
    let text: String
    var online = false

    var body: some View {
        Text(text).font(Nebula.font(10, .semibold)).tracking(1)
            .foregroundStyle(online ? Nebula.mintInk : Nebula.muted)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(online ? Nebula.mint : Nebula.card, in: Capsule())
            .overlay(Capsule().strokeBorder(online ? Color.clear : Nebula.line))
    }
}

private struct NebulaBanner: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Nebula.void, Nebula.card, Color(hex: 0x3A1646)], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Nebula.rose.opacity(0.38), .clear], center: .topTrailing, startRadius: 0, endRadius: 360)
            RadialGradient(colors: [Color(hex: 0x6D3FD1).opacity(0.35), .clear], center: .bottomLeading, startRadius: 0, endRadius: 320)
            Canvas { context, size in
                for i in 0..<90 {
                    let a = Double(i)
                    let x = (sin(a * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1)
                    let y = (sin(a * 78.233) * 12345.6789).truncatingRemainder(dividingBy: 1)
                    let r = 0.6 + abs(sin(a * 3.1)) * 1.2
                    let rect = CGRect(x: abs(x) * size.width, y: abs(y) * size.height, width: r, height: r)
                    context.fill(Path(ellipseIn: rect), with: .color(Nebula.star.opacity(0.25 + abs(sin(a)) * 0.55)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct ProfilesView: View {
    @ObservedObject var model: ProfilesModel
    @State private var editing = false
    @State private var editingProfile: Profile?
    @State private var archiveCandidate: Profile?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let statusError = model.statusError {
                HStack {
                    Label(statusError, systemImage: "exclamationmark.circle").font(Nebula.font(12)).foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") { model.refresh() }.buttonStyle(NebulaButtonStyle())
                }
            }
            if !model.outdatedLaunchers.isEmpty {
                HStack {
                    Label("\(model.outdatedLaunchers.count) saved launcher(s) were made by an older version and may not open. Update them in place to keep your Dock icons.",
                          systemImage: "arrow.triangle.2.circlepath").font(Nebula.font(12)).foregroundStyle(.orange)
                    Spacer()
                    Button(model.updatingLaunchers ? "Updating..." : "Update launchers") { model.updateLaunchers() }
                        .buttonStyle(NebulaButtonStyle()).disabled(model.updatingLaunchers)
                }
            }
            HStack(alignment: .top, spacing: 16) {
                drawer
                if let profile = model.visibleProfiles.first(where: { $0.id == model.selected }) {
                    console(profile)
                } else {
                    ContentUnavailableView("Your Claude profiles", systemImage: "square.stack.3d.up",
                                           description: Text("Add a profile to keep another account signed in."))
                        .foregroundStyle(Nebula.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(maxHeight: .infinity)
            Text("Use these launchers to reopen profiles. Profile Dock icons use your custom icon. Quit and reopen a profile after changing its name or icon, and recreate any saved launcher. Recheck your accounts after Claude updates.")
                .font(Nebula.font(10)).lineSpacing(2).foregroundStyle(Nebula.muted.opacity(0.8))
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(Nebula.font(13))
        .foregroundStyle(Nebula.star)
        .tint(Nebula.rose)
        .background(Nebula.void)
        .preferredColorScheme(.dark)
        .frame(minWidth: 880, minHeight: 720)
        .sheet(isPresented: $editing) { ProfileEditor(model: model, profile: editingProfile).id(editingProfile?.id) }
        .alert("Could not complete this action", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("Archive this profile? Its data and saved login will be kept.",
                            isPresented: Binding(get: { archiveCandidate != nil }, set: { if !$0 { archiveCandidate = nil } }), titleVisibility: .visible) {
            Button("Archive profile") { if let p = archiveCandidate { model.archive(p) }; archiveCandidate = nil }
        }
    }

    private func state(_ profile: Profile) -> CoreState {
        if profile.archived { return .archived }
        if model.quitting.contains(profile.id) { return .quitting }
        return model.running.contains(profile.id) ? .online : .offline
    }

    private var header: some View {
        let live = model.visibleProfiles.filter { !$0.archived }
        let online = live.filter { model.running.contains($0.id) }.count
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                    .resizable().frame(width: 30, height: 30)
                Text("POLR SWITCH").font(Nebula.font(15, .heavy)).tracking(2)
                Text("NEBULA BRIDGE").font(Nebula.font(9, .semibold)).tracking(1.2)
                    .foregroundStyle(Nebula.muted).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Nebula.void.opacity(0.55), in: Capsule())
                    .overlay(Capsule().strokeBorder(Nebula.line))
                Spacer(minLength: 12)
                Toggle("Show archived", isOn: $model.showArchived).toggleStyle(.switch).controlSize(.small)
                    .font(Nebula.font(11)).foregroundStyle(Nebula.muted)
                Button { editingProfile = nil; editing = true } label: { Label("New Core", systemImage: "plus") }
                    .buttonStyle(NebulaButtonStyle(prominent: true)).disabled(!model.available)
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("PARALLEL WARP CORES").font(Nebula.font(28, .heavy)).tracking(1.5)
                    Text("Multiple Claude logins running concurrently on one machine.")
                        .font(Nebula.font(13)).foregroundStyle(Nebula.muted)
                }
                Spacer(minLength: 12)
                NebulaChip(text: "\(online) / \(live.count) CORES ONLINE", online: true)
            }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(NebulaBanner())
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Nebula.line))
    }

    private func console(_ profile: Profile) -> some View {
        let core = state(profile)
        let running = model.running.contains(profile.id)
        return VStack(spacing: 0) {
        ScrollView(showsIndicators: false) {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 16) {
                ProfileBadge(profile: profile, size: 52)
                VStack(alignment: .leading, spacing: 6) {
                    Text(profile.name.uppercased()).font(Nebula.font(22, .heavy)).tracking(1.2).lineLimit(2)
                    Text(core.statusLine).font(Nebula.font(12, .medium))
                        .foregroundStyle(core.isOnline ? Nebula.mintInk : Nebula.muted)
                }
                Spacer(minLength: 0)
                Button { editingProfile = profile; editing = true } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .medium)).frame(width: 20, height: 20)
                }.buttonStyle(NebulaButtonStyle()).help("Edit profile name and icon").accessibilityLabel("Edit profile")
            }
            if profile.archived {
                Text("Your data is still here. Restore this profile to open it again.").foregroundStyle(Nebula.muted)
                Button("Restore profile") { model.archive(profile) }.buttonStyle(NebulaButtonStyle(prominent: true))
            } else {
                HStack(spacing: 10) {
                    Button { model.open(profile) } label: {
                        Label(model.opening.contains(profile.id) ? "Opening..." : running ? "Focus Bridge" : "Launch Core",
                              systemImage: running ? "arrow.up.forward.app" : "play.fill")
                    }.buttonStyle(NebulaButtonStyle(prominent: true)).disabled(!model.canOpen(profile))
                    if running || model.quitting.contains(profile.id) {
                        Button { model.quit(profile) } label: {
                            Label(model.quitting.contains(profile.id) ? "Quitting..." : "Quit Claude", systemImage: "xmark")
                        }.buttonStyle(NebulaButtonStyle()).disabled(!model.canQuit(profile))
                    }
                    Button(model.exporting.contains(profile.id) ? "Creating launcher..." : "Create launcher...") { model.export(profile) }
                        .buttonStyle(NebulaButtonStyle()).disabled(model.exporting.contains(profile.id))
                }
                VStack(spacing: 10) {
                    ProfileInfoCard(
                        title: profile.isMain ? "Regular Claude App" : "Set up this account", symbol: "person.crop.circle",
                        text: profile.isMain ? "This opens or focuses your normal Claude instance, with your existing login, conversations, and Cowork sessions." : "Open Claude and sign in to the account you want here. Use an email code when offered. Browser sign-in may return to another open Claude window.",
                        note: profile.isMain ? "No separate data folder or new sign-in is needed." : "This profile starts fresh. Your existing Claude account stays in its original app.")
                    ProfileInfoCard(
                        title: "Parallel Cowork Isolation", symbol: "checklist",
                        text: "Sign in to both profiles, run a small Cowork task in each using different folders, then quit and reopen each session.",
                        note: "Repeat this check for each new account. Local Chrome-extension pairing may be unavailable in separate profiles.")
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        VStack(spacing: 0) {
            Rectangle().fill(Nebula.line).frame(height: 1)
            HStack(spacing: 18) {
                if !profile.archived {
                    Button { model.reveal(profile) } label: { Label("Open Data Vault", systemImage: "folder") }
                    if !profile.isMain {
                        Button { archiveCandidate = profile } label: { Label("Archive...", systemImage: "archivebox") }
                    }
                }
                Spacer(minLength: 12)
                Text("Claude \(model.version) \u{00B7} \(AppMetadata.displayName) \(AppMetadata.displayVersion)")
                    .font(Nebula.font(10, .medium)).foregroundStyle(Nebula.muted.opacity(0.8))
            }.buttonStyle(.borderless).font(Nebula.font(12)).foregroundStyle(Nebula.muted)
                .padding(.horizontal, 16).padding(.vertical, 12)
        }
        }
        .background(Nebula.deck, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Nebula.line))
    }

    private var drawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("CORE ROSTER").font(Nebula.font(11, .semibold)).tracking(1.8).foregroundStyle(Nebula.muted)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                    ForEach(model.visibleProfiles) { profile in
                        let core = state(profile)
                        let selected = model.selected == profile.id
                        Button { model.selected = profile.id } label: {
                            HStack(spacing: 12) {
                                ProfileBadge(profile: profile, size: 40)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(profile.name.uppercased()).font(Nebula.font(12, .bold)).tracking(0.6).lineLimit(2)
                                    Text(profile.isMain ? "Main Claude" : "Separate login")
                                        .font(Nebula.font(10, .medium)).foregroundStyle(Nebula.muted)
                                    NebulaChip(text: core.chip, online: core.isOnline)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? Nebula.card : Nebula.void.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? Nebula.rose : Nebula.line, lineWidth: selected ? 2 : 1))
                            .contentShape(RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }.padding(2)
            }
        }
        .padding(14).frame(width: 250).frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Nebula.deck, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Nebula.line))
    }
}

private struct ProfileInfoCard: View {
    let title: String
    let symbol: String
    let text: String
    let note: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(Nebula.rose)
                .frame(width: 32, height: 32)
                .background(Nebula.rose.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title.uppercased()).font(Nebula.font(12, .bold)).tracking(1).padding(.top, 2)
                Text(text).font(Nebula.font(12)).lineSpacing(4).foregroundStyle(Nebula.star)
                Text(note).font(Nebula.font(11)).foregroundStyle(Nebula.muted).lineSpacing(3)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Nebula.void, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Nebula.line))
    }
}

struct ProfileBadge: View {
    let profile: Profile
    let size: CGFloat
    var body: some View {
        let backgroundImage = ProfileArtwork.loadBackgroundImage(for: profile, store: ProfilesModel.shared.store)
        if let image = ProfileArtwork.image(
            text: profile.resolvedIconText,
            position: profile.resolvedIconPosition,
            color: profile.color,
            backgroundImage: backgroundImage,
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

struct ProfileEditor: View {
    @ObservedObject var model: ProfilesModel
    let profile: Profile?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color: ProfileColor = .blue
    @State private var showText = true
    @State private var customText = ""
    @State private var textPosition: IconTextPosition = .center
    @State private var existingBackgroundImage: NSImage?
    @State private var pendingImageUpdate: IconImageUpdate = .keep
    @State private var pendingPreviewImage: NSImage?
    @State private var createLauncher = true
    @State private var error: String?

    init(model: ProfilesModel, profile: Profile?) {
        self.model = model
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _color = State(initialValue: profile?.color ?? .blue)
        _showText = State(initialValue: profile?.iconText != "")
        _customText = State(initialValue: profile?.iconText ?? "")
        _textPosition = State(initialValue: profile?.resolvedIconPosition ?? .center)
        let loaded = profile.flatMap { ProfileArtwork.loadBackgroundImage(for: $0, store: model.store) }
        _existingBackgroundImage = State(initialValue: loaded)
    }

    private var previewBackgroundImage: NSImage? {
        switch pendingImageUpdate {
        case .keep: return existingBackgroundImage
        case .set: return pendingPreviewImage
        case .remove: return nil
        }
    }

    private var hasBackgroundImage: Bool {
        switch pendingImageUpdate {
        case .keep: return existingBackgroundImage != nil
        case .set: return pendingPreviewImage != nil
        case .remove: return false
        }
    }

    private var previewText: String {
        guard showText else { return "" }
        let trimmed = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(6)) }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmedName.prefix(1)).uppercased()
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
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label(profile == nil ? "New profile" : "Edit profile", systemImage: "person.crop.square")
                .font(Nebula.font(22, .semibold))

            HStack(spacing: 16) {
                if let preview = ProfileArtwork.image(
                    text: previewText,
                    position: textPosition,
                    color: color,
                    backgroundImage: previewBackgroundImage,
                    size: 192
                ) {
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 96, height: 96)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Name").font(Nebula.font(12, .medium)).foregroundStyle(.secondary)
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder).controlSize(.large)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Background").font(Nebula.font(12, .medium)).foregroundStyle(.secondary)
                Picker("Color", selection: $color) {
                    ForEach(ProfileColor.allCases, id: \.self) { Text($0.rawValue) }
                }
                HStack(spacing: 10) {
                    Button("Choose Image…") { chooseImage() }
                    if hasBackgroundImage {
                        Button("Remove Image", role: .destructive) {
                            pendingImageUpdate = .remove
                            pendingPreviewImage = nil
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text("Transparent PNG logos show the selected color behind them.")
                    .font(Nebula.font(11)).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Icon Label").font(Nebula.font(12, .medium)).foregroundStyle(.secondary)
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
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .trailing)
                    }
                    HStack(alignment: .center, spacing: 12) {
                        Text("Text position").font(Nebula.font(12)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        IconPositionGrid(selection: $textPosition)
                    }
                    .padding(.top, 2)
                }
            }

            if profile == nil {
                Toggle("Create Dock launcher in ~/Applications", isOn: $createLauncher)
            }

            if let error { Text(error).foregroundStyle(.red).font(Nebula.font(12)) }
            Rectangle().fill(Nebula.line).frame(height: 1)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(NebulaButtonStyle())
                Button("Save") {
                    let trimmedCustom = customText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let iconText: String? = showText ? (trimmedCustom.isEmpty ? nil : trimmedCustom) : ""
                    let iconUpdate = ProfileIconUpdate(
                        text: iconText,
                        position: textPosition,
                        image: pendingImageUpdate
                    )
                    if let saved = model.save(profile, name: name, color: color, icon: iconUpdate) {
                        dismiss()
                        if profile == nil && createLauncher {
                            let defaultURL = model.defaultLauncherURL(for: saved)
                            if LauncherBundle.canReplace(at: defaultURL) {
                                model.export(saved, to: defaultURL)
                            } else {
                                model.export(saved)
                            }
                        }
                    } else { error = model.error; model.error = nil }
                }.keyboardShortcut(.defaultAction).buttonStyle(NebulaButtonStyle(prominent: true))
            }
        }
        .padding(28).frame(width: 440)
        .font(Nebula.font(13)).foregroundStyle(Nebula.star).tint(Nebula.rose)
        .background(Nebula.void).preferredColorScheme(.dark)
    }
}

private struct IconPositionGrid: View {
    @Binding var selection: IconTextPosition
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
                        let selected = selection == position
                        Button {
                            selection = position
                        } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(selected ? Nebula.rose : Color.primary.opacity(0.08))
                                .frame(width: 26, height: 20)
                                .overlay {
                                    Circle()
                                        .fill(selected ? Color.white : Color.secondary.opacity(0.6))
                                        .frame(width: 5, height: 5)
                                }
                        }
                        .buttonStyle(.plain)
                        .help(position.accessibilityName)
                        .accessibilityLabel(position.accessibilityName)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
        .padding(6)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
    }
}
