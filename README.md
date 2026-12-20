# Akimbo

Run more than one Claude desktop account on your Mac at the same time, say Work and Personal, each signed in on its own.

- **One Dock icon.** Click Akimbo to see every account as a live preview, then click one to work in it.
- **⌥Tab** flips between your Claude accounts. **⌥Esc** shows or hides the overview.
- **Signs in properly.** Google sign-in comes back to the window that asked for it.
- **Light.** About 1% CPU with the overview hidden, and nothing extra running in the background.
- **Local only.** Nothing is sent anywhere. Claude.app itself is never modified.

## Install

You need macOS 14 or newer and the [Claude desktop app](https://claude.ai/download).

```bash
git clone https://github.com/zachdoxsee/akimbo.git ~/Akimbo
cd ~/Akimbo
./install.sh
```

The installer asks a few questions (names for your accounts, whether to set up signing) and builds Akimbo on your Mac. If Apple's command line tools aren't installed yet, it opens their installer first; run `./install.sh` again when that finishes.

Then:

1. Click **Akimbo** in the Dock and open your new account. Sign in as usual.
2. For live previews, click **Show live views** and allow Screen Recording when macOS asks.

Keep the folder you cloned into: Akimbo runs from it.

## How it works

Each extra account is the normal Claude app started with its own data folder (`--user-data-dir`), so sign-ins, chats and settings stay separate. Your existing Claude stays your first account, unchanged.

| Piece | Where |
| --- | --- |
| Akimbo app and per-account launchers | `~/Applications/Akimbo/` |
| Account data | `~/Library/Application Support/Akimbo/<name>/` |
| Logs | `~/Library/Logs/Akimbo/` |

- **Sign-in helper.** While an extra account is open, a small invisible helper holds `claude://` links. That makes each Claude use its own in-app Google sign-in sheet, and passes any stray link to the Claude you used last. When no extra account is open, it hands the links back to Claude and quits.
- **Live previews** use ScreenCaptureKit at 2 frames a second while the overview is in front, and slower when it's behind. They stop entirely when the overview is hidden.
- **Signing.** The installer can make a private, code-signing-only certificate ("Akimbo Local Signing") in your login keychain, so macOS remembers the Screen Recording permission when Akimbo updates. It never leaves your Mac.

## Command line

```
akimbo add <name>           add an account
akimbo add <name> --data-dir PATH
                            bring in a Claude data folder you already use
akimbo list                 show accounts
akimbo rename <old> <new>
akimbo delete <name>        remove an account (its data goes to the Trash)
akimbo cli <name>           separate Claude Code setup + alias, e.g. claude-work
akimbo app                  rebuild the Akimbo app
```

Run `akimbo` with no arguments for everything.

## Usage limits

Akimbo shows each account's remaining usage only from Claude Code's documented status line data (`akimbo cli <name>` sets it up). It doesn't scrape or call private APIs.

## Uninstall

```bash
./uninstall.sh
```

This removes the apps, Dock icons, shell lines and certificate. It asks before trashing any account data, and never touches a data folder you brought in from elsewhere.

## License

MIT. See [LICENSE](LICENSE).
