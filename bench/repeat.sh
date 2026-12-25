#!/bin/bash
# Throwaway: the removed-store test, up to 500 times in new processes, for at most 25 minutes.
set -uo pipefail
pkg=Packages/SnipSnapLibrary; log="$RUNNER_TEMP/repeat.log"; passed=0; failed=0
swift build --build-tests --package-path $pkg > "$log" 2>&1 || exit 1
SECONDS=0
while (( passed + failed < 500 && SECONDS < 1500 )); do
  if swift test --skip-build --package-path $pkg --filter 'LibraryReadReuseTests/testARemovedOrDamagedStoreIsNotAnsweredFromMemory' > "$log" 2>&1 && grep -qE "Executed [1-9][0-9]* tests?, with 0 failures" "$log"
  then passed=$((passed + 1)); else failed=$((failed + 1)); grep -E "error:|Fatal" "$log" | head -3; fi
done
echo "REPEAT passed=$passed failed=$failed seconds=$SECONDS"; [[ $failed == 0 && $passed -gt 0 ]]
