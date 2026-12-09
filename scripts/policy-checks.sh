#!/bin/zsh
# The policy checks in scripts/test.sh's common group. test.sh runs them beside the package tests.
set -euo pipefail

script_dir="${0:A:h}"
"$script_dir/release-policy-tests.sh"
"$script_dir/release-automation-tests.sh"
"$script_dir/signing-policy-tests.sh"
"$script_dir/mac-test-signing-tests.sh"
"$script_dir/setup-local-signing-tests.sh"
"$script_dir/testflight-policy-tests.sh"
"$script_dir/testflight-tests.sh"
"$script_dir/tracked-input-policy-tests.sh"
if [[ "${CI:-}" == true ]]; then
    "$script_dir/tracked-input-policy.sh"
else
    "$script_dir/tracked-input-policy.sh" --include-untracked
fi
"$script_dir/showroom-delivery-tests.sh"
"$script_dir/dev-slot-tests.sh"
"$script_dir/build-tests.sh"
"$script_dir/derived-data-tests.sh"
"$script_dir/build-matrix-tests.sh"
"$script_dir/test-runner-tests.sh"
"$script_dir/test-diagnostic-tests.sh"
python3 "$script_dir/share-fixture-tests.py"
"$script_dir/release-matrix-tests-tests.sh"
"$script_dir/cloud-dev-transport-contract-tests.sh"
/usr/bin/ruby "$script_dir/cloudkit-schema-tests.rb"
"$script_dir/cloud-dev-tests.sh"
"$script_dir/cloud-dev-run-tests.sh"
"$script_dir/ios-target-policy-tests.sh"
"$script_dir/localization-policy-tests.sh"
"$script_dir/ios-test-selection-tests.sh"
"$script_dir/ios-simulator-policy-tests.sh"
"$script_dir/ci-boot-ios-simulator-tests.sh"
"$script_dir/ci-simulator-crash-reports-tests.sh"
