#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
repo_dir="${script_dir:h}"
run_common_tests=YES
run_mac_app_tests=YES
run_ios_app_tests=YES
ios_test_device="iPhone 18 Pro"
ios_test_destination="${SNIP_SNAP_IOS_TEST_DESTINATION:-platform=iOS Simulator,name=$ios_test_device}"

usage() {
    print -u2 "Usage: $0 [--mac-only | --ios-only | --without-mac-app-tests]"
    exit 2
}
(( $# <= 1 )) || usage
case "${1:-}" in
    '') ;;
    --mac-only) run_ios_app_tests=NO ;;
    --ios-only) run_common_tests=NO; run_mac_app_tests=NO ;;
    --without-mac-app-tests) run_mac_app_tests=NO ;;
    *) usage ;;
esac

source "$script_dir/derived-data.sh"
source "$script_dir/ios-bundle-check.sh"
source "$script_dir/test-failure-evidence.sh"
snip_snap_claim_derived_data
trap snip_snap_cleanup_derived_data EXIT

run_policy_tests() {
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
}

if [[ "$run_common_tests" == YES ]]; then
    # The policy checks run beside the package tests: they share no files, so neither has to wait
    # for the other. Their lines carry a prefix and stream live, so a hang keeps its log.
    { run_policy_tests 2>&1 | /usr/bin/sed -l 's/^/policy: /' } &
    policy_pid=$!
    package_status=0
    swift test --package-path "$repo_dir/Packages/SnipSnapLibrary" || package_status=$?
    policy_status=0
    wait "$policy_pid" || policy_status=$?
    if (( policy_status != 0 )); then
        print -u2 "Policy checks failed (status $policy_status)."
        exit "$policy_status"
    fi
    (( package_status == 0 )) || exit "$package_status"
fi

if [[ "$run_mac_app_tests" == YES ]]; then
    mac_derived_data="$derived_data/mac"
    mac_test_root="$derived_data/mac-test-stores"
    /bin/mkdir -p "$mac_test_root"
    mac_store_path="$(/usr/bin/mktemp -d "$mac_test_root/run.XXXXXX")/snips.json"
    if SNIP_SNAP_STORE_PATH="$mac_store_path" \
        TEST_RUNNER_SNIP_SNAP_DIAGNOSTICS_DIRECTORY="${mac_store_path:h}/SnipSnapDiagnostics" \
        TEST_RUNNER_SNIP_SNAP_STORE_PATH="$mac_store_path" xcodebuild \
        -project "$repo_dir/SnipSnap.xcodeproj" \
        -scheme SnipSnap \
        -configuration Debug \
        -destination 'platform=macOS' \
        -derivedDataPath "$mac_derived_data" \
        CODE_SIGNING_ALLOWED=NO \
        SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
        test; then
        :
    else
        test_status=$?
        snip_snap_preserve_test_failure "$mac_derived_data" mac || \
            print -u2 'Could not preserve Mac test failure evidence.'
        exit "$test_status"
    fi
elif [[ "$run_common_tests" == YES ]]; then
    print "Public policy and package tests passed; the iOS release gate omits Mac app-host tests."
fi

if [[ "$run_ios_app_tests" == YES ]]; then
    boot_ci_simulator=NO
    if [[ "${CI:-}" == true && -z "${SNIP_SNAP_IOS_TEST_DESTINATION:-}" ]]; then
        boot_ci_simulator=YES
        ios_test_udid="$("$script_dir/ci-boot-ios-simulator.sh" --find-only "$ios_test_device")"
        ios_test_destination="platform=iOS Simulator,id=$ios_test_udid"
    fi
    ios_xcodebuild() {
        xcodebuild \
            -project "$repo_dir/SnipSnap.xcodeproj" \
            -scheme SnipSnapiOS \
            -configuration Debug \
            -destination "$ios_test_destination" \
            -derivedDataPath "$derived_data/ios" \
            CODE_SIGNING_ALLOWED=NO \
            SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
            "$@"
    }
    # CI builds before booting: a freshly booted Simulator's services slowed the build several times over.
    test_status=0
    ios_xcodebuild build-for-testing || test_status=$?
    if (( test_status == 0 )); then
        if [[ "$boot_ci_simulator" == YES ]]; then
            "$script_dir/ci-boot-ios-simulator.sh" --udid "$ios_test_udid" > /dev/null
            "$script_dir/ci-simulator-crash-reports.sh" after-boot
        fi
        ios_xcodebuild \
            -parallel-testing-enabled NO \
            -test-timeouts-enabled YES \
            -default-test-execution-time-allowance 180 \
            -only-testing:SnipSnapiOSTests \
            test-without-building || test_status=$?
    fi
    if (( test_status != 0 )); then
        snip_snap_preserve_test_failure "$derived_data/ios" ios || \
            print -u2 'Could not preserve iOS test failure evidence.'
        exit "$test_status"
    fi

    snip_snap_check_ios_bundle \
        "$derived_data/ios/Build/Products/Debug-iphonesimulator/Snip Snap iOS.app"
fi
