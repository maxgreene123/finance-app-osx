#!/usr/bin/env bash
# Builds dist/Finance.app and dist/Finance-mac.zip, signed to run locally.
# Re-sign with your Developer ID to share it.
set -euo pipefail

cd "$(dirname "$0")/.."
rm -rf build/mac-release dist/Finance.app dist/Finance-mac.zip
mkdir -p dist

xcodebuild \
  -project Finance.xcodeproj \
  -scheme Finance \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath build/mac-release \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  build

cp -R build/mac-release/Build/Products/Release/Finance.app dist/
ditto -c -k --keepParent dist/Finance.app dist/Finance-mac.zip
echo "Built dist/Finance.app and dist/Finance-mac.zip"
