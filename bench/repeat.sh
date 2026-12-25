#!/bin/bash
# bench/repeat.sh <side> <ref> <runs>: how often one test fails, with four copies running at once.
tree="$RUNNER_TEMP/$1"; package="$tree/Packages/SnipSnapLibrary"
git worktree add --detach "$tree" "$2" > /dev/null 2>&1 || exit 1
swift build --build-tests --package-path "$package" 2>&1 | tail -1
bin=$(swift build --show-bin-path --package-path "$package")
export test=SnipSnapPersistenceTests.LibraryReadReuseTests/testARemovedOrDamagedStoreIsNotAnsweredFromMemory
echo "REPEAT $1 $(git -C "$tree" log -1 --format=%h) in $bin"
found=""
while read -r bundle; do
  out=$(xcrun xctest -XCTest "$test" "$bundle" 2>&1)
  if grep -q "Executed 1 test" <<< "$out"; then found=$bundle; break; fi
  echo "REPEAT $1 can't use $bundle: $(tail -2 <<< "$out" | tr '\n' ' ' | cut -c1-300)"
done < <(find -L "$bin" -maxdepth 2 -name "*.xctest" | sort)
one() {
  if [[ -n $1 ]]; then out=$(xcrun xctest -XCTest "$test" "$1" 2>&1); else out=$(swift test --skip-build --package-path "$2" --filter "$test" 2>&1); fi
  grep -q "Executed 1 test" <<< "$out" || { echo "did not run"; return; }
  grep -oE "LibraryReadReuseTests.swift:[0-9]+: error.*" <<< "$out" | sed -E 's/: error: -\[[^]]*\] ://' | sort -u | tr '\n' ' ' | sed 's/^$/passed/'
  grep -q "error: -\[" <<< "$out" && echo || echo "passed"
}
export -f one
if [[ -n $found ]]; then jobs=6 runs=$3; else jobs=1 runs=120; fi
echo "REPEAT $1 bundle '$found', $runs runs, $jobs at once"
seq "$runs" | xargs -P "$jobs" -I{} bash -c 'one "$0" "$1"' "$found" "$package" | sort | uniq -c | sed "s/^/REPEAT $1 /"
