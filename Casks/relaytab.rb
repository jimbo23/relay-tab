cask "relaytab" do
  version "2.0.0"
  sha256 "354c55d0088e72ca03309ebd8cf01f54a53e1ba2b420075c544c0dd78a3c42a1"

  url "https://github.com/jimbo23/relay-tab/releases/download/v#{version}/RelayTab.zip"
  name "RelayTab"
  desc "Window switcher with keyboard search and per-shortcut filters"
  homepage "https://github.com/jimbo23/relay-tab"

  depends_on macos: :ventura

  app "RelayTab.app"

  zap trash: "~/Library/Preferences/dev.relaytab.switcher.plist"

  caveats <<~EOS
    RelayTab is ad-hoc signed, not notarized by Apple. If macOS blocks the
    first launch, review the app in System Settings > Privacy & Security.
    Grant Accessibility for window switching. Screen Recording is optional
    and only needed for thumbnails and window previews.
  EOS
end
