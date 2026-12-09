cask "blipguard" do
  version "0.1.2"
  sha256 "22ec159147a69e070ee502f8ed537f86a83fae5011427b2a817aa70ceef507e8"

  url "https://github.com/stek29/blipguard/releases/download/v#{version}/BlipGuard-#{version}.zip"
  name "BlipGuard"
  desc "Keeps a closed-lid MacBook awake through brief charger power blips"
  homepage "https://github.com/stek29/blipguard"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "BlipGuard.app"

  # The app is not signed with a Developer ID; drop the download quarantine so it can be opened.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/BlipGuard.app"]
  end

  # launchctl: boots out the root helper (system domain, via sudo) and the "Open at login" agent
  # (user domain), deleting their plists. Note that `brew upgrade` runs this too; the new app
  # then offers to reinstall the helper.
  uninstall launchctl: [
              "rocks.stek29.blipguard",
              "rocks.stek29.blipguard.helper",
            ],
            quit:      "rocks.stek29.blipguard",
            script:    {
              executable: "/usr/bin/pmset",
              args:       ["-a", "disablesleep", "0"],
              sudo:       true,
            },
            delete:    [
              "/Library/LaunchDaemons/rocks.stek29.blipguard.helper.plist",
              "/Library/PrivilegedHelperTools/rocks.stek29.blipguard.helper",
            ]

  # Helper config is root-owned, so delete (sudo) rather than trash.
  zap delete: "/Library/Application Support/BlipGuard"
end
