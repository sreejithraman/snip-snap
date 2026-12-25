#!/bin/bash
# bench/run.sh <side> <round> <test>: puts that side's bundle in place and runs one test.
set -euo pipefail
tree="${RUNNER_TEMP:?}/tree"
bundle=$(find -L "$tree/Packages/SnipSnapLibrary/.build/release" -maxdepth 1 -name '*.xctest' | head -1)
mkdir -p "${RUNNER_TEMP:?}/used"
mv "$bundle" "${RUNNER_TEMP:?}/used/$1-$2-$3-$RANDOM.xctest"
cp -R "${RUNNER_TEMP:?}/${1:?}.xctest" "$bundle"
swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --skip-build \
  --package-path "$tree/Packages/SnipSnapLibrary" --filter "ActionBench/$3" 2>&1 \
  | grep -E "^BENCH|error:|Fatal|with [1-9][0-9]* failure" | sed "s/^BENCH/BENCH side=$1 round=$2/" | cut -c1-400
