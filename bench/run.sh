#!/bin/bash
# bench/run.sh build|test <ref> <panel file> <label> [round]
set -uo pipefail
step=$1; tree="$RUNNER_TEMP/$4"; log="$RUNNER_TEMP/$4-$step${5:-}.log"; out="$RUNNER_TEMP/$4.out"; store="$RUNNER_TEMP/$4-store"
if [[ $step == build ]]; then
  git worktree add --detach "$tree" "$2" > /dev/null 2>&1
  python3 -I bench/inject.py "$tree" || exit 1
  [[ $4 != oldctx ]] || python3 -I bench/old_context.py "$tree" || exit 1
  cat bench/LibraryLoadBench.swift "$3" > "$tree/SnipSnapTests/AppModelOrderingTests.swift"
fi
cd "$tree"; : > "$out"; mkdir -p "$store"
[[ $step == build ]] && action=build-for-testing || action=test-without-building
SNIP_SNAP_STORE_PATH="$store/snips.json" TEST_RUNNER_CI=true \
  TEST_RUNNER_SNIP_SNAP_DIAGNOSTICS_DIRECTORY="$store/diagnostics" \
  TEST_RUNNER_SNIP_SNAP_STORE_PATH="$store/snips.json" \
  TEST_RUNNER_BENCH_OUT="$out" TEST_RUNNER_BENCH_SIZES="$SIZES" TEST_RUNNER_BENCH_SYNC="$SYNC" TEST_RUNNER_BENCH_READS=1 \
  xcodebuild -project SnipSnap.xcodeproj -scheme SnipSnap -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$RUNNER_TEMP/$4-dd" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
  'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost' SWIFT_OPTIMIZATION_LEVEL=-O \
  -only-testing:SnipSnapTests/LibraryLoadBench $action > "$log" 2>&1
status=$?
sed "s/^BENCH/BENCH side=$4 round=${5:-}/" "$out"
grep -E "error:|TEST .*(SUCC|FAIL)" "$log" | cut -c1-300 | awk '!seen[$0]++' | head -30
exit $status
