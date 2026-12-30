#!/bin/bash
# Minimal CI helper: launch the built app with fake profiles and capture List and Cards windows.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/POLR Switch.app"
OUT="${1:-$ROOT/screenshots}"
STORE="$HOME/Library/Application Support/Claude Profiles"
mkdir -p "$OUT" "$STORE"

# Obviously fake fixture names only.
cat > "$STORE/profiles.json" <<'JSON'
{
  "version": 2,
  "profiles": [
    {"id": "11111111-1111-4111-8111-111111111111", "name": "Main", "color": "Blue", "archived": false, "usesDefaultProfile": true},
    {"id": "22222222-2222-4222-8222-222222222222", "name": "Work", "color": "Orange", "archived": false},
    {"id": "33333333-3333-4333-8333-333333333333", "name": "Client Demo", "color": "Green", "archived": false}
  ]
}
JSON
chmod 600 "$STORE/profiles.json"

defaults write -g AppleInterfaceStyle Dark || true
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' >/dev/null 2>&1 || true
defaults write com.polrai.claudeprofiles setupGuideDismissed -bool false
defaults write com.polrai.claudeprofiles setupGuideExpanded -bool false

window_id() {
  swift -e 'import CoreGraphics
let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for window in info {
  let owner = window[kCGWindowOwnerName as String] as? String ?? ""
  let name = window[kCGWindowName as String] as? String ?? ""
  let layer = window[kCGWindowLayer as String] as? Int ?? -1
  if owner == "POLR Switch" && layer == 0, let id = window[kCGWindowNumber as String] as? Int {
    print(id)
    break
  }
}
'
}

capture_view() {
  local mode="$1"
  local dest="$2"
  defaults write com.polrai.claudeprofiles ProfileViewMode "$mode"
  killall POLRSwitch >/dev/null 2>&1 || true
  sleep 1
  open -n "$APP" --args -AppleInterfaceStyle Dark
  for _ in $(seq 1 20); do
    if pgrep -x POLRSwitch >/dev/null; then break; fi
    sleep 0.5
  done
  sleep 3
  osascript <<'APPLESCRIPT' || true
tell application "System Events"
  tell process "POLRSwitch"
    set frontmost to true
    if (count of windows) > 0 then
      set position of window 1 to {12, 28}
      set size of window 1 to {1000, 736}
    end if
  end tell
end tell
APPLESCRIPT
  sleep 1
  local wid
  wid="$(window_id || true)"
  if [[ -n "${wid}" ]]; then
    screencapture -x -l "$wid" "$dest"
  else
    screencapture -x "$dest"
  fi
  osascript <<'APPLESCRIPT' || true
tell application "System Events"
  tell process "POLRSwitch"
    set frontmost to true
    click at {720, 520}
    key code 121
  end tell
end tell
APPLESCRIPT
  sleep 0.6
  if [[ -n "${wid}" ]]; then
    screencapture -x -l "$wid" "${dest%.png}-scrolled.png"
  fi
  killall POLRSwitch >/dev/null 2>&1 || true
}

capture_view list "$OUT/list-dark.png"
capture_view cards "$OUT/cards-dark.png"
ls -l "$OUT"
