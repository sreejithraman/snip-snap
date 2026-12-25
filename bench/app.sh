#!/bin/bash
# Throwaway. app.sh mac|ios <break>...: the fixed app must pass, each break must fail.
set -uo pipefail
kind=$1; shift; log="$RUNNER_TEMP/$kind.log"; dd="$RUNNER_TEMP/dd-$kind"; bad=0
flags=(-project SnipSnap.xcodeproj -configuration Debug -derivedDataPath "$dd" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER=)
if [[ $kind == mac ]]; then
  flags+=(-scheme SnipSnap -destination platform=macOS 'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost')
  only=(-only-testing:SnipSnapTests/AppModelLibraryScopeTests -only-testing:SnipSnapTests/AppModelDiagnosticsTests -only-testing:SnipSnapTests/AppModelTests)
else
  udid=$(./scripts/ci-boot-ios-simulator.sh --find-only "iPhone 18 Pro") || exit 1
  flags+=(-scheme SnipSnapiOS -destination "platform=iOS Simulator,id=$udid")
  only=(-parallel-testing-enabled NO -only-testing:SnipSnapiOSTests/IOSLibrarySessionsTests -only-testing:SnipSnapiOSTests/IOSAppModelTests -only-testing:SnipSnapiOSTests/IOSShareImportTests)
fi
for name in none "$@"; do
  git checkout -q -- SnipSnap SnipSnapiOS Packages
  [[ $name == none ]] || python3 -I bench/break.py "$name" || { bad=1; continue; }
  if ! xcodebuild "${flags[@]}" build-for-testing > "$log" 2>&1; then
    echo "BREAK $kind $name DID NOT BUILD"; grep "error:" "$log" | sort -u | head -8; bad=1; continue
  fi
  [[ $kind == mac || $name != none ]] || ./scripts/ci-boot-ios-simulator.sh --udid "$udid" > /dev/null
  rm -rf "$RUNNER_TEMP/r.xcresult"
  xcodebuild "${flags[@]}" -resultBundlePath "$RUNNER_TEMP/r.xcresult" "${only[@]}" test-without-building > "$log" 2>&1; code=$?
  xcrun xcresulttool get test-results tests --path "$RUNNER_TEMP/r.xcresult" > "$RUNNER_TEMP/r.json" 2>/dev/null
  python3 -I - "$RUNNER_TEMP/r.json" <<'P'
import json,sys
passed=failed=0
def walk(n,case=""):
    global passed,failed
    if n.get("nodeType")=="Test Case":
        case=n["name"]; ok=n.get("result")=="Passed"; passed+=ok; failed+=n.get("result")=="Failed"
        if n.get("result")=="Failed": print("  FAILED",case)
    if n.get("nodeType")=="Failure Message": print("   ",n["name"][:260])
    for c in n.get("children",[]): walk(c,case)
for n in json.load(open(sys.argv[1]))["testNodes"]: walk(n)
print("  passed",passed,"failed",failed)
P
  if [[ $name == none ]]; then [[ $code == 0 ]] && v=PASSES || { v="FAILS WITHOUT A BREAK"; bad=1; }
  else [[ $code != 0 ]] && v=CAUGHT || { v=MISSED; bad=1; }; fi
  echo "BREAK $kind $name $v"
done
git checkout -q -- SnipSnap SnipSnapiOS Packages
exit $bad
