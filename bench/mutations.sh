#!/bin/bash
# Breaks one safeguard at a time and reports which tests notice.
set -uo pipefail
filter="LibraryTargetedWriteTests|StoredLibraryReaderTests|LibraryReadReuseTests|LibraryReadCountTests"
pkg=Packages/SnipSnapLibrary
cp bench/NullProbe.swift $pkg/Tests/SnipSnapPersistenceTests/
swift build --build-tests --package-path $pkg > build.log 2>&1 || { grep error: build.log | head -20; exit 1; }
for column in ZCONTENT ZCREATEDAT; do
  NULL_COLUMN=$column swift test --skip-build --package-path $pkg --filter NullProbe 2>&1 | grep -v CoreData | grep -E "^NULL|Fatal|signal|Executed" | sort -u | cut -c1-300
done
for name in none $(python3 -I bench/mutate.py list); do
  git checkout -q -- $pkg/Sources
  [[ $name == none ]] || python3 -I bench/mutate.py $name || continue
  if ! swift build --build-tests --package-path $pkg > build.log 2>&1; then echo "MUTATION $name DID NOT BUILD"; grep error: build.log | head -5; continue; fi
  swift test --skip-build --package-path $pkg --filter "$filter" > test.log 2>&1; status=$?
  failed=$(grep -v CoreData test.log | grep -oE "Test Case '-\[[^]]+\]' failed" | sed -E "s/.*\.([A-Za-z]+) (test[A-Za-z]+)\]' failed/\1.\2/" | sort -u | tr '\n' ' ')
  echo "MUTATION $name exit=$status caught_by=${failed:-nothing} $(grep -oE 'signal code [0-9]+|Fatal error[^\n]{0,80}' test.log | head -1)"
done
