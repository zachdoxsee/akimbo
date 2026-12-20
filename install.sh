#!/bin/bash
# Akimbo installer: run two (or more) Claude desktop accounts side by side.
#
#   ./install.sh          asks a few questions
#   ./install.sh --yes    takes the defaults (Personal + Work)
#
# Everything stays on this Mac. Claude.app itself is never changed.

set -euo pipefail
cd "$(dirname "$0")"
HERE="$(pwd -P)"
AKIMBO="$HERE/akimbo"
AKIMBO_HOME="${AKIMBO_HOME:-$HOME/Library/Application Support/Akimbo}"
YES=0; [[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && YES=1

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
step() { printf '\n\033[1m→ %s\033[0m\n' "$*"; }
fail() { printf '\n\033[31m%s\033[0m\n' "$*" >&2; exit 1; }
ask()  {  # ask "Question" default -> echoes answer
  local a=""
  if [[ $YES -eq 0 ]]; then read -r -p "$1 [$2]: " a </dev/tty || true; fi
  echo "${a:-$2}"
}
yesno() {  # yesno "Question" Y|N
  local a; a="$(ask "$1 (y/n)" "$2")"
  [[ "$a" =~ ^[Yy] ]]
}

bold "Akimbo: more than one Claude account, side by side"

# --- checks -------------------------------------------------------------------
step "Checking your Mac"
major="$(sw_vers -productVersion | cut -d. -f1)"
[[ "$major" -ge 14 ]] || fail "Akimbo needs macOS 14 (Sonoma) or newer."
[[ -d /Applications/Claude.app ]] || fail "Install the Claude desktop app first: https://claude.ai/download"
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Akimbo is built from source on your Mac, which needs Apple's free command line tools."
  xcode-select --install 2>/dev/null || true
  fail "Finish the install in the window that just opened, then run ./install.sh again."
fi
echo "macOS $(sw_vers -productVersion), Claude, and the command line tools: all good."

# --- signing ------------------------------------------------------------------
step "Signing"
echo "Live previews of each account need Screen Recording permission. macOS only"
echo "remembers that permission across Akimbo updates if Akimbo is signed. Akimbo can"
echo "make a private signing certificate in your login keychain for this. It never"
echo "leaves your Mac and only signs Akimbo's own apps."
if yesno "Make the certificate?" Y; then "$AKIMBO" cert; else echo "Skipped. You may need to re-allow Screen Recording after updates."; fi

# --- accounts -----------------------------------------------------------------
step "Accounts"
echo "Your normal Claude app stays your first account. Give it a name."
main="$(ask "Name for your normal Claude" "Personal")"
mkdir -p "$AKIMBO_HOME"
if [[ ! -f "$AKIMBO_HOME/.main.conf" ]]; then
  main="${main//[\'\"]/}"
  printf "NAME='%s'\nCOLOR=D97757\n" "$main" > "$AKIMBO_HOME/.main.conf"
fi

if ls "$AKIMBO_HOME/.profiles/"*.conf >/dev/null 2>&1; then
  echo "You already have Akimbo accounts: $(cd "$AKIMBO_HOME/.profiles" && ls *.conf | sed 's/\.conf$//' | paste -sd, - | sed 's/,/, /g')."
else
  second="$(ask "Name for your second account" "Work")"
  echo "Building..."
  "$AKIMBO" add "$second" --dock --no-open
fi

# --- the app ------------------------------------------------------------------
step "Building Akimbo"
"$AKIMBO" app

# --- shell command (optional) -------------------------------------------------
if [[ -z "${AKIMBO_SANDBOX:-}" ]] && [[ -d "$HOME/.local/bin" || $YES -eq 0 ]] && yesno "Add the 'akimbo' command to your terminal?" Y; then
  mkdir -p "$HOME/.local/bin"
  ln -sf "$AKIMBO" "$HOME/.local/bin/akimbo"
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) printf '\nexport PATH="$HOME/.local/bin:$PATH"  # akimbo-path\n' >> "${ZDOTDIR:-$HOME}/.zshrc"
       echo "Added ~/.local/bin to your PATH (open a new terminal to use it)." ;;
  esac
fi

[[ -n "${AKIMBO_SANDBOX:-}" ]] || open "${AKIMBO_LAUNCHER_DIR:-$HOME/Applications/Akimbo}/Akimbo.app"

step "Adding the usage plugin to Claude"
if command -v claude >/dev/null 2>&1; then
  claude plugin marketplace add "$HERE" >/dev/null 2>&1 || claude plugin marketplace update akimbo >/dev/null 2>&1 || true
  claude plugin install akimbo@akimbo >/dev/null 2>&1 && echo "Each session now reports its usage to Akimbo." \
    || echo "Couldn't add it. Later, run: claude plugin install akimbo@akimbo"
else
  echo "The claude command isn't on this Mac, so usage bars stay hidden. In the app: Plugins, Add marketplace, $HERE"
fi

bold ""
bold "Done. Akimbo is in your Dock."
cat <<EOF

  Click Akimbo in the Dock     see every account; click one to work in it
  ⌥Tab                         flip between your Claude accounts
  hold ⌥, press Tab             see every account; let go to switch
  ⌥Esc                         show or hide the Akimbo overview

  First time: open your new account from Akimbo and sign in as usual.
  For live previews, click "Show live views" in Akimbo and allow Screen Recording.

  Keep this folder ($HERE): Akimbo runs from it.
  To remove everything: ./uninstall.sh
EOF
