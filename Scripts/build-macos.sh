#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
variant=${1:-personal}
case "$variant" in
  personal|embedded|both) ;;
  *) echo "Usage: bash Scripts/build-macos.sh [personal|embedded|both]" >&2; exit 2 ;;
esac
if [[ "$(uname -s)" != Darwin ]]; then
  echo "The iOS app build requires macOS and Xcode 27." >&2
  exit 1
fi
if [[ "$(uname -m)" != arm64 ]]; then
  echo "Use a native arm64 terminal on an Apple Silicon Mac." >&2
  exit 1
fi
for tool in python3 git rustup cargo rg xcodegen xcodebuild xcrun rsync patch; do
  command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done
# Drain all output: grep -q can close the pipe before xcodebuild writes its
# build-number line, which makes xcodebuild crash under pipefail.
xcodebuild -version | grep -E '^Xcode 27(\.|$)' >/dev/null || { echo 'Select Xcode 27 with xcode-select.' >&2; exit 1; }
for platform in iphoneos iphonesimulator; do
  sdk=$(xcrun --sdk "$platform" --show-sdk-version)
  [[ "$sdk" == 27.* ]] || { echo "Missing $platform 27 SDK" >&2; exit 1; }
  printf '%s SDK %s\n' "$platform" "$sdk"
done
xcrun swiftc --version
python3 Scripts/check-shadowrocket.py
python3 Scripts/bootstrap.py
python3 Scripts/test-device-trust.py Contracts.test_disposable_overlay
# Validate the patched Bonjour conversion before building the iOS libraries.
bash Scripts/test-direct-route.sh
export RUSTUP_TOOLCHAIN=1.95.0
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
# Verify app-name filtering and the native request lifecycle before linking.
bash Scripts/test-launch-worker.sh
bash Scripts/build-glide-pairing.sh
# Reuse Rust artifacts and the resolved dependency graph across both variants.
build_device_app() {
  local spec="$1"
  xcodegen generate --spec "$spec"
  xcodebuild -resolvePackageDependencies -project CellUseDemo.xcodeproj -scheme CellUseDemo \
    -derivedDataPath .build/DerivedData
  xcodebuild -project CellUseDemo.xcodeproj -scheme CellUseDemo \
    -skipMacroValidation -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO build
  python3 Scripts/package-unsigned.py
}
if [[ "$variant" != embedded ]]; then
  build_device_app project.yml
  python3 Scripts/check-shadowrocket.py .build/cell-use-demo-unsigned.ipa
  if [[ "$variant" == both ]]; then
    mv .build/cell-use-demo-unsigned.ipa .build/personal-unsigned.ipa
  fi
fi
if [[ "$variant" != personal ]]; then
  bash Scripts/build-network.sh
  build_device_app project-vpn.yml
  python3 Scripts/check-shadowrocket.py .build/cell-use-demo-unsigned.ipa --embedded
  mv .build/cell-use-demo-unsigned.ipa .build/embedded-unsigned.ipa
  if [[ "$variant" == both ]]; then
    mv .build/personal-unsigned.ipa .build/cell-use-demo-unsigned.ipa
  fi
fi
echo "Unsigned IPA verification complete. Packet Tunnel requires eligible signing on both host and extension."
