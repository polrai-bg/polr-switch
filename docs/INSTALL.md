# Install the Mac preview

## Requirements

- An Apple Silicon Mac (M1 or later) running macOS 15 or later.
- Claude Desktop already installed at `/Applications/Claude.app`.
- A normal local APFS volume for the app's profile storage.

## Install

### Option 1: Homebrew Cask

```sh
brew install --cask polrai-bg/polr-switch/polr-switch
```

To upgrade later:

```sh
brew upgrade --cask polr-switch
```

Homebrew automatically links the bundled `polr-switch` CLI onto your `PATH`. If you installed via direct download, you can also link the CLI from the app menu (**POLR Switch > Install Command Line Tool…**).

### Option 2: Direct download

1. On the GitHub release page, open **Assets** and download the file ending in `macOS-arm64.zip`. The **Source code** downloads are for developers.
2. Double-click the ZIP in Finder to extract the app.
3. Drag the extracted app into your Applications folder and open it.
4. Personal / Main opens your normal Claude account. Open Work or add another profile, then sign in to that account.

No Xcode, Terminal build, API key, or separate server is required to run the downloaded app. Claude accounts, subscriptions, and feature availability are handled by Claude.

## Signing and notarization

Tagged releases built with Developer ID signing credentials are notarized and stapled by Apple so they open directly under macOS Gatekeeper. Local builds produced by `bash build.sh` without signing environment variables are ad-hoc signed; if you open a local ad-hoc build on another Mac, visit **System Settings > Privacy & Security** and use **Open Anyway** ([Apple's guidance on safely opening Mac apps](https://support.apple.com/en-us/102445)).

## Optional checksum verification

Each release includes a `.sha256` file beside the ZIP. Download both into the same folder, then run `shasum -a 256 -c` followed by the checksum filename from that folder. A matching checksum confirms the ZIP matches the published artifact; it is not an independent security review.

## Updating and removing

POLR Switch includes a built-in GitHub Releases updater in the menu bar (`Updates: Automatic / Ask First / Off`) that verifies SHA-256 checksums and code signatures before replacing the app bundle, and automatically refreshes older exported Dock launchers on startup. Existing profiles remain in `~/Library/Application Support/Claude Profiles/`. Your regular Claude account stays in Claude's original storage.

After updating from 0.2.x, open the manager and choose **Update launchers** if it appears. Launchers need POLR Switch to stay installed.

Removing the manager or a generated launcher does not erase account data. Archiving a profile also preserves its files.

## Preview limits

Intel Macs are not supported by this download. Browser and MCP integrations, real Claude updater restarts, and a clean second-Mac installation have not been validated. Separate accounts are not separate macOS security boundaries. Check the account shown inside Claude before granting access to work files.
