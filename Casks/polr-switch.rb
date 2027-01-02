cask "polr-switch" do
  version "0.3.0"
  sha256 "dd4a078956ead8aa20c531bac57fbd363de933db9e5c57dbb44135a9fe82b323"

  url "https://github.com/polrai-bg/polr-switch/releases/download/v#{version}/POLR-Switch-#{version}-macOS-arm64.zip"
  name "POLR Switch"
  desc "Native Mac launcher for managing multiple isolated Claude Desktop accounts"
  homepage "https://github.com/polrai-bg/polr-switch"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "POLR Switch.app"
  binary "#{appdir}/POLR Switch.app/Contents/MacOS/polr-switch"

  uninstall quit: "com.polrai.claudeprofiles"

  zap trash: [
    "~/Library/Preferences/com.polrai.claudeprofiles.plist",
  ]

  caveats <<~EOS
    Profile data and logins are kept in ~/Library/Application Support/Claude Profiles/
    and are not removed when uninstalling POLR Switch.
  EOS
end
