#!/bin/bash
# Throwaway: old against new with imports, then the two breaks no test noticed before.
set -uo pipefail
pkg=Packages/SnipSnapLibrary
flags=(-c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --package-path $pkg)
swift build --build-tests "${flags[@]}" > build.log 2>&1 || { grep error: build.log | head -30; exit 1; }
COMPARE_CASES=300 swift test --skip-build "${flags[@]}" --filter "StoreCompare|ReaderProbes" > test.log 2>&1; status=$?
grep -E "^(COMPARE|DIFFERENT|IMPORT|SORT|LOCKS|MEMORY|DIAGNOSTIC)|  (new|old) only:|error:|Executed|Fatal" test.log | cut -c1-900 | head -150 || true
echo "COMPARISON exit=$status"
filter="LibraryTargetedWriteTests|StoredLibraryReaderTests|LibraryReadReuseTests|LibraryReadCountTests"
for name in none missing-value-becomes-empty replaced-file-accepted; do
  git checkout -q -- $pkg/Sources
  [[ $name == none ]] || python3 -I bench/mutate.py $name || exit 1
  swift build --build-tests "${flags[@]}" > build.log 2>&1 || { echo "MUTATION $name DID NOT BUILD"; grep error: build.log | head -5; continue; }
  swift test --skip-build "${flags[@]}" --filter "$filter" > test.log 2>&1; code=$?
  grep -v CoreData test.log | grep -E "error:|Fatal" | cut -c1-400 | head -12 || true
  echo "MUTATION $name exit=$code"
done
exit $status
