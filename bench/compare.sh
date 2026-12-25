#!/bin/bash
# Throwaway: the old reader and writer against the new ones on generated stores.
set -uo pipefail
pkg=Packages/SnipSnapLibrary; flags=(-c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --package-path $pkg)
swift build --build-tests "${flags[@]}" > build.log 2>&1 || { grep error: build.log | sort -u | head -30; exit 1; }
COMPARE_CASES=300 swift test --skip-build "${flags[@]}" --filter "StoreCompare|ReaderProbes" > test.log 2>&1; status=$?
grep -E "^(COMPARE|DIFFERENT|IMPORT|SORT|LOCKS|MEMORY|DIAGNOSTIC)|  (new|old) only:|error:|Executed|Fatal" test.log | cut -c1-900 | head -150
echo "COMPARISON exit=$status"; exit $status
