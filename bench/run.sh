#!/bin/bash
# bench/run.sh <ref> <panel file> <label>
set -uo pipefail
tree="$RUNNER_TEMP/$3"
git worktree add --detach "$tree" "$1"
python3 -I bench/inject.py "$tree" || exit 1
cat bench/LibraryLoadBench.swift "$2" > "$tree/SnipSnapTests/AppModelOrderingTests.swift"
log="$RUNNER_TEMP/$3.log"
cd "$tree"
store="$RUNNER_TEMP/$3-store"; mkdir -p "$store"
SNIP_SNAP_STORE_PATH="$store/snips.json" TEST_RUNNER_CI=true \
  TEST_RUNNER_SNIP_SNAP_DIAGNOSTICS_DIRECTORY="$store/diagnostics" \
  TEST_RUNNER_SNIP_SNAP_STORE_PATH="$store/snips.json" \
  TEST_RUNNER_BENCH_SIZES="${SIZES:-100,1000,5000}" \
  xcodebuild -project SnipSnap.xcodeproj -scheme SnipSnap -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$RUNNER_TEMP/$3-dd" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
  'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost' SWIFT_OPTIMIZATION_LEVEL=-O \
  -only-testing:SnipSnapTests/LibraryLoadBench test > "$log" 2>&1
status=$?
grep -E "^BENCH|error:|Executed|TEST (SUCC|FAIL)" "$log" | sed "s/^BENCH/BENCH side=$3/" | cut -c1-300 | awk '!seen[$0]++' | head -120
exit $status
