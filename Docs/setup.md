<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# Set up the iPhone demo

For the modified Skydive app with the embedded tunnel, see the [iPhone installation guide](部署到iPhone.md).

This page covers the released demo with an external tunnel and free-account
signing. For your own app, use [the embedded tunnel](embedded-tunnel.md) to bundle
the connection in your app's installation. Its host and extension require an
Apple Developer Program signing team.

## Requirements

The full-control demo requires a physical iPhone running iOS 27.0. Its native
runtime, pinned DeviceHub package and native framework build target iOS 27.
The standalone `CellUse` and `CellUseTunnel` packages declare iOS 17; an app using
the supplied native runtime uses the higher minimum. See
[version requirements](faq.md#why-does-the-native-runtime-require-ios-27).

### Check Developer Mode before pairing on iOS 27

Open **Settings → Phone control**. Allow the local VPN configuration and
Local Network access. First-time setup then starts discovery automatically. Open **Settings → Privacy & Security → Developer Mode** on the
device. If you choose to enable it, follow the system prompts. Return to
Skydive and tap **Continue** once it’s on.

If the switch is missing, expand **Developer Mode not showing?** to restart
discovery. Return to the main Settings screen and reopen **Privacy & Security**.
Skydive reports whether it can see its own service locally. Only you can
check whether the switch is visible and on. Discovery failures expand help automatically.
If a pairing attempt was in progress, start a new one when you resume setup.

Tap **Still missing?** to check **Settings → Wi-Fi** and **Settings →
Privacy & Security → Local Network → Skydive**, then retry on this device.
If the switch is still missing and you have a Mac, connect your device by cable to a
trusted Mac with Xcode installed. Choose **Xcode → Open Developer Tool →
Device Hub**, select your device and click **Pair** if shown. Reopen **Settings → Privacy &
Security** on your device and look for [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device).

Preparing developer services for screen and touch is a separate step.

### If Settings says the connection was invalidated

Return to Skydive. If it shows **Saving pairing**, let it finish. If the
attempt failed, tap **Retry pairing**. Switch back to Developer Mode and
select the name shown in Skydive again. iOS limits how long the app can stay active in the background.

If it happens again, check the support reference on the failure screen.
Keep your passcode and pairing information private.

### Initial device setup

1. Sign and install the demo using Xcode on a Mac, or the unsigned release IPA
   with a signing tool such as Sideloadly on Windows. Building from source uses
   Xcode 27. The external-tunnel demo supports free-account signing; renewal
   follows your signing tool's requirements.
2. Enable Developer Mode and grant local-network permission.
3. Pair the app with the phone. If prompted, choose **Prepare iPhone** or
   use Xcode as described below.
4. Configure LocalDevVPN for the released demo. For your own app, the
   [embedded tunnel](embedded-tunnel.md) replaces the separate VPN installation.

Pairing is saved for reconnection. Repeat preparation if a device update or
service-readiness check requires it; renew signing when required by your account.

### While an agent runs

- Keep the phone unlocked, Developer Mode enabled and the local tunnel active.
- For the reference demo, keep Wi-Fi enabled and portrait rotation locked.
- Use the tunnel's actual **Device IP**. The tested external configuration was
  Device IP `10.7.0.1/32`, Tunnel IP `10.7.1.1/32`.
- The native control loop runs on the iPhone without a connected computer.
  Internet access depends on the target apps and the model provider you choose.

LocalDevVPN is a separate app, not included in cell-use:
[App Store listing](https://apps.apple.com/us/app/localdevvpn/id6755608044).
The tunnel routes same-device developer-service traffic.
The current native transport explicitly requires Developer Mode.

## Install

Download `cell-use-demo-unsigned.ipa` and `SHA256SUMS` from a GitHub prerelease.
Compare the archive's SHA-256 with the published checksum before signing.
The IPA is unsigned and cannot be installed directly.

On Windows, install/trust the phone through Apple's device software, then use
[Sideloadly](https://sideloadly.io/) to sign/install the archive with your own
account. Follow its signing and device-trust prompts. Never share signing or
pairing credentials in a GitHub issue.

If signing changes the bundle identifier, the continued-processing task wildcard
must match the **final signed identifier**. The helper below edits a copy of the
unsigned archive's Info.plist before you sign it:

```sh
python3 Scripts/configure-background-identifier.py --help
```

Choose the final identifier in your signing tool, use that same identifier with
the helper, then sign the resulting archive. A mismatched wildcard prevents the
extended test from registering. Normal tests and the report expose this separately.
No personalized archive or Apple identifier is distributed with the release.

If building on Mac instead, copy `Config/Local.xcconfig.example` to
`Config/Local.xcconfig`, set your bundle identifier/team, run the build script,
and open `CellUseDemo.xcodeproj` to sign and run. Ensure the permitted background
task identifier in Info.plist matches your chosen bundle identifier plus `.probe.*`.

## Prepare developer services

After pairing, Skydive checks Developer Mode and the developer image on the
authenticated phone. If the image is absent and the phone supports Cryptex1
installation, tap **Prepare iPhone**. Keep the phone unlocked and the app open.
Allow about two minutes on Wi-Fi.

This experimental option downloads about 21 MB of Apple's iOS developer image
(27C47) from a pinned GitHub revision. If a download fails, Skydive tries
the same revision via jsDelivr. Neither host receives device identifiers.
The app verifies the size and SHA-256 of all five files before asking Apple
to personalize the image over HTTPS.
The Apple request includes device identifiers and a fresh nonce. The image
stays in memory during transfer. The phone verifies and installs the signed
image. Skydive checks the installed list and rediscovers screen and input
services before proceeding. Each attempt requires a tap for the selected phone.

Skydive never removes an existing image. If preparation stops, check the
step shown on screen. For download or signing problems, try another network.
For installation problems, keep the phone unlocked and tap Retry preparation.
This checks for an installed image first. You can also check again without
downloading. If the image is incompatible and you have a Mac, connect the
phone and open a version of Xcode that supports the phone's OS. Wait for
device preparation, then check again.

### Verifying changes

After running `Scripts/build-glide-pairing.sh`, run the transport tests with
`cargo test --manifest-path .build/glide-pairing/Rust/Cargo.toml --locked --lib`.
Append `download_and_parse -- --ignored` to check the live download without
contacting Apple or installing anything. For end-to-end verification use a
paired iOS 27 phone without an image. Confirm the prompt appears, cancel
once, retry, and verify a fresh screen frame and a tap in the reviewer demo.
Reconnect to confirm that preparation is skipped.

## Pair and connect

1. Open cell-use and tap **Pair this iPhone**. Allow local-network access.
2. Open Settings → Privacy & Security → Developer Mode and select the advertised
   cell-use host. Enter the code shown by the app/notification. Return promptly;
   ordinary background time during pairing is limited.
3. Enable LocalDevVPN. In cell-use select the local VPN route and enter its
   Device IP (without `/32` if the field expects an address). Keep port `49152`
   unless your setup specifies a different endpoint.
4. Wait for your paired device to become reachable, select it and tap **Connect**.
5. Confirm fresh screenshots and input readiness before arming a demo.

The demo uses bundle ID `com.raynan.celluse`. Pair it after installation.

Disconnect USB and stop any desktop control sessions before evaluating the
on-device execution claim. Keep the phone unlocked. Follow [the demo steps](demo.md).

## Diagnose setup separately from actions

- **Offline/searching:** check local-network permission, VPN state, selected peer
  address, saved pairing and whether the phone is unlocked.
- **Developer image/service failure:** prepare compatible developer services.
- **Input not ready:** wait for a fresh portrait screenshot in the active session.
- **Background expired:** the OS ended the execution allowance; stop and start a
  new user-initiated run.

Use **View report** for typed diagnostics. Older experiment sections can show
false flags even when `agentRun.runner.inputs` records a successful generic run.
