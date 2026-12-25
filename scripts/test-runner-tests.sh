#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
test_root="$(/usr/bin/mktemp -d)"
# A stub Mac test host's preferences, which test.sh must remove.
test_host_identifier="org.example.snipsnap-runner-$$.testhost"
trap '/bin/rm -rf "$test_root"; /usr/bin/defaults delete "$test_host_identifier" >/dev/null 2>&1 || true
/bin/rm -f "$HOME/Library/Preferences/$test_host_identifier.plist"' EXIT
# A space in the checkout path catches unquoted paths, such as in printed commands.
fixture="$test_root/Snip Snap/repo"
/bin/mkdir -p "$fixture/scripts" "$test_root/bin"
/bin/cp "$script_dir/test.sh" "$script_dir/derived-data.sh" "$script_dir/policy-checks.sh" \
    "$script_dir/owned-command.rb" "$script_dir/ios-bundle-check.sh" "$script_dir/test-failure-evidence.sh" \
    "$fixture/scripts/"

# Stub policy checks so this exercises the real runner without recursive tests.
for policy in "$script_dir"/*-tests.sh "$script_dir/tracked-input-policy.sh"; do
    print -r -- '#!/bin/zsh
# With SNIP_SNAP_TEST_LANES set, the first policy check and the package tests each wait for the other
# to start, so the runner must overlap the two lanes. SNIP_SNAP_TEST_LATE_LANE picks which lane ends last.
lanes="${SNIP_SNAP_TEST_LANES:-}"
await() {
    for attempt in {1..100}; do
        [[ -e "$lanes/$1" ]] && return 0
        /bin/sleep 0.05
    done
    exit 88
}
print -r -- "policy-output:${0:t}"
print -u2 -r -- "policy-error:${0:t}"
if [[ -n "$lanes" && "${0:t}" == release-policy-tests.sh ]]; then
    /usr/bin/touch "$lanes/policy-started"
    [[ "${SNIP_SNAP_TEST_POLICY_ONLY:-}" == YES ]] || await package-started
fi
if [[ -n "$lanes" && "${0:t}" == ci-simulator-crash-reports-tests.sh ]]; then
    if [[ "${SNIP_SNAP_TEST_LATE_LANE:-}" == policy ]]; then
        await package-finished
        /bin/sleep 0.3
    fi
    if [[ "${SNIP_SNAP_TEST_HANG:-}" == YES ]]; then
        # A nested owned command that ignores TERM, like the Simulator boot tests run.
        /usr/bin/ruby "${0:A:h}/owned-command.rb" 0 "$lanes/nested-marker" /bin/zsh -c \
            '"'"'trap "" TERM; print -r -- $$ > "$1"; /bin/sleep 60'"'"' nested "$lanes/nested-pid" &
        await nested-pid
        print -r -- $$ > "$lanes/hung-policy-pid"
        wait
    fi
fi
print -r -- "policy:${0:t}" >> "$SNIP_SNAP_TEST_CALLS"
[[ -z "$lanes" || "${0:t}" != ci-simulator-crash-reports-tests.sh ]] || /usr/bin/touch "$lanes/policy-finished"
print -r -- "policyargs:${0:t}:$*" >> "$SNIP_SNAP_TEST_CALLS"' > "$fixture/scripts/${policy:t}"
    /bin/chmod +x "$fixture/scripts/${policy:t}"
done

cat > "$fixture/scripts/cloudkit-schema-tests.rb" <<'RUBY'
File.open(ENV.fetch('SNIP_SNAP_TEST_CALLS'), 'a') { |file| file.puts('policy:cloudkit-schema-tests.rb') }
if ENV['SNIP_SNAP_TEST_FAILURE'] == 'cloudkit-schema'
  # The policy lane ends here; with the package lane ending last, it is still running now.
  lanes = ENV['SNIP_SNAP_TEST_LANES']
  File.write(File.join(lanes, 'policy-finished'), '') if lanes
  exit 41
end
RUBY

cat > "$fixture/scripts/share-fixture-tests.py" <<'PYTHON'
import os
with open(os.environ['SNIP_SNAP_TEST_CALLS'], 'a') as output:
    output.write('policy:share-fixture-tests.py\n')
PYTHON

cat > "$test_root/bin/swift" <<'SWIFT'
#!/bin/zsh
print -r -- "swift:$*" >> "$SNIP_SNAP_TEST_CALLS"
lanes="${SNIP_SNAP_TEST_LANES:-}"
if [[ -n "$lanes" ]]; then
    await() {
        for attempt in {1..100}; do
            eval "$1" && return 0
            /bin/sleep 0.05
        done
        exit 89
    }
    await '[[ -e "$lanes/policy-started" ]]'
    # The policy lane's lines reach the run's output, prefixed, while that lane is still running.
    # -q matters: this stub's stdout is that same output file.
    await '/usr/bin/grep -qFx "policy: policy-output:release-policy-tests.sh" "$SNIP_SNAP_TEST_OUTPUT" &&
        /usr/bin/grep -qFx "policy: policy-error:release-policy-tests.sh" "$SNIP_SNAP_TEST_OUTPUT"'
    /usr/bin/touch "$lanes/package-started"
    if [[ "${SNIP_SNAP_TEST_LATE_LANE:-}" == package ]]; then
        await '[[ -e "$lanes/policy-finished" ]]'
        /bin/sleep 0.3
    fi
    if [[ "${SNIP_SNAP_TEST_HANG:-}" == YES ]]; then
        # Like SwiftPM, run the tests in a group of their own and stop them only on INT.
        test_pid="$(/usr/bin/ruby -e 'pid = Process.spawn("/bin/sleep", "60", pgroup: true, [:in, :out, :err] => File::NULL); Process.detach(pid); print pid')"
        [[ "$test_pid" == <-> ]] && /bin/kill -0 "$test_pid" || exit 87
        trap '/bin/kill -TERM -- "-$test_pid"; exit 130' INT
        print -r -- "$test_pid" > "$lanes/hung-package-pid"
        while /bin/kill -0 "$test_pid" 2>/dev/null; do /bin/sleep 0.05; done
    fi
    print -r -- package-finished >> "$SNIP_SNAP_TEST_CALLS"
    /usr/bin/touch "$lanes/package-finished"
fi
[[ "${SNIP_SNAP_TEST_FAILURE:-}" != package ]] || exit 42
SWIFT

cat > "$test_root/bin/xcodebuild" <<'XCODEBUILD'
#!/bin/zsh
set -euo pipefail
print -r -- "xcodebuild:$*" >> "$SNIP_SNAP_TEST_CALLS"
derived_data=""
scheme=""
action="${@[-1]}"
while (( $# )); do
    case "$1" in
        -derivedDataPath) derived_data="$2"; shift 2 ;;
        -scheme) scheme="$2"; shift 2 ;;
        -DVTSimulatorSetLocation=*) print -r -- "setlocation:$action:$1" >> "$SNIP_SNAP_TEST_CALLS"; shift ;;
        *) shift ;;
    esac
done
[[ "$scheme" != SnipSnap ]] || print -r -- "test-runner-ci:${TEST_RUNNER_CI:-}" >> "$SNIP_SNAP_TEST_CALLS"
if [[ "$scheme" == SnipSnap && -n "${SNIP_SNAP_TEST_HOST_IDENTIFIER:-}" ]]; then
    host="$derived_data/Build/Products/Debug/Stub Host.app/Contents"
    /bin/mkdir -p "$host"
    print -r -- "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>$SNIP_SNAP_TEST_HOST_IDENTIFIER</string></dict></plist>" \
        > "$host/Info.plist"
    /usr/bin/defaults write "$SNIP_SNAP_TEST_HOST_IDENTIFIER" written-by-the-test-host -bool YES
fi
# SCHEME fails its test run; SCHEME:build fails building for testing instead.
failure_phase=test
[[ "$action" == build-for-testing ]] && failure_phase=build
if [[ "${SNIP_SNAP_TEST_FAILURE:-}" == "$scheme" && "$failure_phase" == test
    || "${SNIP_SNAP_TEST_FAILURE:-}" == "$scheme:$failure_phase" ]]; then
    /bin/mkdir -p "$derived_data/Logs/Test/Failure.xcresult"
    print -r -- 'failure attachment evidence' > "$derived_data/Logs/Test/Failure.xcresult/evidence.txt"
    if [[ "${SNIP_SNAP_TEST_LARGE_RESULT:-}" == YES ]]; then
        /usr/sbin/mkfile -n 201m "$derived_data/Logs/Test/Failure.xcresult/large-attachment"
    fi
    exit 65
fi
if [[ "$scheme" == SnipSnap && -n "${SNIP_SNAP_TEST_STORE_RECEIPTS:-}" ]]; then
    store_path="$TEST_RUNNER_SNIP_SNAP_STORE_PATH"
    diagnostics_path="$TEST_RUNNER_SNIP_SNAP_DIAGNOSTICS_DIRECTORY"
    [[ "$SNIP_SNAP_STORE_PATH" == "$store_path" ]]
    if [[ -e "$store_path" || -e "$diagnostics_path/sentinel" ]]; then
        print -u2 'A cached build reused a previous test store or diagnostics.'
        exit 90
    fi
    /bin/mkdir -p "${store_path:h}" "$diagnostics_path"
    print -r -- 'test store sentinel' > "$store_path"
    print -r -- 'test diagnostics sentinel' > "$diagnostics_path/sentinel"
    print -r -- "$derived_data"$'\t'"$store_path"$'\t'"$diagnostics_path" >> "$SNIP_SNAP_TEST_STORE_RECEIPTS"
fi
if [[ "$scheme" == SnipSnapiOS && "$action" == build-for-testing ]]; then
    app="$derived_data/Build/Products/Debug-iphonesimulator/Snip Snap iOS.app"
    extension="$app/PlugIns/SnipSnapShareExtension.appex"
    /bin/mkdir -p "$extension"
    /usr/bin/touch "$app/Snip Snap iOS" "$app/PrivacyInfo.xcprivacy" \
        "$extension/Info.plist" "$extension/SnipSnapShareExtension" \
        "$extension/PrivacyInfo.xcprivacy"
    if [[ -n "${SNIP_SNAP_TEST_MISSING_FILE:-}" ]]; then
        /bin/rm -rf "$app/$SNIP_SNAP_TEST_MISSING_FILE"
    fi
fi
XCODEBUILD
cat > "$test_root/bin/xcrun" <<'XCRUN'
#!/bin/zsh
print -r -- "xcrun:$*" >> "$SNIP_SNAP_TEST_CALLS"
[[ "${SNIP_SNAP_TEST_SUMMARY_FAILURE:-}" != YES ]]
XCRUN
/bin/chmod +x "$test_root/bin/swift" "$test_root/bin/xcodebuild" "$test_root/bin/xcrun"

print -r -- '#!/bin/zsh
print -r -- "boot:$*" >> "$SNIP_SNAP_TEST_CALLS"
[[ "$1" == --udid && "${SNIP_SNAP_TEST_BOOT_FAILURE:-}" == YES ]] && exit 1
print -r -- STUB-SIMULATOR' > "$fixture/scripts/ci-boot-ios-simulator.sh"
/bin/chmod +x "$fixture/scripts/ci-boot-ios-simulator.sh"
print -r -- '#!/bin/zsh
print -r -- "crash-reports:$*" >> "$SNIP_SNAP_TEST_CALLS"' > "$fixture/scripts/ci-simulator-crash-reports.sh"
/bin/chmod +x "$fixture/scripts/ci-simulator-crash-reports.sh"

# A stub SimLock CLI marks a Mac that shares simulators; test.sh must never call it.
/bin/mkdir -p "$test_root/simlock-bin"
print -r -- '#!/bin/zsh
print -r -- "simlock:$*" >> "$SNIP_SNAP_TEST_CALLS"' > "$test_root/simlock-bin/simlock"
/bin/chmod +x "$test_root/simlock-bin/simlock"

export SNIP_SNAP_TEST_CALLS="$test_root/calls"
export SNIP_SNAP_TEST_OUTPUT="$test_root/output"
# System tools only, so a SimLock CLI installed on this Mac stays out of the runs below.
export PATH="$test_root/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset SNIP_SNAP_DERIVED_DATA SNIP_SNAP_IOS_TEST_DESTINATION SIMLOCK_IOS_DEVICE_SET
unset SNIP_SNAP_TEST_FAILURE SNIP_SNAP_TEST_MISSING_FILE

run_tests() {
    : > "$SNIP_SNAP_TEST_CALLS"
    "$fixture/scripts/test.sh" "$@" > "$SNIP_SNAP_TEST_OUTPUT" 2>&1
}

assert_groups() {
    local common="$1" mac="$2" ios="$3"
    [[ "$(/usr/bin/grep -c '^policy:cloudkit-schema-tests.rb$' "$SNIP_SNAP_TEST_CALLS" || true)" == "$common" ]]
    [[ "$(/usr/bin/grep -c '^swift:' "$SNIP_SNAP_TEST_CALLS" || true)" == "$common" ]]
    [[ "$(/usr/bin/grep -c '^policy:release-policy-tests.sh$' "$SNIP_SNAP_TEST_CALLS" || true)" == "$common" ]]
    [[ "$(/usr/bin/grep -c '^policy:share-fixture-tests.py$' "$SNIP_SNAP_TEST_CALLS" || true)" == "$common" ]]
    [[ "$(/usr/bin/grep -c -- '-scheme SnipSnap ' "$SNIP_SNAP_TEST_CALLS" || true)" == "$mac" ]]
    # The iOS group builds for testing, then tests that build without rebuilding.
    [[ "$(/usr/bin/grep -c -- '-scheme SnipSnapiOS .* build-for-testing$' "$SNIP_SNAP_TEST_CALLS" || true)" == "$ios" ]]
    [[ "$(/usr/bin/grep -c -- '-scheme SnipSnapiOS .* test-without-building$' "$SNIP_SNAP_TEST_CALLS" || true)" == "$ios" ]]
    [[ "$(/usr/bin/grep -c '^xcodebuild:' "$SNIP_SNAP_TEST_CALLS" || true)" == "$(( mac + 2 * ios ))" ]]
}

run_tests
assert_groups 1 1 1
# A run claims one DerivedData folder, keeps the Mac and iOS builds apart in it, blanks the
# CloudKit container for tests, and removes the folder when it exits.
derived_paths=("${(@f)$(/usr/bin/awk '/^xcodebuild:/ {
    for (i = 1; i < NF; i += 1) if ($i == "-derivedDataPath") print $(i + 1)
}' "$SNIP_SNAP_TEST_CALLS")}")
(( ${#derived_paths} == 3 ))
[[ "${derived_paths[1]}" == /private/tmp/snip-snap-derived-data.*/mac ]]
[[ "${derived_paths[2]}" == "${derived_paths[1]:h}/ios" ]]
[[ "${derived_paths[3]}" == "${derived_paths[2]}" ]]
[[ ! -e "${derived_paths[1]:h}" ]]
[[ "$(/usr/bin/grep -c '^xcodebuild:.* SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER= ' "$SNIP_SNAP_TEST_CALLS")" == 3 ]]
run_tests --mac-only
assert_groups 1 1 0
if /usr/bin/grep -q -- '-test-timeouts-enabled' "$SNIP_SNAP_TEST_CALLS"; then
    print -u2 "Only the iOS app tests may set XCTest timeouts."
    exit 1
fi
CI=false run_tests --mac-only
/usr/bin/grep -Fx 'policyargs:tracked-input-policy.sh:--include-untracked' "$SNIP_SNAP_TEST_CALLS" >/dev/null
CI=true run_tests --mac-only
/usr/bin/grep -Fx 'policyargs:tracked-input-policy.sh:' "$SNIP_SNAP_TEST_CALLS" >/dev/null
# Without this, the Mac tests that need a key window would skip on CI and still pass.
/usr/bin/grep -Fx 'test-runner-ci:true' "$SNIP_SNAP_TEST_CALLS" >/dev/null

# A change that can't affect the package or Mac app runs only the policy checks, and still fails with them.
run_tests --policy-only
for policy_call in cloudkit-schema-tests.rb release-policy-tests.sh share-fixture-tests.py tracked-input-policy.sh; do
    /usr/bin/grep -Fx "policy:$policy_call" "$SNIP_SNAP_TEST_CALLS" >/dev/null
done
if /usr/bin/grep -Eq '^(swift|xcodebuild):' "$SNIP_SNAP_TEST_CALLS"; then
    print -u2 'Policy-only tests ran package or app tests.'
    exit 1
fi
if SNIP_SNAP_TEST_FAILURE=cloudkit-schema run_tests --policy-only; then
    print -u2 'Policy-only tests hid a policy failure.'
    exit 1
fi

# The policy checks run beside the package tests, and the Mac app tests start only after both pass.
run_lanes() {
    /bin/rm -rf "$test_root/lanes"
    /bin/mkdir -p "$test_root/lanes"
    SNIP_SNAP_TEST_LANES="$test_root/lanes" run_tests "$@"
}
for late_lane in policy package; do
    if ! SNIP_SNAP_TEST_LATE_LANE="$late_lane" run_lanes --mac-only; then
        /bin/cat "$SNIP_SNAP_TEST_OUTPUT" >&2
        print -u2 "The policy checks did not run beside the package tests (the $late_lane lane ending last)."
        exit 1
    fi
    assert_groups 1 1 0
    /usr/bin/ruby -e '
      calls = File.readlines(ARGV.fetch(0), chomp: true)
      mac_app = calls.index { |line| line.include?("-scheme SnipSnap ") }
      lane_ends = ["package-finished", "policy:ci-simulator-crash-reports-tests.sh"].map { |line| calls.index(line) }
      abort "Mac app tests started before both lanes ended: #{calls.inspect}" unless
        mac_app && lane_ends.all? { |index| index && index < mac_app }
    ' "$SNIP_SNAP_TEST_CALLS"
done
# A failure in either lane keeps its status, waits for the other lane, and skips the Mac app tests.
for failure late_lane other_lane_end in \
    cloudkit-schema:41 package package-finished \
    package:42 policy policy:ci-simulator-crash-reports-tests.sh
do
    if SNIP_SNAP_TEST_FAILURE="${failure%:*}" SNIP_SNAP_TEST_LATE_LANE="$late_lane" run_lanes --mac-only; then
        print -u2 "Test runner hid a ${failure%:*} failure beside the other lane."
        exit 1
    else
        lane_status=$?
    fi
    [[ "$lane_status" == "${failure#*:}" ]] || {
        print -u2 "A ${failure%:*} failure exited $lane_status, not ${failure#*:}."
        exit 1
    }
    /usr/bin/grep -Fx -- "$other_lane_end" "$SNIP_SNAP_TEST_CALLS" >/dev/null || {
        print -u2 "The runner exited on a ${failure%:*} failure before the other lane finished."
        exit 1
    }
    if /usr/bin/grep -q -- '-scheme SnipSnap ' "$SNIP_SNAP_TEST_CALLS"; then
        print -u2 "Mac app tests ran after a ${failure%:*} failure."
        exit 1
    fi
done
# A cancelled run stops both lanes, including a nested owned command that ignores TERM, while
# both are still running: Ctrl-C reaches the run's process group, and a CI cancel can signal the runner alone.
# A second signal during cleanup, a repeated Ctrl-C or a CI cancel's TERM, keeps the first one's status.
# --policy-only runs the policy lane alone, and a cancel stops it the same way.
for cancel in group:INT:130 runner:TERM:143 group:INT+group:INT:130 group:INT+runner:TERM:130 \
    policy-only:group:INT:130 policy-only:runner:TERM:143; do
    cancel_group=--mac-only
    hung_lanes=(hung-policy-pid hung-package-pid nested-pid)
    policy_only=NO
    if [[ "$cancel" == policy-only:* ]]; then
        cancel="${cancel#policy-only:}"
        cancel_group=--policy-only
        hung_lanes=(hung-policy-pid nested-pid)
        policy_only=YES
    fi
    /bin/rm -rf "$test_root/lanes"
    /bin/mkdir -p "$test_root/lanes"
    : > "$SNIP_SNAP_TEST_CALLS"
    cancel_status="$(SNIP_SNAP_TEST_LANES="$test_root/lanes" SNIP_SNAP_TEST_HANG=YES \
        SNIP_SNAP_TEST_POLICY_ONLY="$policy_only" SNIP_SNAP_TEST_HUNG="${hung_lanes[1,-2]}" /usr/bin/ruby -e '
      signals = ARGV.shift.split("+").map { |entry| entry.split(":") }
      # The fixture runs in a group of its own, so pass on a cancel of this check and never KILL it:
      # its runner has to stop its lanes itself.
      pid = nil
      cancelled = nil
      %w[INT TERM].each { |name| Signal.trap(name) { cancelled = name; Process.kill("TERM", pid) if pid } }
      pid = Process.spawn(*ARGV, pgroup: true, out: ENV.fetch("SNIP_SNAP_TEST_OUTPUT"), err: [:child, :out])
      stop_fixture = lambda do |reason|
        begin
          Process.kill("TERM", pid)
        rescue Errno::ESRCH
        end
        Process.wait(pid)
        abort reason
      end
      hung = ENV.fetch("SNIP_SNAP_TEST_HUNG").split.map { |name| File.join(ENV.fetch("SNIP_SNAP_TEST_LANES"), name) }
      200.times { break if cancelled || hung.all? { |path| File.size?(path) }; sleep 0.05 }
      stop_fixture.call("this check was cancelled (#{cancelled})") if cancelled
      stop_fixture.call("the lanes never hung") unless hung.all? { |path| File.size?(path) }
      signals.each_with_index do |(target, signal), index|
        sleep 0.5 if index > 0
        Process.kill(signal, target == "group" ? -pid : pid)
      end
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      _, status = Process.wait2(pid)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      abort "the runner took #{elapsed.round(1)}s to stop" if elapsed > 15
      print status.exitstatus || 128 + status.termsig
    ' "${cancel%:*}" "$fixture/scripts/test.sh" "$cancel_group")"
    [[ "$cancel_status" == "${cancel##*:}" ]] || {
        print -u2 "A ${cancel%:*} cancel exited $cancel_status, not ${cancel##*:}."
        exit 1
    }
    for hung in "${hung_lanes[@]}"; do
        hung_pid="$(<"$test_root/lanes/$hung")"
        if /bin/kill -0 "$hung_pid" 2>/dev/null; then
            /bin/kill -KILL "$hung_pid"
            print -u2 "A ${cancel%:*} cancel left ${hung%-pid} running."
            exit 1
        fi
    done
    if /usr/bin/grep -q -- '-scheme SnipSnap ' "$SNIP_SNAP_TEST_CALLS"; then
        print -u2 "Mac app tests ran after a ${cancel%:*} cancel."
        exit 1
    fi
done
unset SNIP_SNAP_TEST_LATE_LANE

run_tests --ios-only
assert_groups 0 0 1
/usr/bin/grep -F -- '-only-testing:SnipSnapiOSTests test-without-building' "$SNIP_SNAP_TEST_CALLS" >/dev/null
# Building for testing keeps every scheme test target compiling, including the UI tests that aren't run.
if /usr/bin/grep -q -- '-only-testing.* build-for-testing$' "$SNIP_SNAP_TEST_CALLS"; then
    print -u2 "The iOS build must compile every test target, not only the tests it runs."
    exit 1
fi
/usr/bin/grep -F -- '-parallel-testing-enabled NO' "$SNIP_SNAP_TEST_CALLS" >/dev/null
/usr/bin/grep -F -- '-test-timeouts-enabled YES -default-test-execution-time-allowance 180 ' "$SNIP_SNAP_TEST_CALLS" >/dev/null
/usr/bin/grep -F -- 'CODE_SIGNING_ALLOWED=NO' "$SNIP_SNAP_TEST_CALLS" >/dev/null
CI=true run_tests --ios-only
# CI finds the Simulator, builds while it is still shut down, then boots it and tests on it.
/usr/bin/ruby -e '
  calls = File.readlines(ARGV.fetch(0), chomp: true).map do |line|
    case line
    when "boot:--find-only iPhone 18 Pro" then :find
    when "boot:--udid STUB-SIMULATOR" then :boot
    when "crash-reports:after-boot" then :crash_reports
    when /\Axcodebuild:.* -destination platform=iOS Simulator,id=STUB-SIMULATOR .* build-for-testing\z/ then :build
    when /\Axcodebuild:.* -destination platform=iOS Simulator,id=STUB-SIMULATOR .* test-without-building\z/ then :test
    else line
    end
  end.reject { |call| call.is_a?(String) && call.start_with?("xcrun:") }
  expected = %i[find build boot crash_reports test]
  abort "CI iOS order was #{calls.inspect}, expected #{expected.inspect}" unless calls == expected
' "$SNIP_SNAP_TEST_CALLS"
# A failed build keeps its status and evidence, and never boots or tests.
if SNIP_SNAP_TEST_FAILURE=SnipSnapiOS:build CI=true run_tests --ios-only; then
    print -u2 "Test runner hid an iOS build failure."
    exit 1
else
    [[ $? == 65 ]]
fi
if /usr/bin/grep -q '^boot:--udid\|test-without-building$' "$SNIP_SNAP_TEST_CALLS"; then
    print -u2 "CI booted or tested after the iOS build failed."
    exit 1
fi
/usr/bin/grep -Fx 'failure attachment evidence' "$fixture"/artifacts/test-failures/ios.*/*/evidence.txt >/dev/null
/bin/rm -rf "$fixture/artifacts"
# A failed CI boot fails the run before any test starts.
if SNIP_SNAP_TEST_BOOT_FAILURE=YES CI=true run_tests --ios-only; then
    print -u2 "Test runner hid a failed Simulator boot."
    exit 1
fi
if /usr/bin/grep -q 'test-without-building$' "$SNIP_SNAP_TEST_CALLS"; then
    print -u2 "CI tested after the Simulator failed to boot."
    exit 1
fi
assert_destination_without_boot() {
    if /usr/bin/grep -q '^boot:\|^crash-reports:' "$SNIP_SNAP_TEST_CALLS"; then
        print -u2 "Only CI runs on the default destination may boot a Simulator or list its crash reports."
        exit 1
    fi
    /usr/bin/grep -F -- "-destination $1 " "$SNIP_SNAP_TEST_CALLS" >/dev/null
}
CI=false run_tests --ios-only
assert_destination_without_boot 'platform=iOS Simulator,name=iPhone 18 Pro'
CI=true SNIP_SNAP_IOS_TEST_DESTINATION='platform=iOS Simulator,name=Chosen' run_tests --ios-only
assert_destination_without_boot 'platform=iOS Simulator,name=Chosen'
assert_no_set_location() {
    if /usr/bin/grep -q '^setlocation:' "$SNIP_SNAP_TEST_CALLS"; then
        print -u2 "Only a destination in a SimLock device set may name that set."
        exit 1
    fi
}
assert_no_set_location

# With SimLock installed, a local run never boots from Xcode's default set: it stops before any
# test and says how to run on a leased simulator.
simlock_path="$test_root/simlock-bin:$PATH"
for arguments in '--ios-only' '' '--without-mac-app-tests'; do
    if PATH="$simlock_path" CI=false run_tests ${=arguments}; then
        print -u2 "Test runner ran iOS tests outside SimLock: ${arguments:-full run}"
        exit 1
    else
        [[ $? == 2 ]]
    fi
    [[ ! -s "$SNIP_SNAP_TEST_CALLS" ]]
    /usr/bin/grep -F 'SimLock is installed, so run the iOS tests on a simulator you lease from it:' \
        "$test_root/output" >/dev/null
    /usr/bin/grep -F "SNIP_SNAP_IOS_TEST_DESTINATION='platform=iOS Simulator,id=<UDID>' SIMLOCK_IOS_DEVICE_SET='<device set>' ${(q)fixture}/scripts/test.sh" \
        "$test_root/output" >/dev/null
done
# A leased simulator runs in SimLock's device set, passed to xcodebuild as one argument.
simlock_set="$test_root/SimLock Devices/ios"
PATH="$simlock_path" CI=false SIMLOCK_IOS_DEVICE_SET="$simlock_set" \
    SNIP_SNAP_IOS_TEST_DESTINATION='platform=iOS Simulator,id=LEASED-SIMULATOR' run_tests --ios-only
assert_groups 0 0 1
assert_destination_without_boot "platform=iOS Simulator,id=LEASED-SIMULATOR -DVTSimulatorSetLocation=$simlock_set -derivedDataPath"
# Building and testing both look the simulator up in the same set.
[[ "$(/usr/bin/grep '^setlocation:' "$SNIP_SNAP_TEST_CALLS")" == \
    "setlocation:build-for-testing:-DVTSimulatorSetLocation=$simlock_set"$'\n'"setlocation:test-without-building:-DVTSimulatorSetLocation=$simlock_set" ]]
assert_simlock_not_called() {
    if /usr/bin/grep -q '^simlock:' "$SNIP_SNAP_TEST_CALLS"; then
        print -u2 "Test runner called SimLock itself."
        exit 1
    fi
}
assert_simlock_not_called
# A leased simulator in Xcode's default set needs only its destination.
PATH="$simlock_path" CI=false SNIP_SNAP_IOS_TEST_DESTINATION='platform=iOS Simulator,id=DEFAULT-SET-SIMULATOR' \
    run_tests --ios-only
assert_destination_without_boot 'platform=iOS Simulator,id=DEFAULT-SET-SIMULATOR -derivedDataPath'
assert_no_set_location
assert_simlock_not_called
# CI boots its own simulator in Xcode's default set, even with a SimLock set in the environment,
# and Mac-only runs need none.
PATH="$simlock_path" CI=true SIMLOCK_IOS_DEVICE_SET="$simlock_set" run_tests --ios-only
/usr/bin/grep -F -- '-destination platform=iOS Simulator,id=STUB-SIMULATOR -derivedDataPath ' "$SNIP_SNAP_TEST_CALLS" >/dev/null
assert_no_set_location
PATH="$simlock_path" CI=false run_tests --mac-only
assert_groups 1 1 0
assert_simlock_not_called
run_tests --without-mac-app-tests
assert_groups 1 0 1

export SNIP_SNAP_TEST_STORE_RECEIPTS="$test_root/store-receipts"
for attempt in 1 2; do
    if SNIP_SNAP_DERIVED_DATA="$test_root/cache" run_tests --mac-only; then
        :
    else
        cache_status=$?
        /bin/cat "$test_root/output" >&2
        exit "$cache_status"
    fi
done
/usr/bin/ruby - "$SNIP_SNAP_TEST_STORE_RECEIPTS" "$test_root/cache/mac" <<'RUBY'
rows = File.readlines(ARGV.fetch(0), chomp: true).map { |line| line.split("\t") }
abort 'Both cached invocations must run Mac tests' unless rows.length == 2
abort 'Both invocations must reuse the requested build cache' unless rows.all? { |row| row[0] == ARGV.fetch(1) }
abort 'Test stores must differ between invocations' unless rows.map { |row| row[1] }.uniq.length == 2
abort 'Diagnostics must differ between invocations' unless rows.map { |row| row[2] }.uniq.length == 2
rows.each do |_, store, diagnostics|
  abort 'Cached test evidence was deleted or overwritten' unless
    File.read(store).strip == 'test store sentinel' &&
    File.read(File.join(diagnostics, 'sentinel')).strip == 'test diagnostics sentinel'
end
RUBY
unset SNIP_SNAP_TEST_STORE_RECEIPTS

for arguments in '--unknown' '--mac-only --ios-only' '--policy-only --mac-only'; do
    if run_tests ${=arguments}; then
        print -u2 "Test runner accepted invalid arguments: $arguments"
        exit 1
    fi
    [[ ! -s "$SNIP_SNAP_TEST_CALLS" ]]
done

for failure in cloudkit-schema package SnipSnap SnipSnapiOS; do
    if SNIP_SNAP_TEST_FAILURE="$failure" run_tests; then
        print -u2 "Test runner hid a failure in $failure."
        exit 1
    fi
done

# The Mac test host runs under a bundle ID of its own, and test.sh removes its preferences after
# a passing or failing run. A global PRODUCT_BUNDLE_IDENTIFIER would give the test bundle that ID too.
for failure in '' SnipSnap; do
    if SNIP_SNAP_TEST_HOST_IDENTIFIER="$test_host_identifier" SNIP_SNAP_TEST_FAILURE="$failure" \
        run_tests --mac-only; then
        [[ -z "$failure" ]]
    else
        [[ -n "$failure" ]]
    fi
    /usr/bin/grep -F -- '-scheme SnipSnap ' "$SNIP_SNAP_TEST_CALLS" |
        /usr/bin/grep -F -- ' SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=$(inherited).testhost ' >/dev/null || {
        print -u2 "The Mac test host shares the app's bundle ID."
        exit 1
    }
    if /usr/bin/grep -E -- '^xcodebuild:.* PRODUCT_BUNDLE_IDENTIFIER=' "$SNIP_SNAP_TEST_CALLS" >/dev/null; then
        print -u2 "test.sh overrode PRODUCT_BUNDLE_IDENTIFIER for every target."
        exit 1
    fi
    if /usr/bin/defaults read "$test_host_identifier" >/dev/null 2>&1 ||
        [[ -e "$HOME/Library/Preferences/$test_host_identifier.plist" ]]; then
        print -u2 "test.sh left the Mac test host's preferences behind${failure:+ after a failure}."
        exit 1
    fi
done

# The failure runs above leave evidence; start each check below from none.
/bin/rm -rf "$fixture/artifacts"
for scheme in SnipSnap SnipSnapiOS; do
    test_group=--mac-only
    evidence_group=mac
    if [[ "$scheme" == SnipSnapiOS ]]; then
        test_group=--ios-only
        evidence_group=ios
    fi
    for summary_failure in YES NO; do
        if SNIP_SNAP_TEST_FAILURE="$scheme" SNIP_SNAP_TEST_SUMMARY_FAILURE="$summary_failure" run_tests "$test_group"; then
            print -u2 "Test runner hid a $scheme test failure while reporting it."
            exit 1
        else
            [[ $? == 65 ]]
        fi
        /usr/bin/grep -F 'xcrun:xcresulttool get test-results summary --path ' "$SNIP_SNAP_TEST_CALLS" >/dev/null || {
            print -u2 "Test runner did not report the $scheme failure summary."
            exit 1
        }
        result_path="$(/usr/bin/find "$fixture/artifacts/test-failures" -name evidence.txt -print | /usr/bin/head -n 1)"
        [[ -n "$result_path" ]]
        # CI uploads artifacts/test-failures/<group>.*, so the evidence must land there.
        [[ "$result_path" == "$fixture/artifacts/test-failures/$evidence_group".*/* ]]
        /usr/bin/grep -Fx 'failure attachment evidence' "$result_path" >/dev/null
        /usr/bin/grep -F 'Test failure evidence:' "$test_root/output" >/dev/null
        /bin/rm -rf "$fixture/artifacts"
    done
done

run_tests --ios-only
[[ ! -e "$fixture/artifacts/test-failures" ]]

if SNIP_SNAP_TEST_FAILURE=SnipSnapiOS SNIP_SNAP_TEST_LARGE_RESULT=YES run_tests --ios-only; then
    print -u2 'Test runner hid a failure with an oversized result bundle.'
    exit 1
else
    [[ $? == 65 ]]
fi
[[ -z "$(/usr/bin/find "$fixture/artifacts/test-failures" -name '*.xcresult' -print)" ]]
[[ -n "$(/usr/bin/find "$fixture/artifacts/test-failures" -name '*-summary.json' -print)" ]]
/usr/bin/grep -F '200 MiB' "$fixture"/artifacts/test-failures/*/omitted-bundles.txt >/dev/null
/bin/rm -rf "$fixture/artifacts"

print -r -- 'block evidence directory creation' > "$fixture/artifacts"
if SNIP_SNAP_TEST_FAILURE=SnipSnapiOS run_tests --ios-only; then
    print -u2 'Evidence persistence hid a test failure.'
    exit 1
else
    [[ $? == 65 ]]
fi
/bin/rm "$fixture/artifacts"

for missing_file in \
    'Snip Snap iOS' \
    'PrivacyInfo.xcprivacy' \
    'PlugIns/SnipSnapShareExtension.appex' \
    'PlugIns/SnipSnapShareExtension.appex/Info.plist' \
    'PlugIns/SnipSnapShareExtension.appex/SnipSnapShareExtension' \
    'PlugIns/SnipSnapShareExtension.appex/PrivacyInfo.xcprivacy'
do
    if SNIP_SNAP_TEST_MISSING_FILE="$missing_file" run_tests --ios-only; then
        print -u2 "Test runner accepted a bundle missing $missing_file."
        exit 1
    fi
    /usr/bin/grep -F 'iOS bundle check:' "$test_root/output" >/dev/null
done

/usr/bin/ruby -ryaml -rtmpdir -rfileutils - "$script_dir/../.github/workflows/ci.yml" <<'RUBY'
jobs = YAML.load_file(ARGV.fetch(0)).fetch('jobs')
# Each selection reaches the jobs under its own name, and a run that isn't a PR selects everything.
selection = %w[mac mac_tests ios]
abort 'Selection outputs must map one to one' unless
  jobs.fetch('changes').fetch('outputs') == selection.map { |name| [name, "${{ steps.select.outputs.#{name} }}"] }.to_h
select_step = jobs.fetch('changes').fetch('steps').find { |step| step['id'] == 'select' }
abort 'Selection must compare the PR base with its head' unless select_step['env'] == {
  'BASE_SHA' => '${{ github.event.pull_request.base.sha }}', 'HEAD_SHA' => '${{ github.event.pull_request.head.sha }}'
}
# No selection, test or gate step may ignore a failure or skip itself.
%w[changes mac ios test].each do |name|
  job = jobs.fetch(name)
  abort "#{name} must not ignore failures" if job.key?('continue-on-error') ||
    job.fetch('steps').any? { |step| step.key?('continue-on-error') }
  allowed_ifs = [nil, 'always()', 'failure() || cancelled()']
  abort "#{name} steps must not skip themselves" unless job.fetch('steps').all? { |step| allowed_ifs.include?(step['if']) }
  job.fetch('steps').each do |step|
    next unless step['if']
    abort "#{name} may run only reporting steps conditionally" unless step['uses'].to_s.start_with?('actions/upload-artifact@') ||
      step['run'] == './scripts/ci-simulator-crash-reports.sh after-tests'
  end
end
# A PR's selection runs ci-changes.rb on its base and head: a Mac-only change runs the Mac tests and skips iOS.
Dir.mktmpdir('snipsnap-ci-pr-select') do |root|
  git = ->(*args) { system('git', '-C', root, *args, out: File::NULL, err: File::NULL) or abort "git #{args.first} failed" }
  git.call('init', '-q')
  FileUtils.mkdir_p(File.join(root, 'scripts'))
  FileUtils.mkdir_p(File.join(root, 'SnipSnap'))
  FileUtils.cp(File.join(File.dirname(ARGV.fetch(0)), '../../scripts/ci-changes.rb'), File.join(root, 'scripts'))
  File.write(File.join(root, 'README.md'), "base\n")
  git.call('add', '.')
  git.call('-c', 'user.name=CI', '-c', 'user.email=ci@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'base')
  base = `git -C #{root} rev-parse HEAD`.strip
  File.write(File.join(root, 'SnipSnap/Panel.swift'), "// change\n")
  git.call('add', '.')
  git.call('-c', 'user.name=CI', '-c', 'user.email=ci@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'head')
  head = `git -C #{root} rev-parse HEAD`.strip
  # With the base and then the head checked out, the selection must use the SHAs it is given.
  [base, head].each do |checkout|
    git.call('checkout', '-q', checkout)
    output = File.join(root, 'output')
    File.write(output, '')
    environment = { 'GITHUB_EVENT_NAME' => 'pull_request', 'GITHUB_OUTPUT' => output }
    select_step.fetch('env').each do |name, expression|
      environment[name] = { '${{ github.event.pull_request.base.sha }}' => base,
                            '${{ github.event.pull_request.head.sha }}' => head }.fetch(expression)
    end
    system(environment, '/bin/bash', '--noprofile', '--norc', '-e', '-c', select_step.fetch('run'),
           chdir: root, out: File::NULL, err: File::NULL) or abort 'PR selection failed'
    abort 'A Mac-only PR must run the Mac tests and skip iOS' unless
      File.read(output).lines.map(&:chomp) == %w[mac=true mac_tests=true ios=false]
  end
end
Dir.mktmpdir('snipsnap-ci-select') do |root|
  output = File.join(root, 'output')
  system({ 'GITHUB_EVENT_NAME' => 'workflow_dispatch', 'GITHUB_OUTPUT' => output }, '/bin/bash', '--noprofile',
         '--norc', '-e', '-c', select_step.fetch('run'), out: File::NULL, err: File::NULL) or abort 'Manual selection failed'
  abort 'A manual run must select everything' unless
    File.read(output).lines.map(&:chomp).sort == selection.map { |name| "#{name}=true" }.sort
end
%w[mac ios].each do |group|
  job = jobs.fetch(group)
  abort "#{group} tests must depend only on selection" unless job['needs'] == 'changes'
  abort "#{group} tests must honor selection" unless job['if'] == "needs.changes.outputs.#{group} == 'true'"
  commands = job.fetch('steps').map { |step| step['run'] }.compact
  expected_commands = []
  expected_commands << 'xcodebuild -downloadComponent MetalToolchain' if group == 'ios'
  # The Mac job runs every Mac test unless selection explicitly says the change can't affect them.
  test_group = group == 'mac' ? '"$TEST_GROUP"' : "--#{group}-only"
  test_command = <<~SH
    set -o pipefail
    mkdir -p "$RUNNER_TEMP/snip-snap-ci"
    ./scripts/test.sh #{test_group} 2>&1 | tee "$RUNNER_TEMP/snip-snap-ci/#{group}-tests.log"
  SH
  test_env = group == 'mac' ? { 'TEST_GROUP' => "${{ needs.changes.outputs.mac_tests == 'false' && '--policy-only' || '--mac-only' }}" } : nil
  test_step = job.fetch('steps').find { |step| step['run'] == test_command }
  abort "#{group} must choose its test group from selection" unless test_step && test_step['env'] == test_env
  expected_commands << test_command
  expected_commands << './scripts/ci-simulator-crash-reports.sh after-tests' if group == 'ios'
  abort "#{group} must install its tools and run its test group without a second build" unless
    commands == expected_commands
  if group == 'ios'
    listing = job.fetch('steps').find { |step| step['run'] == expected_commands.last }
    abort 'ios must list Simulator crash reports even after a failure' unless listing['if'] == 'always()'
  end
  upload = job.fetch('steps').find { |step| step.fetch('uses', '').start_with?('actions/upload-artifact@') }
  abort "#{group} must preserve failed and interrupted output" unless upload && upload['if'] == 'failure() || cancelled()'
  crash_reports = group == 'ios' ? "artifacts/simulator-crash-reports/\n" : ''
  abort "#{group} must upload only its task-owned log and failure evidence" unless
    upload.fetch('with').fetch('path') ==
      "${{ runner.temp }}/snip-snap-ci/#{group}-tests.log\nartifacts/test-failures/#{group}.*\n#{crash_reports}"
  abort "#{group} must bound artifact retention" unless upload.fetch('with')['retention-days'] == 7
  Dir.mktmpdir('snipsnap-ci-output') do |root|
    Dir.mkdir(File.join(root, 'scripts'))
    File.write(File.join(root, 'scripts/test.sh'), "#!/bin/bash\necho \"test-output $*\"\necho test-error >&2\nexit 37\n")
    File.chmod(0755, File.join(root, 'scripts/test.sh'))
    system({ 'RUNNER_TEMP' => root, 'TEST_GROUP' => '--mac-only' }, '/bin/bash', '--noprofile', '--norc', '-e', '-c',
           test_command, chdir: root, out: File::NULL, err: File::NULL)
    abort "#{group} logging hid the test status" unless $?.exitstatus == 37
    output = File.read(File.join(root, 'snip-snap-ci', "#{group}-tests.log"))
    abort "#{group} logging lost output" unless output == "test-output --#{group}-only\ntest-error\n"
  end
end

gate = jobs.fetch('test')
abort 'The required check name changed' unless gate['name'] == 'Tests and iOS compile check'
abort 'The required check must wait for both jobs' unless gate.fetch('needs').sort == %w[changes ios mac]
abort 'The required check must run after failures' unless gate['if'] == 'always()'
step = gate.fetch('steps').find { |entry| entry['run'] }
abort 'The required check must read both job results' unless step.fetch('env') == {
  'CHANGES_RESULT' => '${{ needs.changes.result }}',
  'MAC_REQUIRED' => '${{ needs.changes.outputs.mac }}',
  'MAC_TESTS_REQUIRED' => '${{ needs.changes.outputs.mac_tests }}',
  'IOS_REQUIRED' => '${{ needs.changes.outputs.ios }}',
  'MAC_RESULT' => '${{ needs.mac.result }}',
  'IOS_RESULT' => '${{ needs.ios.result }}'
}
['true', 'false', ''].repeated_permutation(3) do |mac_required, mac_tests_required, ios_required|
  %w[success failure cancelled skipped].repeated_permutation(3) do |changes, mac, ios|
    passed = system(
      { 'CHANGES_RESULT' => changes, 'MAC_REQUIRED' => mac_required, 'MAC_TESTS_REQUIRED' => mac_tests_required,
        'IOS_REQUIRED' => ios_required, 'MAC_RESULT' => mac, 'IOS_RESULT' => ios },
      '/bin/bash', '--noprofile', '--norc', '-e', '-c', step.fetch('run'),
      out: File::NULL, err: File::NULL
    )
    # Only a docs-only change skips the Mac job, and a missing selection fails.
    consistent = mac_required == 'true' ? mac_tests_required != '' : mac_tests_required == 'false' && ios_required == 'false'
    expected = changes == 'success' && consistent &&
      [mac_required, mac_tests_required, ios_required].none?(&:empty?) &&
      mac == (mac_required == 'true' ? 'success' : 'skipped') &&
      ios == (ios_required == 'true' ? 'success' : 'skipped')
    abort "Wrong required check: #{[changes, mac_required, mac_tests_required, mac, ios_required, ios]}" unless passed == expected
  end
end
%w[MAC_REQUIRED MAC_TESTS_REQUIRED IOS_REQUIRED].each do |missing|
  environment = { 'CHANGES_RESULT' => 'success', 'MAC_REQUIRED' => 'true', 'MAC_TESTS_REQUIRED' => 'true', 'IOS_REQUIRED' => 'true',
                  'MAC_RESULT' => 'success', 'IOS_RESULT' => 'success' }
  environment[missing] = ''
  abort 'Missing selection passed the gate' if system(environment, '/bin/bash', '-e', '-c',
    step.fetch('run'), out: File::NULL, err: File::NULL)
end
workflow = YAML.load_file(ARGV.fetch(0))
events = workflow.fetch('on', workflow[true])
abort 'Main must not run duplicate CI' if events.key?('push')
abort 'PR checks must not be path-filtered at workflow level' unless events.key?('pull_request') &&
  events['pull_request'].nil?

RUBY

/usr/bin/ruby -ryaml - "$script_dir/../.github/workflows" <<'RUBY'
# Beta prepare checks out the candidate's own commit, which may predate the Xcode action, and
# needs no Xcode to decide whether that commit is still current.
xcode_free = ['beta.yml prepare']
Dir[File.join(ARGV.fetch(0), '*.yml')].each do |path|
  YAML.load_file(path).fetch('jobs').each do |name, job|
    next if job.fetch('runs-on').start_with?('ubuntu-')
    label = "#{File.basename(path)} #{name}"
    abort "#{label} must run on the Xcode 27 image" unless job['runs-on'] == 'xcode-27'
    abort "#{label} must set a job time limit" unless job['timeout-minutes'].is_a?(Integer)
    steps = job.fetch('steps')
    if xcode_free.include?(label)
      abort "#{label} must stay free of Xcode" if
        steps.any? { |step| step['uses'] == './.github/actions/xcode' || step['run'].to_s.match?(/\b(xcodebuild|xcrun|swift)\b/) }
      next
    end
    first, second = steps
    abort "#{label} must select Xcode right after checkout" unless
      first.fetch('uses', '').start_with?('actions/checkout@') && second['uses'] == './.github/actions/xcode'
  end
end
RUBY

print "Test runner checks passed."
