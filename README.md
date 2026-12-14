# RelayTab

Switch between individual windows on macOS, even when several belong to the same app. Search by window title or app name, and choose icons, titles, or thumbnails.

**[Download RelayTab for Mac](https://github.com/jimbo23/relay-tab/releases/latest/download/RelayTab.zip)** · macOS 13 or later · Apple silicon and Intel

## Set up RelayTab like the maintainer

Paste this prompt into an AI agent that can operate your Mac:

```text
Follow https://github.com/jimbo23/relay-tab/blob/main/AGENTS.md to set up RelayTab like the maintainer. Back up my current settings first.
```

The [agent instructions](AGENTS.md) cover installation, permissions, the reference preset, launch at login, and how to verify or undo the setup. You approve Accessibility yourself. This profile uses medium app icons and window titles, so it doesn't need Screen Recording.

### What the preset does

- **Command + Tab** cycles through windows across apps, screens, and Spaces, most recently focused first.
- **Option + grave accent (&#96;)** cycles through windows of the active app.
- Hold **Shift** to go backward. Release the modifier to focus the selected window.
- Press **S** while switching to search. Press **Escape** to leave search, then again to cancel switching.
- The 13 exception rules hide Warp and Slidepad from the all-apps list and let supported full-screen remote desktops handle their own shortcuts.

## Set up manually

If RelayTab is already installed, skip the installation step. Otherwise, unzip the [Mac download](https://github.com/jimbo23/relay-tab/releases/latest/download/RelayTab.zip) and move `RelayTab.app` to Applications, or use Homebrew:

```sh
brew tap jimbo23/relay-tab https://github.com/jimbo23/relay-tab
brew install --cask jimbo23/relay-tab/relaytab
```

1. Quit any other switcher using the same shortcuts. Open RelayTab and grant **Accessibility** under **System Settings → Privacy & Security**. Version 2.0.0 is ad-hoc signed, not notarized by Apple. If macOS blocks it, review the [release instructions and checksum](https://github.com/jimbo23/relay-tab/releases/latest) before proceeding.
2. [Download the reference preset](https://raw.githubusercontent.com/jimbo23/relay-tab/main/presets/Reference.plist). If your browser displays XML, save it as `Reference.plist`.
3. Open the RelayTab menu bar icon → **Settings → General → Export settings…**. Keep the backup private. **Import replaces your shortcuts, appearance, filters, and exceptions.**
4. Choose **Import settings…** and select `Reference.plist`. Enable **Launch at Login** in the menu bar if desired. Check for **Ready to switch**, then try both shortcuts.

To undo the change, import your backup and restore your previous login settings.

## License

RelayTab is an independent [GPLv3](COPYING) project built with Rust and AppKit. It includes code and translations from AltTab for macOS. See [NOTICE](NOTICE) for attribution.
