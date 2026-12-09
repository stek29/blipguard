cask "blipguard" do
  version "0.1.0"
  sha256 "94b38da4c796a57541a5bb45dc4736b1468b6663352a3f167320058830fdfbce"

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

  uninstall launchctl: "io.github.stek29.blipguard.helper",
            quit:      "io.github.stek29.blipguard",
            script:    {
              executable: "/usr/bin/pmset",
              args:       ["-a", "disablesleep", "0"],
              sudo:       true,
            },
            delete:    [
              "/Library/LaunchDaemons/io.github.stek29.blipguard.helper.plist",
              "/Library/PrivilegedHelperTools/io.github.stek29.blipguard.helper",
            ]

  zap trash: [
    "/Library/Application Support/BlipGuard",
    "~/Library/LaunchAgents/io.github.stek29.blipguard.plist",
  ]
end
