#!/usr/bin/env bash
# Builds an unsigned dist/Finance.ipa. Sign it before installing.
set -euo pipefail

cd "$(dirname "$0")/.."
rm -rf build/ipa dist/Finance.ipa
mkdir -p dist

xcodebuild \
  -project Finance.xcodeproj \
  -scheme Finance \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

mkdir -p build/ipa/Payload
cp -R build/dd/Build/Products/Release-iphoneos/Finance.app build/ipa/Payload/
(cd build/ipa && zip -qry ../../dist/Finance.ipa Payload)
echo "Built dist/Finance.ipa (unsigned)"
