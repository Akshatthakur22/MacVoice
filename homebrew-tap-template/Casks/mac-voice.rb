cask "mac-voice" do
  version "1.0.0"
  sha256 "70ae9e237ac1ed20eabcfc0816fbc789f888aedf881bc60d8fd98c4a4fcefab8"

  url "https://github.com/Akshatthakur22/MacVoice/releases/download/v#{version}/MacVoice.zip"
  name "MacVoice"
  desc "Local, on-device voice dictation that types with real keystrokes"
  homepage "https://github.com/Akshatthakur22/MacVoice"

  # :tahoe = macOS 26, matching Resources/VoiceTypingApp-Info.plist's
  # LSMinimumSystemVersion. Confirmed against a real Homebrew install
  # (7.0.17): the plain symbol form is required now - the ">= :tahoe"
  # string-comparison form that used to exist is deprecated and warns.
  # The app itself already refuses to launch below macOS 26 with a clear
  # message either way, so this is a nicer pre-flight check, not the only
  # safety net.
  depends_on macos: :tahoe
  depends_on arch: :arm64 # Apple Silicon only - see README

  app "MacVoice.app"

  # MacVoice isn't signed with a paid Apple Developer ID yet (ad-hoc signed
  # only - see scripts/release.sh), so without this, macOS would block first
  # launch with an unresolvable "Not Opened" dialog (only Done/Move to Bin,
  # no override) for every installer. Homebrew already verifies this exact
  # file against the `sha256` above before extracting it, so this trades
  # Apple's separate notarization malware scan - which never runs on this
  # build either way - for a launch that just works. Remove this once
  # MacVoice ships with a real Developer ID + notarization (doc/RELEASING.md).
  postflight_steps do
    run "/usr/bin/xattr", args: ["-cr", "{{appdir}}/MacVoice.app"]
  end

  zap trash: [
    "~/Library/Preferences/com.typer.voicetyping.plist",
    "~/Library/Saved Application State/com.typer.voicetyping.savedState",
    "~/Library/Caches/com.typer.voicetyping",
  ]

  livecheck do
    url :url
    strategy :github_latest
  end

  caveats <<~EOS
    Permissions (System Settings → Privacy & Security):
      - Microphone
      - Accessibility
    You may need to re-grant these after upgrading.
  EOS
end
