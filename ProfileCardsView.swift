import SwiftUI
import AppKit

enum ProfileViewMode: String {
    case list
    case cards

    static let storageKey = "ProfileViewMode"

    static func resolved(_ raw: String) -> ProfileViewMode {
        ProfileViewMode(rawValue: raw) ?? .list
    }
}

@MainActor
func profileCoreState(_ profile: Profile, model: ProfilesModel) -> CoreState {
    if profile.archived { return .archived }
    if model.updating.contains(profile.id) { return .updating }
    if model.quitting.contains(profile.id) || model.relaunching.contains(profile.id) { return .quitting }
    if model.opening.contains(profile.id) { return .opening }
    if model.exporting.contains(profile.id) { return .exporting }
    return model.running.contains(profile.id) ? .online : .offline
}

func profileChipTone(for state: CoreState) -> NebulaChipTone {
    switch state {
    case .online: return .online
    case .opening, .quitting, .updating, .exporting: return .inProgress
    case .offline, .archived: return .offline
    }
}

struct ProfileViewToggle: View {
    @Binding var mode: ProfileViewMode
    let theme: NebulaTheme
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 2) {
            segment(.list, title: "List", systemImage: "list.bullet")
            segment(.cards, title: "Cards", systemImage: "square.grid.2x2")
        }
        .padding(3)
        .background(theme.controlSurface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.controlBorder, lineWidth: 1))
        .focusable()
        .focused($focused)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(focused ? theme.focusRing : theme.clear, lineWidth: 2)
                .padding(-4)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("View")
        .accessibilityValue(mode == .list ? "List" : "Cards")
        .onMoveCommand { direction in
            switch direction {
            case .left: mode = .list
            case .right: mode = .cards
            default: break
            }
        }
    }

    private func segment(_ value: ProfileViewMode, title: String, systemImage: String) -> some View {
        let selected = mode == value
        return Button {
            mode = value
        } label: {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(selected ? theme.star : theme.secondary)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(selected ? theme.selectedSegment : theme.clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Color.white.opacity(0.10) : theme.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel(title)
    }
}

struct ProfileCardsView: View {
    @ObservedObject var model: ProfilesModel
    let theme: NebulaTheme
    @Binding var viewMode: ProfileViewMode
    var onEdit: (Profile) -> Void
    var onArchive: (Profile) -> Void
    var onCopyMCP: (Profile) -> Void
    var onShowSetupGuide: () -> Void

    @FocusState private var focusedCard: UUID?

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 380), spacing: 20)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(AppCopy.profilesHeading)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(theme.star)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Show details opens that profile in List.")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.muted)
            }
            .padding(.bottom, 20)

            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(Array(model.visibleProfiles.enumerated()), id: \.element.id) { index, profile in
                        ProfileCardView(
                            model: model,
                            profile: profile,
                            shortcutIndex: index < 9 ? index + 1 : nil,
                            theme: theme,
                            selected: model.selected == profile.id,
                            onEdit: { onEdit(profile) },
                            onArchive: { onArchive(profile) },
                            onCopyMCP: { onCopyMCP(profile) },
                            onShowDetails: { showDetails(profile) },
                            onOpen: { model.open(profile) }
                        )
                        .focused($focusedCard, equals: profile.id)
                    }
                }
                .padding(.bottom, 8)
            }

            HStack(spacing: 20) {
                Toggle(AppCopy.showArchived, isOn: $model.showArchived)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                Button(action: onShowSetupGuide) {
                    Label(AppCopy.setupGuideTitle, systemImage: "book")
                }
                .buttonStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                Spacer()
            }
            .padding(.vertical, 22)
        }
        .padding(.top, 32)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.void)
        .focusable()
        .onAppear {
            focusedCard = model.selected
        }
        .onChange(of: model.selected) { _, selected in
            focusedCard = selected
        }
        .onMoveCommand(perform: moveFocus)
        .onKeyPress(.return) {
            showFocusedDetails()
            return .handled
        }
        .onKeyPress(.space) {
            showFocusedDetails()
            return .handled
        }
    }

    private func showDetails(_ profile: Profile) {
        model.selected = profile.id
        viewMode = .list
    }

    private func showFocusedDetails() {
        let id = focusedCard ?? model.selected
        guard let profile = model.visibleProfiles.first(where: { $0.id == id }) else { return }
        showDetails(profile)
    }

    private func moveFocus(_ direction: MoveCommandDirection) {
        let profiles = model.visibleProfiles
        guard !profiles.isEmpty else { return }
        let current = focusedCard ?? model.selected ?? profiles[0].id
        guard let index = profiles.firstIndex(where: { $0.id == current }) else { return }
        let next: Int
        switch direction {
        case .left, .up:
            next = max(0, index - 1)
        case .right, .down:
            next = min(profiles.count - 1, index + 1)
        default:
            return
        }
        focusedCard = profiles[next].id
        model.selected = profiles[next].id
    }
}

private struct ProfileCardView: View {
    @ObservedObject var model: ProfilesModel
    let profile: Profile
    let shortcutIndex: Int?
    let theme: NebulaTheme
    let selected: Bool
    var onEdit: () -> Void
    var onArchive: () -> Void
    var onCopyMCP: () -> Void
    var onShowDetails: () -> Void
    var onOpen: () -> Void

    var body: some View {
        let core = profileCoreState(profile, model: model)
        let isRunning = model.running.contains(profile.id)
        let isOpening = model.opening.contains(profile.id)
        let isQuitting = model.quitting.contains(profile.id)
        let isStale = model.staleProfiles.contains(profile.id)
        let subtitle = profile.isMain ? AppCopy.mainProfileSubtitle : AppCopy.separateProfileSubtitle

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ProfileBadge(profile: profile, size: 72)
                Spacer()
                Menu {
                    Button(AppCopy.editProfile, action: onEdit)
                    Button(AppCopy.createLauncher) { model.export(profile) }
                        .disabled(model.exporting.contains(profile.id) || profile.archived)
                    if !profile.isMain {
                        Button(model.armedRelayProfileID == profile.id ? AppCopy.relayActive : AppCopy.signInRelay) {
                            model.armSignInRelay(for: profile)
                        }
                        .disabled(!model.claudeInstalled || profile.archived)
                    }
                    Button(AppCopy.copyMCPServers, action: onCopyMCP)
                    Button(AppCopy.showDataFolder) { model.reveal(profile) }
                    if !profile.isMain && !profile.archived {
                        Button(AppCopy.archiveAction, action: onArchive)
                    }
                    if profile.archived {
                        Button(AppCopy.restoreProfile) { model.archive(profile) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.muted)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("More actions for \(profile.name)")
            }

            Text(profile.name)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(theme.star)
                .padding(.top, 22)
                .lineLimit(2)
            Text(subtitle)
                .font(.system(size: 14))
                .foregroundStyle(theme.muted)
                .padding(.top, 4)

            HStack(spacing: 8) {
                NebulaChip(
                    text: core.chip,
                    tone: profileChipTone(for: core),
                    accessibilityText: core.accessibilityStatusLabel,
                    showsDot: true
                )
                if isStale {
                    NebulaChip(
                        text: AppCopy.updateAvailable,
                        tone: .warning,
                        accessibilityText: "Update available for \(profile.name)"
                    )
                }
            }
            .padding(.top, 16)

            HStack {
                Text("Shortcut")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.muted)
                Spacer()
                if let shortcutIndex {
                    HStack(spacing: 4) {
                        keyCap("⌘")
                        keyCap("\(shortcutIndex)")
                    }
                }
            }
            .padding(.top, 14)
            .overlay(alignment: .top) {
                Rectangle().fill(theme.line).frame(height: 1)
            }
            .padding(.top, 20)

            HStack(spacing: 10) {
                if profile.archived {
                    Button(AppCopy.restoreProfile) { model.archive(profile) }
                        .buttonStyle(NebulaButtonStyle(role: .prominent, large: true))
                        .frame(maxWidth: .infinity)
                } else {
                    Button(action: onOpen) {
                        HStack(spacing: 6) {
                            if isOpening {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: isRunning ? "arrow.up.forward.app" : "play.fill")
                            }
                            Text(AppCopy.primaryActionLabel(running: isRunning, opening: isOpening))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(NebulaButtonStyle(role: isRunning ? .prominent : .standard, large: true))
                    .disabled(!model.canOpen(profile))

                    if isRunning || isQuitting {
                        Button { model.quit(profile) } label: {
                            if isQuitting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "stop.fill")
                            }
                        }
                        .buttonStyle(NebulaButtonStyle(large: true))
                        .frame(width: 44, height: 44)
                        .disabled(!model.canQuit(profile))
                        .help(AppCopy.quitClaude)
                        .accessibilityLabel(isQuitting ? AppCopy.quittingClaude : AppCopy.quitClaude)
                    }
                }
            }
            .padding(.top, 20)

            if !profile.archived {
                Button(action: onShowDetails) {
                    HStack(spacing: 4) {
                        Text("Show details")
                        Image(systemName: "chevron.right")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.focusRing)
                }
                .buttonStyle(.plain)
                .padding(.top, 14)
                .accessibilityLabel("Show details")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(selected ? theme.focusRing.opacity(0.55) : theme.line, lineWidth: selected ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 20))
        .onTapGesture(count: 2) {
            guard !profile.archived else { return }
            model.selected = profile.id
            model.open(profile)
        }
        .onTapGesture {
            guard !profile.archived else { return }
            onShowDetails()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(profile.name), \(subtitle), \(core.accessibilityStatusLabel)")
        .accessibilityAction(named: "Show details", onShowDetails)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func keyCap(_ text: String) -> some View {
        Text(text)
            .font(Nebula.mono(12, relativeTo: .caption, weight: .medium))
            .foregroundStyle(theme.secondary)
            .padding(.horizontal, 6)
            .frame(minWidth: 24, minHeight: 24)
            .background(theme.keyCap, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.controlBorder, lineWidth: 1))
    }
}
