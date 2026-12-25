#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == "Darwin arm64" ]] || { echo "Use Apple Silicon with the iOS 27 SDK." >&2; exit 1; }
dest="$PWD/.build/network"
mkdir -p "$dest"
version=go1.26.12
export GOTOOLCHAIN=local
if [[ "$(go env GOVERSION 2>/dev/null || true)" != "$version" ]]; then
  archive="$dest/$version.darwin-arm64.tar.gz"
  hash=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d
  if [[ ! -f "$archive" ]]; then
    curl -fsSL --proto '=https' --retry 3 "https://go.dev/dl/$version.darwin-arm64.tar.gz" -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
  fi
  echo "$hash  $archive" | shasum -a 256 -c -
  tar -xzf "$archive" -C "$dest"
  export GOROOT="$dest/go"
  export PATH="$GOROOT/bin:$PATH"
fi
go version
cd NetworkCore
go test -mod=readonly -count=1 ./profiles ./nodecheck
export CGO_ENABLED=1 GOOS=ios GOARCH=arm64
export SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
export CC="$(xcrun --sdk iphoneos -f clang)"
export CXX="$(xcrun --sdk iphoneos -f clang++)"
export CGO_CFLAGS="-isysroot $SDKROOT -arch arm64 -miphoneos-version-min=27.0"
export CGO_CXXFLAGS="$CGO_CFLAGS" CGO_LDFLAGS="$CGO_CFLAGS"
archive_build() {
  echo "Building $1 for iPhone (arm64)"
  go build -buildmode=c-archive -mod=readonly -buildvcs=false -trimpath -ldflags='-s -w' -o "$dest/$1.a" "./$2"
  xcrun lipo -verify_arch arm64 "$dest/$1.a"
}
archive_build libSkyProfiles host
archive_build libSkyProxy provider
go mod verify
