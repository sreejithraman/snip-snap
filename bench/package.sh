#!/bin/bash
# Throwaway: the older-store test, then the model break.
set -uo pipefail
pkg=Packages/SnipSnapLibrary; log="$RUNNER_TEMP/p.log"; bad=0
swift build --build-tests --package-path $pkg > "$log" 2>&1 || { grep error: "$log" | sort -u | head -20; exit 1; }
swift test --skip-build --package-path $pkg --filter 'DuplicateLibraryRowTests|StoredLibraryReaderTests' > "$log" 2>&1 || bad=1
grep -v CoreData "$log" | grep -E "error: -|Fatal|Executed|Test Case.*(passed|failed)" | cut -c1-6000
echo "PACKAGE fixed bad=$bad"
python3 -I bench/break.py model-left-open
swift build --build-tests --package-path $pkg > "$log" 2>&1 || { echo NO BUILD; bad=1; }
if swift test --skip-build --package-path $pkg --filter StoredLibraryReaderTests > "$log" 2>&1; then echo "BREAK model-left-open MISSED"; bad=1; else echo "BREAK model-left-open CAUGHT"; fi
grep -E "error: -|Fatal|Executed" "$log" | cut -c1-300 | head -5
git checkout -q -- Packages; exit $bad
