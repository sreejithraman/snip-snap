#!/bin/bash
# The iOS group of scripts/test.sh, on Linux with x86Sim (https://github.com/x86sim/x86sim). Runs on the
# booted device that SNIP_SNAP_X86SIM_DEVICE names. scripts/record-local-pass.rb --x86sim uses it.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SNIP_SNAP_X86SIM_DEVICE:?Name a booted x86Sim device.}"
derived_data="${SNIP_SNAP_DERIVED_DATA:?Name a folder for build products.}/ios"

ios_xcodebuild() {
    x86sim tool xcodebuild \
        -project SnipSnap.xcodeproj \
        -scheme SnipSnapiOS \
        -configuration Debug \
        -destination "platform=iOS Simulator,name=$SNIP_SNAP_X86SIM_DEVICE" \
        -derivedDataPath "$derived_data" \
        CODE_SIGNING_ALLOWED=NO \
        SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
        "$@"
}
ios_xcodebuild build-for-testing
ios_xcodebuild \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 180 \
    -only-testing:SnipSnapiOSTests \
    test-without-building

source scripts/ios-bundle-check.sh
snip_snap_check_ios_bundle "$derived_data/Build/Products/Debug-iphonesimulator/Snip Snap iOS.app"
