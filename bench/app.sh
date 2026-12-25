#!/bin/bash
# Throwaway: the account-switch tests, with and without the scope taken from the read.
set -uo pipefail
run() {
  xcodebuild -project SnipSnap.xcodeproj -scheme SnipSnap -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$RUNNER_TEMP/dd" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
    'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost' "$@" test > "$RUNNER_TEMP/app.log" 2>&1
  local code=$?
  echo "passed: $(grep -cE "^Test [Cc]ase .* passed" "$RUNNER_TEMP/app.log") failed: $(grep -cE "^Test [Cc]ase .* failed" "$RUNNER_TEMP/app.log")"
  grep -E "^Test [Cc]ase .*(AccountSwitch.* passed|failed)|error: |fatal error|TEST (SUCCEEDED|FAILED)" "$RUNNER_TEMP/app.log" | sort -u | cut -c1-400 | head -40
  if [[ $code != 0 ]]; then
    xcrun xcresulttool get test-results tests --path "$(ls -td "$RUNNER_TEMP"/dd/Logs/Test/*.xcresult | head -1)" \\
      | python3 -c "import json,sys
def walk(n):
    if n.get(\"nodeType\")==\"Failure Message\": print(\"FAILURE\", n[\"name\"][:300])
    for c in n.get(\"children\",[]): walk(c)
[walk(n) for n in json.load(sys.stdin)[\"testNodes\"]]" | head -20
  fi
  return $code
}
run -only-testing:SnipSnapTests/AppModelTests; echo "APP fixed exit=$?"
python3 - <<'P'
f="Packages/SnipSnapLibrary/Sources/SnipSnapCloud/SnipSnapCloudLifecycle.swift"; s=open(f).read()
a="""    persistence?.unreadActiveLibrary()
      ?? UnreadSnipLibrary(library: sourceLibrary, recoveryScope: nil)
"""
assert s.count(a)==1
open(f,"w").write(s.replace(a,"""    guard let persistence else { return UnreadSnipLibrary(library: sourceLibrary, recoveryScope: nil) }
    return UnreadSnipLibrary(
      library: persistence.lazyActiveLibrary(), recoveryScope: try await activeRecoveryScope())
"""))
P
run -only-testing:SnipSnapTests/AppModelTests; echo "APP scope-taken-before-the-read exit=$? (must fail)"
