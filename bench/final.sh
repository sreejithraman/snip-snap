#!/bin/bash
set -uo pipefail
pkg=Packages/SnipSnapLibrary
swift build --build-tests --package-path $pkg > build.log 2>&1 || { grep error: build.log | head -30; exit 1; }
for column in ZCONTENT ZCREATEDAT ZORIGIN ZLISTID ZREQUESTID ZID ZISDONE; do
  echo "== $column"
  NULL_COLUMN=$column swift test --skip-build --package-path $pkg --filter NullProbe 2>&1 | grep -E "^NULL|error:|Fatal|signal|rror" | cut -c1-900 | head -40
done
