cask "polr-switch" do
  version "0.2.2"
  sha256 :no_check

  url "https://github.com/polrai-bg/polr-switch/releases/download/v#{version}/POLR-Switch-#{version}-macOS-arm64.zip"
  name "POLR Switch"
  desc "Native Mac launcher for managing multiple isolated Claude Desktop accounts"
  homepage "https://github.com/polrai-bg/polr-switch"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "POLR Switch.app"
  binary "#{appdir}/POLR Switch.app/Contents/MacOS/polr-switch"

  zap trash: [
    "~/Library/Preferences/com.polrai.claudeprofiles.plist",
  ]

  caveats <<~EOS
    Profile data and logins are kept in ~/Library/Application Support/Claude Profiles/
    and are not removed when uninstalling POLR Switch.
  EOS
end
