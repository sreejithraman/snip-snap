#!/bin/bash
# Throwaway: the account-switch tests, with and without the scope taken from the read.
set -uo pipefail
run() {
  xcodebuild -project SnipSnap.xcodeproj -scheme SnipSnap -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$RUNNER_TEMP/dd" CODE_SIGNING_ALLOWED=NO SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
    'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost' "$@" test > "$RUNNER_TEMP/app.log" 2>&1
  local code=$?
  grep -E "error:|Executed|TEST (SUCCEEDED|FAILED)" "$RUNNER_TEMP/app.log" | sort -u | cut -c1-400 | head -40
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
