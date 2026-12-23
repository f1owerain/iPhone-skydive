<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# Developer Mode discovery check

Use an unlocked physical iPhone with English system language, Wi-Fi on,
Developer Mode already enabled, and a working Shadowrocket route with no saved pairing. Start
with Settings at the top level. Stop other Skydive pairing sessions.

From this directory, with the app already installed, run

```sh
xcodegen generate
xcodebuild -project DiscoveryCheck.xcodeproj -scheme PhoneChecks \
  -destination "platform=iOS,id=$DEVICE_ID" -parallel-testing-enabled NO \
  PROBE_TEAM="$TEAM_ID" PROBE_BUNDLE_ID="$APP_BUNDLE_ID" test
```

The test allows local network access, retries discovery, checks for the
pairing row in Settings, cancels, and checks withdrawal. It never toggles
Developer Mode, taps the pairing row, or accepts VPN permission. Enable the external route before running the test.

## First-run UI check

On a fresh install, `testFirstRunBeforeVPN` checks that the connection
instructions precede Developer Mode and pairing, including after reopening.
To run just this check in Simulator, use the command above with
`-destination "platform=iOS Simulator,id=$SIMULATOR_ID"` and
`-only-testing:PhoneChecks/DiscoveryTests/testFirstRunBeforeVPN`.
The simulator test checks the UI only. Run `testMissingSettingRetriesAndShowsNetworkHelp`
with a Debug simulator build to simulate VPN approval and check the inline retry, network checks before the optional Mac fallback, and return to setup.
Run `testDiscoveryDenialOffersSettingsWithoutManualExpansion` to verify the
simulated denial opens help with a shortcut to app settings. No simulator
test verifies that iOS shows the switch.

## Separate first-use test

Xcode UI testing requires Developer Mode. To test the hidden switch, use
a TestFlight build on an iPhone that has never paired with a development
computer. Verify the switch is absent first. Follow the [setup guide](../../Docs/setup.md)
and record whether the switch appears after VPN setup. After the user
enables it and restarts, reopen Skydive, verify the tunnel reconnects and check that a new pairing code works. Record any
later developer image error separately. Keep passcodes and pairing data private.

## VPN choice

Run `testVPNChoice` on a Debug simulator. It injects a possible conflict,
checks the optional provider help, cancels, then retries and chooses Connect
and continue. The simulated VPN skips network downloads. The simulated Local Network denial marks the next step.
No VPN profile changes in this test. On a physical iPhone, check ordinary
Wi-Fi and cellular for false prompts, verify a compatible route stays active,
and verify Cancel and dismissal leave an incompatible test VPN connected.
Only test switching on a device where interrupting the VPN is acceptable.
