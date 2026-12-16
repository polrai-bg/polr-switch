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
        ClaudeLauncher.protectCopies(store, except: opening.union(quitting))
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
                    _ = try await ClaudeLauncher.open(id, store: .standard)
                } catch {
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
struct POLRSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = ProfilesModel.shared
    private let isLauncher = Bundle.main.object(forInfoDictionaryKey: "ProfileID") != nil

    var body: some Scene {
        Window(AppMetadata.displayName, id: "profiles") {
            if !isLauncher { ProfilesView(model: model) }
        }
        .defaultSize(width: 920, height: 740)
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

struct ProfilesView: View {
    @ObservedObject var model: ProfilesModel
    @State private var editing = false
    @State private var editingProfile: Profile?
    @State private var archiveCandidate: Profile?

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                        .resizable().frame(width: 36, height: 36)
                    Text(AppMetadata.displayName).font(.system(size: 17, weight: .semibold))
                    Spacer(minLength: 0)
                }.padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 28)
                Text("PROFILES").font(.system(size: 10, weight: .semibold)).tracking(1.8)
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.bottom, 8)
                List(selection: $model.selected) {
                    ForEach(model.visibleProfiles) { profile in
                        HStack(spacing: 12) {
                            ProfileBadge(profile: profile, size: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(profile.name).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                                Text(sidebarStatus(profile))
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if !profile.archived && model.running.contains(profile.id) && !model.quitting.contains(profile.id) {
                                Circle().fill(.green).frame(width: 6, height: 6)
                                    .accessibilityLabel("Running")
                            }
                        }.padding(.vertical, 8).tag(profile.id)
                    }
                }.listStyle(.sidebar)
                VStack(alignment: .leading, spacing: 16) {
                    Divider()
                    Button { editingProfile = nil; editing = true } label: {
                        Label("Add profile", systemImage: "plus").frame(maxWidth: .infinity)
                    }.controlSize(.large).disabled(!model.available)
                    Toggle("Show archived", isOn: $model.showArchived).font(.system(size: 11)).foregroundStyle(.secondary)
                }.padding(20)
            }.navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        } detail: {
            if let profile = model.visibleProfiles.first(where: { $0.id == model.selected }) {
                detail(profile)
            } else {
                ContentUnavailableView("Your Claude profiles", systemImage: "square.stack.3d.up",
                                       description: Text("Add a profile to keep another account signed in."))
            }
        }
        .frame(minWidth: 820, minHeight: 640)
        .sheet(isPresented: $editing) { ProfileEditor(model: model, profile: editingProfile).id(editingProfile?.id) }
        .alert("Could not complete this action", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("Archive this profile? Its data and saved login will be kept.",
                            isPresented: Binding(get: { archiveCandidate != nil }, set: { if !$0 { archiveCandidate = nil } }), titleVisibility: .visible) {
            Button("Archive profile") { if let p = archiveCandidate { model.archive(p) }; archiveCandidate = nil }
        }
    }

    private func sidebarStatus(_ profile: Profile) -> String {
        if profile.archived { return "Archived" }
        if profile.isMain { return model.quitting.contains(profile.id) ? "Quitting" : "Main Claude" }
        if model.quitting.contains(profile.id) { return "Quitting" }
        return model.running.contains(profile.id) ? "Running" : "Closed"
    }

    private func activity(_ profile: Profile) -> String {
        if profile.archived { return "Archived" }
        if model.quitting.contains(profile.id) { return "Quitting Claude" }
        return model.running.contains(profile.id) ? "Claude is running" : "Ready to open"
    }

    private func detail(_ profile: Profile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 18) {
                        ProfileBadge(profile: profile, size: 64)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(profile.name).font(.system(size: 30, weight: .semibold))
                            Label {
                                Text(activity(profile))
                            } icon: {
                                Image(systemName: profile.archived ? "archivebox" : model.running.contains(profile.id) && !model.quitting.contains(profile.id) ? "circle.fill" : "circle")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(!profile.archived && model.running.contains(profile.id) && !model.quitting.contains(profile.id) ? Color.green : Color.secondary)
                            }
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.primary.opacity(0.045), in: Capsule())
                        }
                        Spacer(minLength: 0)
                        Button { editingProfile = profile; editing = true } label: {
                            Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .medium))
                                .frame(width: 32, height: 32)
                                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.borderless).foregroundStyle(.secondary)
                            .help("Edit profile name and icon").accessibilityLabel("Edit profile")
                    }
                    if profile.archived {
                        Text("Your data is still here. Restore this profile to open it again.").foregroundStyle(.secondary)
                        Button("Restore profile") { model.archive(profile) }.buttonStyle(.borderedProminent).controlSize(.large)
                    } else {
                        HStack(spacing: 10) {
                            Button { model.open(profile) } label: {
                                Label(model.opening.contains(profile.id) ? "Opening..." : model.running.contains(profile.id) ? "Focus Claude" : "Open Claude", systemImage: "arrow.up.forward.app")
                                    .fontWeight(.semibold)
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(!model.canOpen(profile))
                            if model.running.contains(profile.id) || model.quitting.contains(profile.id) {
                                Button(role: .destructive) { model.quit(profile) } label: {
                                    Label(model.quitting.contains(profile.id) ? "Quitting..." : "Quit Claude", systemImage: "xmark")
                                }
                                .controlSize(.large)
                                .disabled(!model.canQuit(profile))
                            }
                            Button(model.exporting.contains(profile.id) ? "Creating launcher..." : "Create launcher...") { model.export(profile) }
                                .controlSize(.large).disabled(model.exporting.contains(profile.id))
                        }
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.06)))

                if !profile.archived {
                    VStack(spacing: 0) {
                        ProfileInfoCard(
                            title: profile.isMain ? "Your regular Claude app" : "Set up this account",
                            symbol: "person.crop.circle",
                            text: profile.isMain ? "This opens or focuses your normal Claude instance, with your existing login, conversations, and Cowork sessions." : "Open Claude and sign in to the account you want here. Use an email code when offered. Browser sign-in may return to another open Claude window.",
                            note: profile.isMain ? "No separate data folder or new sign-in is needed." : "This profile starts fresh. Your existing Claude account stays in its original app.")
                        Divider().padding(.horizontal, 22)
                        ProfileInfoCard(
                            title: "Chat + Cowork preview", symbol: "checklist",
                            text: "Sign in to both profiles, run a small Cowork task in each using different folders, then quit and reopen each session.",
                            note: "Repeat this check for each new account. Local Chrome-extension pairing may be unavailable in separate profiles.")
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.06)))
                    HStack {
                        Button { model.reveal(profile) } label: { Label("Show data folder", systemImage: "folder") }
                        Spacer()
                        if !profile.isMain {
                            Button { archiveCandidate = profile } label: { Label("Archive...", systemImage: "archivebox") }
                        }
                    }.buttonStyle(.borderless).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 4)
                }
                if let statusError = model.statusError {
                    HStack {
                        Label(statusError, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button("Retry") { model.refresh() }.controlSize(.small)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Divider().padding(.bottom, 4)
                    Text("Claude \(model.version) · \(AppMetadata.displayName) preview \(AppMetadata.displayVersion)")
                        .font(.system(size: 10, weight: .medium))
                    Text("Use these launchers to reopen profiles. Profile Dock icons use your custom icon. Quit and reopen a profile after changing its name or icon, and recreate any saved launcher. Recheck your accounts after Claude updates.")
                        .font(.system(size: 11)).lineSpacing(3)
                }.foregroundStyle(.secondary).padding(.top, 4)
            }.frame(maxWidth: 760).padding(28).frame(maxWidth: .infinity)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct ProfileInfoCard: View {
    let title: String
    let symbol: String
    let text: String
    let note: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 9) {
                Text(title).font(.system(size: 13, weight: .semibold)).padding(.top, 2)
                Text(text).font(.system(size: 12)).lineSpacing(4)
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(22)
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
                .font(.system(size: 22, weight: .semibold))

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
                    Text("Name").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder).controlSize(.large)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Background").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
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
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Icon Label").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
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
                        Text("Text position").font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        IconPositionGrid(selection: $textPosition)
                    }
                    .padding(.top, 2)
                }
            }

            if profile == nil {
                Toggle("Create Dock launcher in ~/Applications", isOn: $createLauncher)
            }

            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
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
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.padding(28).frame(width: 440)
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
                                .fill(selected ? Color.accentColor : Color.primary.opacity(0.08))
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
