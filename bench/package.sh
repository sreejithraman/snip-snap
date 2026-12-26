#!/bin/bash
# Throwaway: the recovery tests, fixed and with each break.
set -uo pipefail
pkg=Packages/SnipSnapLibrary; log="$RUNNER_TEMP/p.log"; bad=0
for name in none resolve-reads-again resolve-unsorted save-ends-with-a-read; do
  git checkout -q -- Packages; [[ $name == none ]] || python3 -I bench/break.py $name
  swift build --build-tests --package-path $pkg > "$log" 2>&1 || { echo "BREAK package $name DID NOT BUILD"; grep error: "$log" | sort -u | head; bad=1; continue; }
  swift test --skip-build --package-path $pkg --filter 'ManagedLibraryRecoveryTests|SnipRecoveryPersistenceTests' > "$log" 2>&1; code=$?
  grep -v CoreData "$log" | grep -E "error: -|Fatal|Executed [1-9]" | cut -c1-420 | sort -u | head -6
  if [[ $name == none ]]; then [[ $code == 0 ]] && v=PASSES || { v="FAILS WITHOUT A BREAK"; bad=1; }
  else [[ $code != 0 ]] && v=CAUGHT || { v=MISSED; bad=1; }; fi
  echo "BREAK package $name $v"
done
git checkout -q -- Packages; exit $bad
