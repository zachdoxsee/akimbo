#!/bin/bash
# Removes Akimbo: its apps, Dock icons, shell lines and signing certificate.
# Asks before touching any account data. Claude.app and your normal Claude
# account are never touched.

set -uo pipefail
cd "$(dirname "$0")"
AKIMBO_HOME="${AKIMBO_HOME:-$HOME/Library/Application Support/Akimbo}"
APPS="$HOME/Applications/Akimbo"
ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"

ask() { local a=""; read -r -p "$1 (y/n) [$2]: " a </dev/tty || true; [[ "${a:-$2}" =~ ^[Yy] ]]; }

echo "This removes Akimbo from your Mac."
ask "Continue?" N || exit 0

# Quit Akimbo and its helper. Profile Claudes keep running until you quit them.
osascript -e 'quit app id "local.akimbo.app"' 2>/dev/null || true
pkill -f "$APPS/Akimbo Sign-in Helper.app" 2>/dev/null || true

# Dock: drop every icon that points into ~/Applications/Akimbo.
defaults export com.apple.dock - | python3 -I -c '
import plistlib, sys, urllib.parse
root = sys.argv[1].rstrip("/") + "/"
d = plistlib.loads(sys.stdin.buffer.read())
def keep(t):
    u = t.get("tile-data", {}).get("file-data", {}).get("_CFURLString", "")
    return not urllib.parse.unquote(u).replace("file://", "").startswith(root)
d["persistent-apps"] = [t for t in d.get("persistent-apps", []) if keep(t)]
sys.stdout.buffer.write(plistlib.dumps(d))' "$APPS" | defaults import com.apple.dock - && killall Dock

rm -rf "$APPS"
defaults delete local.akimbo.app >/dev/null 2>&1 || true

# Shell lines added by Akimbo.
if [[ -f "$ZSHRC" ]]; then
  sed -i '' -e '/# akimbo$/d' -e '/# akimbo-path$/d' "$ZSHRC"
fi
[[ -L "$HOME/.local/bin/akimbo" ]] && rm -f "$HOME/.local/bin/akimbo"

# Signing certificate.
security delete-identity -c "Akimbo Local Signing" >/dev/null 2>&1 && echo "Removed the signing certificate."
tccutil reset ScreenCapture local.akimbo.app >/dev/null 2>&1 || true

# Account data: sign-ins, chats cache and settings for each extra account.
if [[ -d "$AKIMBO_HOME" ]]; then
  echo
  echo "Your extra accounts' data is in: $AKIMBO_HOME"
  echo "(Folders you brought in from elsewhere are never deleted.)"
  if ask "Move it to the Trash?" N; then
    osascript -e 'on run a
      tell application "Finder" to delete (POSIX file (item 1 of a) as alias)
    end run' "$AKIMBO_HOME" >/dev/null && echo "Moved to the Trash."
  else
    echo "Kept."
  fi
fi

rm -rf "$HOME/Library/Logs/Akimbo"
echo
echo "Akimbo is removed. Open Claude once so it takes back claude:// links."
echo "You can delete this folder now."
