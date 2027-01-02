import Foundation

enum CoreState: String, CaseIterable, Sendable {
    case online
    case offline
    case opening
    case quitting
    case updating
    case exporting
    case archived

    var chip: String {
        AppCopy.statusChip(for: self)
    }

    var statusLine: String {
        AppCopy.statusLine(for: self)
    }

    var accessibilityStatusLabel: String {
        AppCopy.accessibilityStatus(for: self)
    }

    var isOnline: Bool {
        self == .online
    }

    var isInProgress: Bool {
        switch self {
        case .opening, .quitting, .updating, .exporting: return true
        case .online, .offline, .archived: return false
        }
    }
}

enum AppCopy {
    static let brandTitle = "POLR Switch"
    static let profilesHeading = "Profiles"
    static let newProfile = "New Profile"
    static let editProfile = "Edit Profile"
    static let openClaude = "Open Claude"
    static let focusClaude = "Focus Claude"
    static let openingClaude = "Opening..."
    static let quitClaude = "Quit Claude"
    static let quittingClaude = "Quitting..."
    static let updatingClaude = "Updating..."
    static let relaunchingClaude = "Relaunching..."
    static let createLauncher = "Create Launcher..."
    static let creatingLauncher = "Creating launcher..."
    static let showDataFolder = "Show Data Folder"
    static let archiveAction = "Archive..."
    static let archiveProfileConfirm = "Archive Profile"
    static let quitAndArchive = "Quit & Archive"
    static let restoreProfile = "Restore Profile"
    static let moveToTrash = "Move to Trash..."
    static let moveToTrashConfirm = "Move to Trash"
    static let duplicateProfile = "Duplicate Profile..."
    static let importProfile = "Import Profile..."
    static let showProfiles = "Show Profiles"
    static let showArchived = "Show archived"
    static let settings = "Settings..."
    static let healthCheck = "Health Check"
    static let setupGuideTitle = "Setup guide"
    static let showSetupGuide = "Setup guide"
    static let hideSetupGuide = "Dismiss guide"
    static let copyMCPServers = "Copy MCP Servers From..."
    static let copyDiagnostics = "Copy Diagnostics"
    static let help = "Help"
    static let checkForUpdates = "Check for Updates..."
    static let checkingForUpdates = "Checking for Updates..."
    static let launchAtLogin = "Launch at Login"
    static let openLoginItemsSettings = "Open Login Items Settings"
    static let openWhenStarts = "Open when POLR Switch starts"
    static let relaunchToApplyIcon = "Relaunch to apply icon"
    static let relaunchAndUpdate = "Relaunch & Update"
    static let updateAll = "Update All"
    static let updatingAll = "Updating All..."
    static let updateAvailable = "Update Available"
    static let laterSnooze = "Later"
    static let locateClaude = "Locate Claude.app..."
    static let resetClaudePath = "Use Default Claude.app"
    static let installClaudeDesktop = "Install Claude Desktop"
    static let recheck = "Recheck"
    static let retry = "Retry"
    static let retryStartup = "Retry Startup"
    static let restoreBackup = "Restore Backup"
    static let signInRelay = "Sign-In Relay"
    static let relayActive = "Sign-In Relay Active"
    static let disarmRelay = "Disarm Sign-In Relay"
    static let refreshStatus = "Refresh Status"
    static let openAll = "Open All"
    static let quitAll = "Quit All"
    static let quitProfilesWithApp = "Quit Profiles with POLR Switch"
    static let showActiveProfileInMenuBar = "Show Active Profile in Menu Bar"
    static let installCLI = "Install Command Line Tool..."
    static let uninstallApp = "Uninstall POLR Switch..."
    static let moveProfileUp = "Move Profile Up"
    static let moveProfileDown = "Move Profile Down"
    static let searchProfiles = "Filter profiles"
    static let runningOnly = "Running"
    static let clearFilters = "Clear Filters"
    static let actionsMenu = "Actions"
    static let moreActions = "More"
    static let claudeCodeIsolationTitle = "Claude Code Isolation"
    static let claudeCodeSharedLabel = "Shared (~/.claude)"
    static let claudeCodeIsolatedLabel = "Isolated per profile"
    static let notificationRouting = "Notification Routing"
    static let usageHeading = "Session & Activity"
    static let usageDisclaimer = "Local session activity only — does not query Anthropic billing or plan quota."
    static let mainProfileSubtitle = "Main Claude"
    static let separateProfileSubtitle = "Separate login"
    static let mainIconLockedNote = "Main keeps your installed Claude.app unchanged. Custom icons apply to separate profiles."
    static let launcherNote = "Exported launchers update automatically when you edit a profile. Quit and reopen a running profile to refresh its Dock icon."
    static let helpURL = URL(string: "https://github.com/polrai-bg/polr-switch/blob/main/docs/INSTALL.md")!
    static let claudeDownloadURL = URL(string: "https://claude.ai/download")!

    static func runningCountChip(online: Int, total: Int) -> String {
        "\(online) / \(total) running"
    }

    static func primaryActionLabel(running: Bool, opening: Bool) -> String {
        if opening { return openingClaude }
        return running ? focusClaude : openClaude
    }

    static func menuBarOpenLabel(name: String, running: Bool, opening: Bool) -> String {
        if opening { return "Opening \(name)..." }
        return "\(running ? "Focus" : "Open") \(name)"
    }

    static func menuBarQuitLabel(name: String, quitting: Bool) -> String {
        quitting ? "Quitting \(name)..." : "Quit \(name)"
    }

    static func menuBarActiveProfileLabel(_ name: String, maxLength: Int = 18) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength > 1 else { return trimmed }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }

    static func moreBannersLabel(_ hiddenCount: Int) -> String {
        "+\(hiddenCount) more"
    }

    static func statusChip(for state: CoreState) -> String {
        switch state {
        case .online: return "Running"
        case .offline: return "Closed"
        case .opening: return "Opening"
        case .quitting: return "Quitting"
        case .updating: return "Updating"
        case .exporting: return "Exporting"
        case .archived: return "Archived"
        }
    }

    static func statusLine(for state: CoreState) -> String {
        switch state {
        case .online: return "Claude is running"
        case .offline: return "Claude is closed"
        case .opening: return "Opening Claude..."
        case .quitting: return "Quitting Claude..."
        case .updating: return "Updating Claude..."
        case .exporting: return "Creating launcher..."
        case .archived: return "Archived"
        }
    }

    static func accessibilityStatus(for state: CoreState) -> String {
        switch state {
        case .online: return "Status: Running"
        case .offline: return "Status: Closed"
        case .opening: return "Status: Opening Claude"
        case .quitting: return "Status: Quitting Claude"
        case .updating: return "Status: Updating Claude"
        case .exporting: return "Status: Creating launcher"
        case .archived: return "Status: Archived"
        }
    }

    static var allStrings: [String] {
        [
            brandTitle, profilesHeading, newProfile, editProfile,
            openClaude, focusClaude, openingClaude, quitClaude, quittingClaude,
            updatingClaude, relaunchingClaude,
            createLauncher, creatingLauncher, showDataFolder, archiveAction,
            archiveProfileConfirm, quitAndArchive, restoreProfile, moveToTrash,
            moveToTrashConfirm, duplicateProfile, importProfile,
            showProfiles, showArchived, settings, healthCheck,
            setupGuideTitle, showSetupGuide, hideSetupGuide, copyMCPServers,
            copyDiagnostics, help, checkForUpdates, checkingForUpdates,
            launchAtLogin, openLoginItemsSettings, openWhenStarts, relaunchToApplyIcon,
            relaunchAndUpdate, updateAll, updatingAll, updateAvailable, laterSnooze,
            locateClaude, resetClaudePath, installClaudeDesktop, recheck,
            retry, retryStartup, restoreBackup, signInRelay, relayActive, disarmRelay,
            refreshStatus, openAll, quitAll, quitProfilesWithApp,
            showActiveProfileInMenuBar, installCLI, uninstallApp,
            moveProfileUp, moveProfileDown, searchProfiles, runningOnly,
            clearFilters, actionsMenu, moreActions,
            claudeCodeIsolationTitle, claudeCodeSharedLabel, claudeCodeIsolatedLabel,
            notificationRouting, usageHeading, usageDisclaimer,
            mainProfileSubtitle, separateProfileSubtitle,
            mainIconLockedNote, launcherNote
        ] + CoreState.allCases.flatMap { [$0.chip, $0.statusLine, $0.accessibilityStatusLabel] }
    }
}
