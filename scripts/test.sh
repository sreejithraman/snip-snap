#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
repo_dir="${script_dir:h}"
run_common_tests=YES
run_package_tests=YES
run_mac_app_tests=YES
run_ios_app_tests=YES
ios_test_device="iPhone 18 Pro"
ios_test_destination="${SNIP_SNAP_IOS_TEST_DESTINATION:-platform=iOS Simulator,name=$ios_test_device}"

usage() {
    print -u2 "Usage: $0 [--mac-only | --ios-only | --policy-only | --without-mac-app-tests]"
    exit 2
}
(( $# <= 1 )) || usage
case "${1:-}" in
    '') ;;
    --mac-only) run_ios_app_tests=NO ;;
    --ios-only) run_common_tests=NO; run_mac_app_tests=NO ;;
    # CI runs only the policy checks on the Mac when a change can't affect the package or Mac app.
    --policy-only) run_package_tests=NO; run_mac_app_tests=NO; run_ios_app_tests=NO ;;
    --without-mac-app-tests) run_mac_app_tests=NO ;;
    *) usage ;;
esac
# On a Mac that shares simulators through SimLock, booting one from Xcode's default set collides
# with other agents' leases. Run on a leased simulator instead, as scripts/run.sh --ios-simulator does.
if [[ "$run_ios_app_tests" == YES && "${CI:-}" != true && -z "${SNIP_SNAP_IOS_TEST_DESTINATION:-}" ]] &&
    (( $+commands[simlock] ))
then
    print -u2 "SimLock is installed, so run the iOS tests on a simulator you lease from it:"
    print -ru2 -- "  SNIP_SNAP_IOS_TEST_DESTINATION='platform=iOS Simulator,id=<UDID>' SIMLOCK_IOS_DEVICE_SET='<device set>' ${(q)0} $*"
    exit 2
fi

source "$script_dir/derived-data.sh"
source "$script_dir/ios-bundle-check.sh"
source "$script_dir/test-failure-evidence.sh"

# Removes the Mac test host's preferences and Launch Services record, which outlive its DerivedData.
snip_snap_forget_mac_test_host() {
    local app identifier
    for app in "$1"/Build/Products/Debug/*.app(N); do
        identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)" ||
            continue
        [[ "$identifier" == *.testhost ]] || continue
        /usr/bin/defaults delete "$identifier" >/dev/null 2>&1 || true
        /bin/rm -f "$HOME/Library/Preferences/$identifier.plist"
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
            -u "$app" >/dev/null 2>&1 || true
    done
}
snip_snap_claim_derived_data
trap snip_snap_cleanup_derived_data EXIT

if [[ "$run_common_tests" == YES ]]; then
    # The policy checks run beside the package tests: they share no files, so neither has to wait
    # for the other. Their lines carry a prefix and stream live, so a hang keeps its log.
    # --policy-only starts the policy lane alone, so a cancel stops it the same way.
    # owned-command.rb gives each lane its own process group, and test.sh only waits on them, which a
    # signal interrupts. A cancelled run then stops both lanes instead of leaving them on CI's `| tee` pipe.
    lane_pids=()
    lane_markers=()
    stop_lanes() {
        local pid
        # A second Ctrl-C or a CI cancel's TERM must not cut this cleanup short or change the status.
        trap '' INT TERM
        for pid in "${lane_pids[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
        for pid in "${lane_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
        lane_pids=()
        (( ${#lane_markers} == 0 )) || /bin/rm -f "${lane_markers[@]}"
    }
    trap 'stop_lanes; snip_snap_cleanup_derived_data' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # zsh would otherwise lower a background job's priority, giving the checks less CPU than before.
    unsetopt bg_nice
    lane_markers=("$(/usr/bin/mktemp "${TMPDIR:-/tmp}/snip-snap-policy-lane.XXXXXX")")
    # The policy checks run owned commands of their own (the Simulator boot tests), which stop their
    # groups within 2 s; the longer grace lets them finish that before this lane's KILL.
    /usr/bin/ruby "$script_dir/owned-command.rb" --grace 5 0 "${lane_markers[1]}" /bin/zsh -o pipefail -c \
        '"$1" 2>&1 | /usr/bin/sed -l "s/^/policy: /"' policy-lane "$script_dir/policy-checks.sh" &
    lane_pids+=($!)
    package_status=0
    if [[ "$run_package_tests" == YES ]]; then
        lane_markers+=("$(/usr/bin/mktemp "${TMPDIR:-/tmp}/snip-snap-package-lane.XXXXXX")")
        # SwiftPM runs its test processes in groups of their own and stops them only on INT; GitHub
        # escalates a cancel to KILL after about 10 s.
        /usr/bin/ruby "$script_dir/owned-command.rb" --signal INT --grace 10 0 "${lane_markers[2]}" \
            swift test --package-path "$repo_dir/Packages/SnipSnapLibrary" &
        lane_pids+=($!)
        wait "${lane_pids[2]}" || package_status=$?
    fi
    policy_status=0
    wait "${lane_pids[1]}" || policy_status=$?
    lane_pids=()
    trap - INT TERM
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
    # Tests that need a real key window take the keyboard, so they run only on CI.
    # The test host gets a bundle ID of its own: with the app's, it would read and write the
    # installed app's preferences. The test bundle keeps its own ID.
    test_status=0
    SNIP_SNAP_STORE_PATH="$mac_store_path" \
        TEST_RUNNER_CI="${CI:-}" \
        TEST_RUNNER_SNIP_SNAP_DIAGNOSTICS_DIRECTORY="${mac_store_path:h}/SnipSnapDiagnostics" \
        TEST_RUNNER_SNIP_SNAP_STORE_PATH="$mac_store_path" xcodebuild \
        -project "$repo_dir/SnipSnap.xcodeproj" \
        -scheme SnipSnap \
        -configuration Debug \
        -destination 'platform=macOS' \
        -derivedDataPath "$mac_derived_data" \
        CODE_SIGNING_ALLOWED=NO \
        SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= \
        'SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost' \
        test || test_status=$?
    snip_snap_forget_mac_test_host "$mac_derived_data"
    if (( test_status != 0 )); then
        snip_snap_preserve_test_failure "$mac_derived_data" mac || \
            print -u2 'Could not preserve Mac test failure evidence.'
        exit "$test_status"
    fi
elif [[ "$run_common_tests" == YES && "$run_package_tests" == YES ]]; then
    print "Public policy and package tests passed; the iOS release gate omits Mac app-host tests."
fi

if [[ "$run_ios_app_tests" == YES ]]; then
    ios_simulator_set_arguments=()
    if [[ -n "${SNIP_SNAP_IOS_TEST_DESTINATION:-}" && -n "${SIMLOCK_IOS_DEVICE_SET:-}" ]]; then
        # A SimLock device set needs Xcode 27 or later, as in scripts/dev-ios-simulator.sh.
        ios_simulator_set_arguments=("-DVTSimulatorSetLocation=$SIMLOCK_IOS_DEVICE_SET")
    fi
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
            "${ios_simulator_set_arguments[@]}" \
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

    # zsh skips the EXIT cleanup when set -e stops inside a function, so exit here instead.
    snip_snap_check_ios_bundle \
        "$derived_data/ios/Build/Products/Debug-iphonesimulator/Snip Snap iOS.app" || exit $?
fi
