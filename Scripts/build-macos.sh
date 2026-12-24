#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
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
# Validate the patched Bonjour conversion before building the iOS libraries.
bash Scripts/test-direct-route.sh
export RUSTUP_TOOLCHAIN=1.95.0
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
bash Scripts/build-glide-pairing.sh
xcodegen generate --spec project.yml
xcodebuild -resolvePackageDependencies -project CellUseDemo.xcodeproj -scheme CellUseDemo
# This compiles the actual device target without importing any signing credentials.
xcodebuild -project CellUseDemo.xcodeproj -scheme CellUseDemo \
  -skipMacroValidation \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO build
echo 'Unsigned device app: .build/DerivedData/Build/Products/Release-iphoneos/CellUseDemo.app'
python3 Scripts/package-unsigned.py
python3 Scripts/check-shadowrocket.py .build/cell-use-demo-unsigned.ipa
echo 'Use the verified unsigned IPA with a local Apple signing tool. No credentials are needed for this build.'
