import Foundation

/// Reads Info.plist from disk. Bundle caches it for the life of the process, which hides app updates.
func bundleInfo(_ app: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
}

struct AppMetadata: Sendable {
    private let info: [String: String]
    let launcherProtocol: Int?
    let name: String
    let executable: String
    let identifier: String
    let shortVersion: String
    let bundleVersion: String

    static var displayName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Profile manager" }
    static var displayVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development" }
    static var buildVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }

    init(info: [String: Any]) throws {
        var strings: [String: String] = [:]
        for key in ["CFBundleName", "CFBundleExecutable", "CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"] {
            guard let value = info[key] as? String, !value.isEmpty else {
                throw ProfileError.message("The app bundle is missing \(key). Reinstall the profile manager.")
            }
            strings[key] = value
        }
        if let packageType = info["CFBundlePackageType"] as? String {
            strings["CFBundlePackageType"] = packageType
        }
        self.info = strings
        self.launcherProtocol = info["POLRLauncherProtocol"] as? Int
        name = strings["CFBundleName"]!
        executable = strings["CFBundleExecutable"]!
        identifier = strings["CFBundleIdentifier"]!
        shortVersion = strings["CFBundleShortVersionString"]!
        bundleVersion = strings["CFBundleVersion"]!
    }

    func launcherInfo(_ profile: Profile) -> [String: Any] {
        var result: [String: Any] = info
        if let launcherProtocol {
            result["POLRLauncherProtocol"] = launcherProtocol
        }
        result.removeValue(forKey: "CFBundleURLTypes")
        result["CFBundleIdentifier"] = "\(identifier).profile.\(profile.id.uuidString.lowercased())"
        result["CFBundleDisplayName"] = "\(name) \(profile.name)"
        result["LSUIElement"] = true
        result["ProfileID"] = profile.id.uuidString
        result["CFBundleIconFile"] = "Profile.icns"
        return result
    }
}
