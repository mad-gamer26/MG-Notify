#!/bin/sh
# Builds MG Notify for the Mac (needs Xcode and XcodeGen). ./build.sh [Release]
export PATH=/opt/homebrew/bin:$PATH
cd "$(dirname "$0")"
mkdir -p build
xcodegen -q || exit 1
xcodebuild -project "MG Notify Mac.xcodeproj" -scheme "MG Notify" -configuration "${1:-Debug}" -destination "platform=macOS" \
  -derivedDataPath build/dd -allowProvisioningUpdates build > build/log.txt 2>&1
grep -E "error:|warning: .*\.swift|\*\* BUILD" build/log.txt | sort -u | head -40
grep -q "BUILD SUCCEEDED" build/log.txt
