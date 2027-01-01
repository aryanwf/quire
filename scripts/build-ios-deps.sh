#!/usr/bin/env bash
# Builds the engine's pinned libraries for iPhone and simulator into third_party/, where project.yml expects
# them. Needs Xcode, CMake and Ninja. Does nothing for a platform that is already built; delete its folder after
# changing core/deps.
set -euo pipefail
cd "$(dirname "$0")/.."

for sdk in iphoneos iphonesimulator; do
  prefix="$PWD/third_party/$sdk"
  if [ ! -f "$prefix/complete" ]; then
    rm -rf "$prefix" "third_party/build-$sdk"
    cmake -G Ninja -S core/deps -B "third_party/build-$sdk" -DCMAKE_INSTALL_PREFIX="$prefix" \
      -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_SYSROOT="$sdk" \
      -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0
    cmake --build "third_party/build-$sdk"
    touch "$prefix/complete"
  fi
done

rm -rf third_party/pdfium.xcframework
xcodebuild -create-xcframework \
  -framework third_party/iphoneos/pdfium/lib/pdfium.framework \
  -framework third_party/iphonesimulator/pdfium/lib/pdfium.framework \
  -output third_party/pdfium.xcframework
python3 scripts/third-party-licences.py third_party/iphoneos third_party/ThirdPartyLicences.txt
