# Set up RelayTab like the maintainer

Run this only when the user asks to install RelayTab or apply this setup. Reading the repo or working on its code is not consent to change a Mac.

**Prompt to share:** “Follow https://github.com/jimbo23/relay-tab/blob/main/AGENTS.md to set up RelayTab like the maintainer. Back up my current settings first.”

## Install or reuse RelayTab

1. Check for macOS 13 or later. Reuse an existing RelayTab 2 installation in `/Applications` or `~/Applications`. Do not install a second copy.
2. For a new install with Homebrew, use this repo as the tap:

   ```sh
   brew tap jimbo23/relay-tab https://github.com/jimbo23/relay-tab
   brew install --cask jimbo23/relay-tab/relaytab
   ```

   Without Homebrew, use [the latest release](https://github.com/jimbo23/relay-tab/releases/latest). Download `RelayTab.zip` and its `.sha256` file, run `shasum -a 256 -c RelayTab.zip.sha256` in the download folder, unzip, and move `RelayTab.app` to Applications.
3. If AltTab is running, ask before quitting it or disabling its startup setting. Do not uninstall it. Open the installed RelayTab. The 2.0.0 build is ad-hoc signed, not notarized. If macOS blocks it, let the user review **Privacy & Security → Open Anyway** for this app. Never disable Gatekeeper or remove quarantine.
4. Have the user enable **Privacy & Security → Accessibility → RelayTab**. Do not request Screen Recording for this setup. If permission is stale after an upgrade, have the user remove and re-add the installed app in Accessibility. Do not reset other permissions.

## Apply the reference setup

Use [presets/Reference.plist](presets/Reference.plist) from this repo or [download the raw preset](https://raw.githubusercontent.com/jimbo23/relay-tab/main/presets/Reference.plist). Run `plutil -lint` on the local file. If you cannot operate the Mac UI, guide the user through these steps and wait for confirmation.

1. Open the RelayTab menu bar icon → **Settings… → General**. After first launch, RelayTab may have imported the user's AltTab preferences. Use **Export settings…** to save a private backup outside the repo. Record the current login settings separately.
2. Explain that importing **replaces** RelayTab shortcuts, appearance, filters and exceptions, rather than merging them. Apply it only if the user requested this profile. Choose **Import settings…** and select `Reference.plist`, not **Import AltTab settings…**.
3. Enable **Launch at Login** in the RelayTab menu if unchecked. If macOS requests approval, have the user approve RelayTab under Login Items. Avoid enabling two switchers at login.

## Check the result

- The menu says **Ready to switch** and **Launch at Login** is checked. The menu bar icon uses the accent color.
- Hold **Command** and press **Tab**. Expect medium app icons with window titles, not thumbnails. Windows appear individually, most recently focused first, across all screens and Spaces. Release Command to focus the selection.
- With two windows of the same app open, **Option + grave accent** cycles only that app. **Shift** goes back. While switching, press **S** to search by title, then **Escape** to leave search and **Escape** again to cancel.
- **Settings → Exceptions** has 13 rules. Warp and Slidepad are hidden from the all-apps list. Preview and background capture are off.

Report which checks passed and which need the user's action. To undo the setup, import the private backup and restore the previous login settings. Never upload the backup.
