#!/bin/bash
# apps.sh <new ref>: the 0.6.1 Mac app code on the new layout, and iOS memory before and after.
set -uo pipefail
new_ref=$1; root="$RUNNER_TEMP/w8apps"; mkdir -p "$root"
git worktree add --detach "$RUNNER_TEMP/old-app" v0.6.1 >/dev/null
cat bench/OldMacApp.swift.txt >> "$RUNNER_TEMP/old-app/SnipSnapTests/ClipboardHistoryPersistenceTests.swift"
export W8_FOLDER="$root/history"; label=fix
[[ -d "$RUNNER_TEMP/fix" ]] || git worktree add --detach "$RUNNER_TEMP/fix" "$new_ref" >/dev/null
package="$RUNNER_TEMP/fix/Packages/SnipSnapLibrary"; cp bench/W8Versions.swift "$package/Tests/SnipSnapCloudTests/"; flags=(-Xswiftc -DW8_FIX -Xswiftc -DW8_NEW)
[[ -f "$package/Tests/SnipSnapCloudTests/W8Bench.swift" ]] || cp bench/W8Bench.swift "$package/Tests/SnipSnapCloudTests/"
swift build --build-tests --package-path "$package" "${flags[@]}" > "$RUNNER_TEMP/fix.log" 2>&1 || grep error: "$RUNNER_TEMP/fix.log" | head
turn() { W8_LABEL=fix swift test --skip-build --package-path "$package" "${flags[@]}" --filter W8Versions/turn 2>&1 | grep -E "^RESULT|rror:" | cut -c1-600; }
W8_ROLE=write turn; W8_ROLE=convert turn
TEST_RUNNER_W8_FOLDER="$W8_FOLDER" SNIP_SNAP_STORE_PATH="$root/unused/snips.json" TEST_RUNNER_SNIP_SNAP_STORE_PATH="$root/unused/snips.json" xcodebuild \
  -project "$RUNNER_TEMP/old-app/SnipSnap.xcodeproj" -scheme SnipSnap -configuration Debug -destination platform=macOS -derivedDataPath "$RUNNER_TEMP/dd-old" \
  CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= -only-testing:SnipSnapTests/W8OldApp test > "$RUNNER_TEMP/old-app.log" 2>&1
cat "$root/old-app-result" 2>/dev/null || { grep -E "error:|failed" "$RUNNER_TEMP/old-app.log" | sort -u | head -20; tail -5 "$RUNNER_TEMP/old-app.log"; }
echo; W8_ROLE=return W8_AFTER_RESET=1 turn
git -C "$RUNNER_TEMP/fix" checkout -q .
xcodebuild -downloadComponent MetalToolchain >/dev/null 2>&1
udid="$(scripts/ci-boot-ios-simulator.sh --find-only "iPhone 18 Pro")"
for label in base fix; do
  tree="$RUNNER_TEMP/$label"; [[ -d "$tree" ]] || git worktree add --detach "$tree" "$BASE" >/dev/null
  cat bench/IOSMemory.swift.txt >> "$tree/SnipSnapiOSTests/IOSClipboardModelTests.swift"
  ios() { xcodebuild -project "$tree/SnipSnap.xcodeproj" -scheme SnipSnapiOS -configuration Debug -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$RUNNER_TEMP/dd-ios-$label" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= "$@" >> "$RUNNER_TEMP/ios-$label.log" 2>&1; }
  ios build-for-testing || { grep error: "$RUNNER_TEMP/ios-$label.log" | sort -u | head; continue; }
  [[ $label != base ]] || scripts/ci-boot-ios-simulator.sh --udid "$udid" >/dev/null
  folder="/tmp/w8-ios-$label"
  for phase in prepare first-launch later-launch; do
    TEST_RUNNER_W8_FOLDER="$folder" TEST_RUNNER_W8_PHASE=$phase ios -parallel-testing-enabled NO -only-testing:SnipSnapiOSTests/W8IOSMemory test-without-building || grep -E "error:" "$RUNNER_TEMP/ios-$label.log" | sort -u | head -5
    [[ $phase == prepare ]] || sed "s/^/$label /" "$folder/result-$phase"
  done
done
