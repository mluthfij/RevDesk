#!/usr/bin/env bash
# Builds TabMon for iPad and iPhone.
#   ./build.sh            compile for the simulator, unsigned (no Apple account needed)
#   ./build.sh device     compile for a real device, signed with DEVELOPMENT_TEAM=<team id>
set -euo pipefail
cd "$(dirname "$0")"

target="${1:-simulator}"
derived=build/DerivedData

case "$target" in
  simulator)
    xcodebuild -project TabMon.xcodeproj -scheme TabMon -configuration Debug \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
      build CODE_SIGNING_ALLOWED=NO
    echo "Built $derived/Build/Products/Debug-iphonesimulator/TabMon.app"
    ;;
  device)
    : "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to your Apple Developer team id}"
    xcodebuild -project TabMon.xcodeproj -scheme TabMon -configuration Release \
      -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
      -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" build
    echo "Built $derived/Build/Products/Release-iphoneos/TabMon.app"
    ;;
  *)
    echo "usage: $0 [simulator|device]" >&2
    exit 2
    ;;
esac
