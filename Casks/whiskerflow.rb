cask "whiskerflow" do
  version "2.2.0"
  sha256 "0e88523d207d776bf7ccfec176ba69b40fa175224e86069de7d74787a53fcee9"

  url "https://github.com/jw29247/WhiskerFlow/releases/download/v#{version}/WhiskerFlow-#{version}.dmg"
  name "WhiskerFlow"
  desc "That Works internal push-to-talk dictation (requires an Atlas account)"
  homepage "https://github.com/jw29247/WhiskerFlow"

  depends_on macos: :tahoe
  # FluidAudio (the default Parakeet engine) does not build for x86_64 yet.
  depends_on arch: :arm64

  app "WhiskerFlow.app"

  caveats <<~EOS
    WhiskerFlow is That Works' internal tool. Sign in with a That Works Atlas
    account before it will dictate. Privacy:
    https://github.com/jw29247/WhiskerFlow/blob/main/PRIVACY.md

    WhiskerFlow needs Microphone and Accessibility permissions to record and
    paste at your cursor. Grant them in System Settings > Privacy & Security.

    The first transcription may prepare or download the on-device speech model.
    To stay fully offline, switch the engine to "Apple Speech (built-in)" in
    Settings.
  EOS
end
