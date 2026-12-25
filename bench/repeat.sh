#!/bin/bash
# bench/repeat.sh <side> <ref> <runs>: how often one test fails, with four copies running at once.
tree="$RUNNER_TEMP/$1"; package="$tree/Packages/SnipSnapLibrary"
git worktree add --detach "$tree" "$2" > /dev/null 2>&1 || exit 1
swift build --build-tests --package-path "$package" 2>&1 | tail -1
bundle=$(find "$package/.build" -name "*.xctest" -type d | head -1)
one() { xcrun xctest -XCTest SnipSnapPersistenceTests.LibraryReadReuseTests/testARemovedOrDamagedStoreIsNotAnsweredFromMemory "$1" 2>&1 | grep -E "error: -\[|Executed 1 test" | sed -E 's/.*(LibraryReadReuseTests.swift:[0-9]+).*(XCTAssert.*)/\1 \2/; s/ in [0-9.]+ .*//' | sort -u | tr '\n' ' '; echo; }
export -f one
echo "REPEAT $1 $(git -C "$tree" log -1 --format=%h)"
seq "$3" | xargs -P 4 -I{} bash -c 'one "$0"' "$bundle" | sort | uniq -c | sed "s/^/REPEAT $1 /"
