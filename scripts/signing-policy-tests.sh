#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
repo_dir="${script_dir:h}"
source "$script_dir/signing-policy.sh"

test_root="$(/usr/bin/mktemp -d /private/tmp/snip-snap-signing-policy.XXXXXX)"
cleanup() {
    [[ "$test_root" == /private/tmp/snip-snap-signing-policy.* ]] && /bin/rm -rf "$test_root"
}
trap cleanup EXIT

fail_test() {
    print -u2 "signing policy test failed: $1"
    exit 1
}

assert_succeeds() {
    "$@" >/dev/null 2>&1 || fail_test "expected success: $*"
}

assert_fails_with_all() {
    local output
    local expected
    local command="$1"
    shift
    if output="$(eval "$command" 2>&1)"; then
        fail_test "expected failure: $command"
    fi
    for expected in "$@"; do
        [[ "$output" == *"$expected"* ]] || \
            fail_test "missing failure item $expected"
    done
}

# Clean checkouts have no web client. Official archives must carry the
# configured identifier and must never use the Development environment.
web_info="$test_root/web-client.plist"
/usr/bin/plutil -create xml1 "$web_info"
(
    unset SNIP_SNAP_CI_WEB_API_TOKEN
    assert_succeeds signing_policy_verify_web_client "$web_info"
    export SNIP_SNAP_CI_WEB_API_TOKEN=fixture-client
    assert_fails_with_all 'signing_policy_verify_web_client "$web_info"' "Production CloudKit web client"
    /usr/bin/plutil -insert SnipSnapCloudKitWebAPIToken -string fixture-client "$web_info"
    /usr/bin/plutil -insert SnipSnapCloudKitEnvironment -string Development "$web_info"
    assert_fails_with_all 'signing_policy_verify_web_client "$web_info"' "Production CloudKit web client"
    /usr/bin/plutil -replace SnipSnapCloudKitEnvironment -string Production "$web_info"
    assert_succeeds signing_policy_verify_web_client "$web_info"
    SNIP_SNAP_CI_WEB_API_TOKEN=other-client
    assert_fails_with_all 'signing_policy_verify_web_client "$web_info"' "Production CloudKit web client"
)

entitlements="$test_root/Fake.entitlements"
/usr/bin/plutil -create xml1 "$entitlements"
/usr/bin/plutil -insert 'com\.apple\.security\.application-groups' \
    -json '["group.org.example.snipsnap"]' "$entitlements"
/usr/bin/plutil -insert 'com\.apple\.developer\.icloud-container-identifiers' \
    -json '["iCloud.org.example.snipsnap"]' "$entitlements"
/usr/bin/plutil -insert 'com\.apple\.developer\.icloud-services' \
    -json '["CloudKit"]' "$entitlements"
/usr/bin/plutil -insert 'com\.apple\.developer\.icloud-container-environment' \
    -string Development "$entitlements"
/usr/bin/plutil -insert aps-environment -string development "$entitlements"
/usr/bin/plutil -insert 'com\.apple\.developer\.aps-environment' \
    -string development "$entitlements"
complete="$test_root/complete-settings.txt"
print '    DEVELOPMENT_TEAM = FAKE123456' > "$complete"
print '    PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap' >> "$complete"
print '    SNIP_SNAP_APP_GROUP_IDENTIFIER = group.org.example.snipsnap' >> "$complete"
print '    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER = iCloud.org.example.snipsnap' >> "$complete"
print '    CODE_SIGN_ENTITLEMENTS = Fake.entitlements' >> "$complete"

share_entitlements_dir="$test_root/SnipSnapShareExtension"
/bin/mkdir -p "$share_entitlements_dir"
share_entitlements="$share_entitlements_dir/SnipSnapShareExtension.entitlements"
/usr/bin/plutil -create xml1 "$share_entitlements"
/usr/bin/plutil -insert 'com\.apple\.security\.application-groups' \
    -json '["$(SNIP_SNAP_APP_GROUP_IDENTIFIER)"]' "$share_entitlements"

assert_succeeds signing_policy_preflight cloud "$complete" "$test_root" SnipSnap
assert_succeeds signing_policy_preflight device "$complete" "$test_root" SnipSnapiOS

production_entitlements="$test_root/Production.entitlements"
/bin/cp "$entitlements" "$production_entitlements"
/usr/bin/plutil -replace 'com\.apple\.developer\.icloud-container-environment' \
    -string Production "$production_entitlements"
/usr/bin/plutil -replace aps-environment -string production "$production_entitlements"
/usr/bin/plutil -replace 'com\.apple\.developer\.aps-environment' \
    -string production "$production_entitlements"
production_settings="$test_root/production-settings.txt"
/bin/cp "$complete" "$production_settings"
/usr/bin/sed -i '' 's/Fake.entitlements/Production.entitlements/' "$production_settings"
assert_fails_with_all \
    "signing_policy_preflight cloud '$production_settings' '$test_root' SnipSnap" \
    'CloudKit Development environment entitlement'
assert_succeeds signing_policy_preflight \
    testflight "$production_settings" "$test_root" SnipSnapiOS
assert_fails_with_all \
    "signing_policy_preflight testflight '$complete' '$test_root' SnipSnapiOS" \
    'CloudKit Production environment entitlement'

empty_entitlements="$test_root/Empty.entitlements"
/usr/bin/plutil -create xml1 "$empty_entitlements"
empty_settings="$test_root/empty-entitlements-settings.txt"
/bin/cp "$complete" "$empty_settings"
/usr/bin/sed -i '' 's/Fake.entitlements/Empty.entitlements/' "$empty_settings"
assert_fails_with_all \
    "signing_policy_preflight cloud '$empty_settings' '$test_root' SnipSnap" \
    'App Group entitlement' \
    'CloudKit container entitlement' \
    'CloudKit service entitlement' \
    'Apple Push Notification environment entitlement'

wrong_entitlements="$test_root/Wrong.entitlements"
/usr/bin/plutil -create xml1 "$wrong_entitlements"
/usr/bin/plutil -insert 'com\.apple\.security\.application-groups' \
    -json '["group.org.example.other"]' "$wrong_entitlements"
wrong_cloudkit_container="iCloud.""org.example.other"
/usr/bin/plutil -insert 'com\.apple\.developer\.icloud-container-identifiers' \
    -json "[\"$wrong_cloudkit_container\"]" "$wrong_entitlements"
/usr/bin/plutil -insert 'com\.apple\.developer\.icloud-services' \
    -json '["CloudDocuments"]' "$wrong_entitlements"
wrong_settings="$test_root/wrong-entitlements-settings.txt"
/bin/cp "$complete" "$wrong_settings"
/usr/bin/sed -i '' 's/Fake.entitlements/Wrong.entitlements/' "$wrong_settings"
assert_fails_with_all \
    "signing_policy_preflight device '$wrong_settings' '$test_root' SnipSnapiOS" \
    'App Group entitlement' \
    'CloudKit container entitlement' \
    'CloudKit service entitlement'

corrupt_entitlements="$test_root/Corrupt.entitlements"
print 'not a plist' > "$corrupt_entitlements"
corrupt_settings="$test_root/corrupt-entitlements-settings.txt"
/bin/cp "$complete" "$corrupt_settings"
/usr/bin/sed -i '' 's/Fake.entitlements/Corrupt.entitlements/' "$corrupt_settings"
assert_fails_with_all \
    "signing_policy_preflight cloud '$corrupt_settings' '$test_root' SnipSnap" \
    'valid entitlement plist'

fake_xcodebuild="$test_root/fake-xcodebuild"
fake_xcodebuild_args="$test_root/fake-xcodebuild-args"
print -r -- '#!/bin/zsh
print -r -- "$@" >> "$SNIP_SNAP_FAKE_XCODEBUILD_ARGS"
target=SnipSnapiOS
for (( index = 1; index <= $#; index++ )); do
    if [[ "${@[$index]}" == -target ]]; then
        next=$(( index + 1 ))
        target="${@[$next]}"
    fi
done
if [[ -f "${0:h}/fail-$target" ]]; then
    /bin/cat "${0:h}/fail-$target" >&2
    exit 1
fi
print -r -- "Build settings for action build and target $target:"
print -r -- "    DEVELOPMENT_TEAM = FAKE123456"
if [[ "$target" == SnipSnapShareExtension ]]; then
    print -r -- "    PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap.ios.share"
    print -r -- "    CODE_SIGN_ENTITLEMENTS = SnipSnapShareExtension/SnipSnapShareExtension.entitlements"
else
    print -r -- "    PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap.ios"
    print -r -- "    CODE_SIGN_ENTITLEMENTS = $SNIP_SNAP_FAKE_ENTITLEMENTS"
fi
print -r -- "    SNIP_SNAP_APP_GROUP_IDENTIFIER = group.org.example.snipsnap"
print -r -- "    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER = iCloud.org.example.snipsnap"
print -r -- "    SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap"' > \
    "$fake_xcodebuild"
/bin/chmod +x "$fake_xcodebuild"
SNIP_SNAP_XCODEBUILD="$fake_xcodebuild" \
SNIP_SNAP_FAKE_XCODEBUILD_ARGS="$fake_xcodebuild_args" \
SNIP_SNAP_FAKE_ENTITLEMENTS="$entitlements" \
    assert_succeeds "$script_dir/signed-lane-preflight.sh" cloud \
        --scheme SnipSnapiOS \
        --configuration Debug \
        --destination 'generic/platform=iOS'
/usr/bin/grep -F -- '-scheme SnipSnapiOS' "$fake_xcodebuild_args" >/dev/null || \
    fail_test "the signed-lane scheme did not reach xcodebuild"

SNIP_SNAP_XCODEBUILD="$fake_xcodebuild" \
SNIP_SNAP_FAKE_XCODEBUILD_ARGS="$fake_xcodebuild_args" \
SNIP_SNAP_FAKE_ENTITLEMENTS="$production_entitlements" \
SNIP_SNAP_IOS_APP_CODE_SIGN_ENTITLEMENTS="$production_entitlements" \
    assert_succeeds "$script_dir/signed-lane-preflight.sh" testflight \
        --scheme SnipSnapiOS \
        --configuration Release \
        --destination 'generic/platform=iOS'
/usr/bin/grep -F -- \
    "SNIP_SNAP_IOS_APP_CODE_SIGN_ENTITLEMENTS=$production_entitlements" \
    "$fake_xcodebuild_args" >/dev/null || \
    fail_test "the TestFlight entitlement input did not reach xcodebuild"

settings_file="$test_root/captured-settings.txt"
private_values="team FAKE123456, path $entitlements, host fixture-host.invalid"
for scenario in app share unknown; do
    case "$scenario" in
        app)
            target=SnipSnapiOS
            reason='CoreSimulatorService connection became invalid'
            expected='could not resolve Xcode build settings'
            ;;
        share|unknown)
            target=SnipSnapShareExtension
            reason='Unable to find a destination matching the provided destination specifier'
            expected='could not resolve Share extension build settings'
            ;;
    esac
    if [[ "$scenario" == unknown ]]; then
        reason='Xcode stderr contained no recognized diagnostic text'
        print -r -- "xcodebuild: error: Fixture message with $private_values" > "$test_root/fail-$target"
    else
        {
            print -r -- "xcodebuild: error: $reason $private_values"
            for (( line = 0; line < 96; line++ )); do
                print -r -- "permission denied for $private_values"
            done
        } > "$test_root/fail-$target"
    fi
    if output="$(SNIP_SNAP_XCODEBUILD="$fake_xcodebuild" \
        SNIP_SNAP_FAKE_XCODEBUILD_ARGS="$fake_xcodebuild_args" \
        SNIP_SNAP_FAKE_ENTITLEMENTS="$entitlements" \
        signing_policy_capture_build_settings "$repo_dir" Debug 'generic/platform=iOS' \
            "$settings_file" '' SnipSnapiOS 2>&1)"; then
        fail_test "expected build settings capture to fail for $target"
    fi
    [[ "$output" == *"$expected"* && "$output" == *"$reason"* ]] || \
        fail_test "missing build settings failure or stderr excerpt for $scenario"
    [[ "$output" != *'permission denied'*'permission denied'* ]] || \
        fail_test "build settings diagnostics repeated the same message"
    [[ "$output" != *FAKE123456* && "$output" != *"$entitlements"* && "$output" != *fixture-host.invalid* ]] || \
        fail_test "build settings diagnostics exposed private values"
    (( $(print -rn -- "$output" | /usr/bin/wc -c) <= 1200 )) || \
        fail_test "build settings diagnostics exceeded the byte limit"
    [[ ! -e "$settings_file.stderr" ]] || fail_test "raw build settings stderr remained on disk"
    rm "$test_root/fail-$target"
done
SNIP_SNAP_XCODEBUILD="$fake_xcodebuild" \
SNIP_SNAP_FAKE_XCODEBUILD_ARGS="$fake_xcodebuild_args" \
SNIP_SNAP_FAKE_ENTITLEMENTS="$entitlements" \
    assert_succeeds signing_policy_capture_build_settings "$repo_dir" Debug 'generic/platform=iOS' \
        "$settings_file" '' SnipSnapiOS
[[ ! -e "$settings_file.stderr" ]] || fail_test "successful build settings capture left stderr on disk"

incomplete_cloud="$test_root/incomplete-cloud.txt"
print '    PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap' > "$incomplete_cloud"
assert_fails_with_all \
    "signing_policy_preflight cloud '$incomplete_cloud' '$test_root'" \
    DEVELOPMENT_TEAM \
    SNIP_SNAP_APP_GROUP_IDENTIFIER \
    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER \
    CODE_SIGN_ENTITLEMENTS
assert_fails_with_all \
    "signing_policy_preflight device '$incomplete_cloud' '$test_root'" \
    DEVELOPMENT_TEAM \
    SNIP_SNAP_APP_GROUP_IDENTIFIER \
    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER \
    CODE_SIGN_ENTITLEMENTS
assert_fails_with_all \
    "signing_policy_preflight testflight '$incomplete_cloud' '$test_root' SnipSnapiOS" \
    DEVELOPMENT_TEAM \
    SNIP_SNAP_APP_GROUP_IDENTIFIER \
    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER \
    CODE_SIGN_ENTITLEMENTS

missing_entitlements="$test_root/missing-entitlements.txt"
/bin/cp "$complete" "$missing_entitlements"
/usr/bin/sed -i '' 's/Fake.entitlements/Missing.entitlements/' "$missing_entitlements"
assert_fails_with_all \
    "signing_policy_preflight cloud '$missing_entitlements' '$test_root'" \
    'CODE_SIGN_ENTITLEMENTS file'

release_settings="$test_root/release-settings.txt"
/bin/cp "$production_settings" "$release_settings"
SNIP_SNAP_SIGNING_IDENTITY='FAKE Developer ID identity' \
SNIP_SNAP_NOTARY_PROFILE='FAKE notary profile' \
SNIP_SNAP_MAC_PROVISIONING_PROFILE_SPECIFIER='Fake Developer ID Profile' \
    assert_succeeds signing_policy_preflight release "$release_settings" "$test_root"
SNIP_SNAP_SIGNING_IDENTITY='FAKE Developer ID identity' \
SNIP_SNAP_NOTARY_PROFILE='FAKE notary profile' \
SNIP_SNAP_MAC_PROVISIONING_PROFILE_SPECIFIER='Fake Developer ID Profile' \
    assert_fails_with_all \
        "signing_policy_preflight release '$complete' '$test_root'" \
        'CloudKit Production environment entitlement'

incomplete_release="$test_root/incomplete-release.txt"
print '    PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap' > "$incomplete_release"
unset SNIP_SNAP_SIGNING_IDENTITY SNIP_SNAP_NOTARY_PROFILE || true
assert_fails_with_all \
    "signing_policy_preflight release '$incomplete_release' '$test_root'" \
    DEVELOPMENT_TEAM \
    SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER \
    CODE_SIGN_ENTITLEMENTS \
    SNIP_SNAP_SIGNING_IDENTITY \
    SNIP_SNAP_NOTARY_PROFILE \
    SNIP_SNAP_MAC_PROVISIONING_PROFILE_SPECIFIER

signed_app="$test_root/Snip Snap.app"
/bin/mkdir -p "$signed_app/Contents"
print 'fake profile' > "$signed_app/Contents/embedded.provisionprofile"
signed_entitlements="$test_root/signed-entitlements.plist"
signing_policy_mac_entitlements "$production_entitlements" "$signed_entitlements"
signing_policy_plist_array_contains "$signed_entitlements" keychain-access-groups \
    '$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)' || fail_test "Missing private Keychain group"
if /usr/bin/plutil -extract keychain-access-groups raw -o - "$production_entitlements" >/dev/null 2>&1; then
    fail_test "Changed the caller's entitlements"
fi
/usr/bin/plutil -insert 'com\.apple\.application-identifier' \
    -string PREFIX987.org.example.snipsnap "$signed_entitlements"
/usr/bin/plutil -replace keychain-access-groups -json '["PREFIX987.org.example.snipsnap"]' "$signed_entitlements"
signed_profile="$test_root/signed-profile.plist"
/usr/bin/plutil -create xml1 "$signed_profile"
/usr/bin/plutil -insert TeamIdentifier -json '["FAKE123456"]' "$signed_profile"
/usr/bin/plutil -insert ApplicationIdentifierPrefix -json '["PREFIX987"]' "$signed_profile"
/usr/bin/plutil -insert ExpirationDate -date '2099-01-01T00:00:00Z' "$signed_profile"
/usr/bin/plutil -insert Entitlements -json '{}' "$signed_profile"
/usr/bin/plutil -insert 'Entitlements.com\.apple\.application-identifier' \
    -string PREFIX987.org.example.snipsnap "$signed_profile"
/usr/bin/plutil -insert Entitlements.keychain-access-groups -json '["PREFIX987.*"]' "$signed_profile"
/usr/bin/plutil -insert 'Entitlements.com\.apple\.developer\.icloud-container-identifiers' \
    -json '["iCloud.org.example.snipsnap"]' "$signed_profile"
/usr/bin/plutil -insert 'Entitlements.com\.apple\.developer\.icloud-services' \
    -json '["CloudKit"]' "$signed_profile"
/usr/bin/plutil -insert 'Entitlements.com\.apple\.developer\.icloud-container-environment' \
    -string Production "$signed_profile"
/usr/bin/plutil -insert 'Entitlements.com\.apple\.developer\.aps-environment' \
    -string production "$signed_profile"
fake_codesign="$test_root/fake-codesign"
print -r -- '#!/bin/zsh
set -euo pipefail
if [[ "$*" == *"--entitlements"* ]]; then
    /bin/cat "$SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS"
fi' > "$fake_codesign"
/bin/chmod +x "$fake_codesign"
fake_security="$test_root/fake-security"
print -r -- '#!/bin/zsh
/bin/cat "$SNIP_SNAP_FAKE_PROFILE"' > "$fake_security"
/bin/chmod +x "$fake_security"
verify_profile_command="SNIP_SNAP_SECURITY='$fake_security' SNIP_SNAP_FAKE_PROFILE='$signed_profile' SNIP_SNAP_CODESIGN='$fake_codesign' SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS='$signed_entitlements' signing_policy_verify_production_cloudkit_app '$signed_app' iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap"
SNIP_SNAP_CODESIGN="$fake_codesign" \
SNIP_SNAP_SECURITY="$fake_security" \
SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS="$signed_entitlements" \
SNIP_SNAP_FAKE_PROFILE="$signed_profile" \
    assert_succeeds signing_policy_verify_production_cloudkit_app \
        "$signed_app" iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-services' \
    -string '*' "$signed_profile"
SNIP_SNAP_CODESIGN="$fake_codesign" \
SNIP_SNAP_SECURITY="$fake_security" \
SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS="$signed_entitlements" \
SNIP_SNAP_FAKE_PROFILE="$signed_profile" \
    assert_succeeds signing_policy_verify_production_cloudkit_app \
        "$signed_app" iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap
/usr/bin/plutil -replace keychain-access-groups -json '["PREFIX987.other"]' "$signed_entitlements"
assert_fails_with_all "$verify_profile_command" 'private Keychain group'
/usr/bin/plutil -replace keychain-access-groups -json '["PREFIX987.org.example.snipsnap"]' "$signed_entitlements"
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-services' \
    -string CloudDocuments "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'profile CloudKit service'
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-services' \
    -json '["CloudKit"]' "$signed_profile"
/bin/rm "$signed_app/Contents/embedded.provisionprofile"
assert_fails_with_all "$verify_profile_command" 'embedded Developer ID provisioning profile'
print 'fake profile' > "$signed_app/Contents/embedded.provisionprofile"
/usr/bin/plutil -replace TeamIdentifier -json '["FAKEWRONG1"]' "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'profile team identifier'
/usr/bin/plutil -replace TeamIdentifier -json '["FAKE123456"]' "$signed_profile"
/usr/bin/plutil -replace 'Entitlements.com\.apple\.application-identifier' \
    -string PREFIX987.org.example.other "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'profile application identifier'
/usr/bin/plutil -replace 'Entitlements.com\.apple\.application-identifier' \
    -string PREFIX987.org.example.snipsnap "$signed_profile"
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-container-identifiers' \
    -json '[]' "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'profile CloudKit container'
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-container-identifiers' \
    -json '["iCloud.org.example.snipsnap"]' "$signed_profile"
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-container-environment' \
    -string Development "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'profile CloudKit Production environment'
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.icloud-container-environment' \
    -string Production "$signed_profile"
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.aps-environment' \
    -string development "$signed_profile"
assert_fails_with_all "$verify_profile_command" \
    'profile Apple Push Notification production environment'
/usr/bin/plutil -replace 'Entitlements.com\.apple\.developer\.aps-environment' \
    -string production "$signed_profile"
/usr/bin/plutil -replace ExpirationDate -date '2000-01-01T00:00:00Z' "$signed_profile"
assert_fails_with_all "$verify_profile_command" 'unexpired provisioning profile'
/usr/bin/plutil -replace ExpirationDate -date '2099-01-01T00:00:00Z' "$signed_profile"
wrong_signed_cloudkit_container="iCloud.""org.example.other"
/usr/bin/plutil -replace 'com\.apple\.developer\.icloud-container-identifiers' \
    -json "[\"$wrong_signed_cloudkit_container\"]" "$signed_entitlements"
SNIP_SNAP_CODESIGN="$fake_codesign" \
SNIP_SNAP_SECURITY="$fake_security" \
SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS="$signed_entitlements" \
SNIP_SNAP_FAKE_PROFILE="$signed_profile" \
    assert_fails_with_all \
        "SNIP_SNAP_SECURITY='$fake_security' SNIP_SNAP_FAKE_PROFILE='$signed_profile' SNIP_SNAP_CODESIGN='$fake_codesign' SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS='$signed_entitlements' signing_policy_verify_production_cloudkit_app '$signed_app' iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap" \
        'signed CloudKit container'
/usr/bin/plutil -replace 'com\.apple\.developer\.icloud-container-identifiers' \
    -json '["iCloud.org.example.snipsnap"]' "$signed_entitlements"
/usr/bin/plutil -replace 'com\.apple\.developer\.icloud-container-environment' \
    -string Development "$signed_entitlements"
SNIP_SNAP_CODESIGN="$fake_codesign" \
SNIP_SNAP_SECURITY="$fake_security" \
SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS="$signed_entitlements" \
SNIP_SNAP_FAKE_PROFILE="$signed_profile" \
    assert_fails_with_all \
        "SNIP_SNAP_SECURITY='$fake_security' SNIP_SNAP_FAKE_PROFILE='$signed_profile' SNIP_SNAP_CODESIGN='$fake_codesign' SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS='$signed_entitlements' signing_policy_verify_production_cloudkit_app '$signed_app' iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap" \
        'signed CloudKit Production environment'
/usr/bin/plutil -replace 'com\.apple\.developer\.icloud-container-environment' \
    -string Production "$signed_entitlements"
/usr/bin/plutil -replace 'com\.apple\.developer\.aps-environment' \
    -string development "$signed_entitlements"
SNIP_SNAP_CODESIGN="$fake_codesign" \
SNIP_SNAP_SECURITY="$fake_security" \
SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS="$signed_entitlements" \
SNIP_SNAP_FAKE_PROFILE="$signed_profile" \
    assert_fails_with_all \
        "SNIP_SNAP_SECURITY='$fake_security' SNIP_SNAP_FAKE_PROFILE='$signed_profile' SNIP_SNAP_CODESIGN='$fake_codesign' SNIP_SNAP_FAKE_SIGNED_ENTITLEMENTS='$signed_entitlements' signing_policy_verify_production_cloudkit_app '$signed_app' iCloud.org.example.snipsnap FAKE123456 org.example.snipsnap" \
        'signed Apple Push Notification production environment'

resolved_override="$test_root/resolved-override.txt"
print '    DEVELOPMENT_TEAM =' > "$resolved_override"
print '    DEVELOPMENT_TEAM = FAKE123456' >> "$resolved_override"
[[ "$(signing_policy_resolve_setting "$resolved_override" DEVELOPMENT_TEAM)" == \
    FAKE123456 ]] || fail_test "the last resolved override did not win"

multi_target="$test_root/multi-target-settings.txt"
print 'Build settings for action build and target SnipSnapiOS:' > "$multi_target"
print '    CODE_SIGN_ENTITLEMENTS = Fake.entitlements' >> "$multi_target"
print 'Build settings for action build and target SnipSnapShareExtension:' >> "$multi_target"
print '    CODE_SIGN_ENTITLEMENTS = SnipSnapShareExtension/SnipSnapShareExtension.entitlements' \
    >> "$multi_target"
[[ "$(signing_policy_resolve_setting \
    "$multi_target" CODE_SIGN_ENTITLEMENTS SnipSnapiOS)" == Fake.entitlements ]] || \
    fail_test "the app target resolved the Share extension entitlement file"
[[ "$(signing_policy_resolve_setting \
    "$multi_target" CODE_SIGN_ENTITLEMENTS SnipSnapShareExtension)" == \
    SnipSnapShareExtension/SnipSnapShareExtension.entitlements ]] || \
    fail_test "the Share extension target did not resolve its own entitlement file"

multi_target_complete="$test_root/multi-target-complete.txt"
print 'Build settings for action build and target SnipSnapiOS:' > "$multi_target_complete"
/usr/bin/sed -n '/^[[:space:]]/p' "$complete" >> "$multi_target_complete"
print 'Build settings for action build and target SnipSnapShareExtension:' \
    >> "$multi_target_complete"
print '    CODE_SIGN_ENTITLEMENTS = SnipSnapShareExtension/SnipSnapShareExtension.entitlements' \
    >> "$multi_target_complete"
print '    SNIP_SNAP_APP_GROUP_IDENTIFIER = group.org.example.snipsnap' \
    >> "$multi_target_complete"
assert_succeeds signing_policy_preflight \
    device "$multi_target_complete" "$test_root" SnipSnapiOS

mismatched_share_group="$test_root/mismatched-share-group.txt"
/bin/cp "$multi_target_complete" "$mismatched_share_group"
/usr/bin/sed -i '' '$s/group\.org\.example\.snipsnap/group.org.example.other/' \
    "$mismatched_share_group"
assert_fails_with_all \
    "signing_policy_preflight device '$mismatched_share_group' '$test_root' SnipSnapiOS" \
    'Share extension App Group build setting'

missing_share_target="$test_root/missing-share-target.txt"
print 'Build settings for action build and target SnipSnapiOS:' > "$missing_share_target"
/usr/bin/sed -n '/^[[:space:]]/p' "$complete" >> "$missing_share_target"
print 'Build settings for action build and target SnipSnapShareExtension:' \
    >> "$missing_share_target"
assert_fails_with_all \
    "signing_policy_preflight device '$missing_share_target' '$test_root' SnipSnapiOS" \
    'Share extension CODE_SIGN_ENTITLEMENTS'

export_options="$test_root/export-options.plist"
assert_succeeds signing_policy_write_export_options \
    "$export_options" FAKE123456 org.example.snipsnap 'Fake Developer ID Profile'
[[ "$(/usr/bin/plutil -extract teamID raw -o - "$export_options")" == FAKE123456 ]] || \
    fail_test "runtime export options missed the team"
[[ "$(/usr/bin/plutil -extract signingStyle raw -o - "$export_options")" == manual ]] || \
    fail_test "runtime export options missed manual signing"
[[ "$(/usr/bin/plutil -extract 'provisioningProfiles.org\.example\.snipsnap' raw -o - \
    "$export_options")" == 'Fake Developer ID Profile' ]] || \
    fail_test "runtime export options missed the Developer ID profile"

/usr/bin/grep -F '#include? "Local.xcconfig"' \
    "$repo_dir/Config/Debug.xcconfig" \
    "$repo_dir/Config/Release.xcconfig" >/dev/null || \
    fail_test "the optional local override is not wired"
[[ -z "$(/usr/bin/sed -nE \
    's/^[[:space:]]*DEVELOPMENT_TEAM = (.*)$/\1/p' \
    "$repo_dir/Config/Shared.xcconfig")" ]] || \
    fail_test "the shared team default is not blank"
[[ "$(/usr/bin/sed -nE \
    's/^[[:space:]]*SNIP_SNAP_CLOUDKIT_ENVIRONMENT = (.*)$/\1/p' \
    "$repo_dir/Config/Shared.xcconfig")" == unknown ]] || \
    fail_test "unconfigured builds must declare an unknown CloudKit environment"
for app_info in SnipSnap/Info.plist SnipSnapiOS/Info.plist; do
    [[ "$(/usr/bin/plutil -extract SnipSnapCloudKitEnvironment raw -o - \
        "$repo_dir/$app_info")" == '$(SNIP_SNAP_CLOUDKIT_ENVIRONMENT)' ]] || \
        fail_test "$app_info does not expose the declared CloudKit environment"
done
/usr/bin/grep -F 'CODE_SIGN_ENTITLEMENTS =' \
    "$repo_dir/Config/Debug.xcconfig" >/dev/null || \
    fail_test "Debug does not clear entitlements"
/usr/bin/plutil -lint "$repo_dir/Config/MacRelease.example.entitlements" >/dev/null || \
    fail_test "the Mac release entitlement template is not valid"
[[ "$(/usr/bin/plutil -extract \
    'com\.apple\.developer\.icloud-container-environment' raw -o - \
    "$repo_dir/Config/MacRelease.example.entitlements")" == Production ]] || \
    fail_test "the Mac release entitlement template is not Production"
[[ "$(/usr/bin/plutil -extract \
    'com\.apple\.developer\.aps-environment' raw -o - \
    "$repo_dir/Config/MacRelease.example.entitlements")" == production ]] || \
    fail_test "the Mac release entitlement template has no production push environment"
/usr/bin/grep -F '/Config/MacRelease.entitlements' "$repo_dir/.gitignore" >/dev/null || \
    fail_test "the local Mac release entitlement file is not ignored"
for required in \
    'SNIP_SNAP_MAC_RELEASE_ENTITLEMENTS' \
    'SNIP_SNAP_MAC_PROVISIONING_PROFILE_SPECIFIER' \
    'PROVISIONING_PROFILE_SPECIFIER="$provisioning_profile_specifier"' \
    'CODE_SIGN_ENTITLEMENTS="$mac_release_entitlements"' \
    'SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER="$cloudkit_container_identifier"' \
    'SNIP_SNAP_CLOUDKIT_ENVIRONMENT=Production'; do
    /usr/bin/grep -F -- "$required" "$script_dir/release.sh" >/dev/null || \
        fail_test "the Mac release command is missing $required"
done
[[ "$(/usr/bin/grep -c \
    'signing_policy_verify_production_cloudkit_app' "$script_dir/release.sh")" == 2 ]] || \
    fail_test "the Mac release command must verify the archive and export"

archive_app="$test_root/archive/Snip Snap.app"
exported_app="$test_root/export/Snip Snap.app"
/bin/mkdir -p "$archive_app/Contents/MacOS" "$test_root/export"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string org.example.snipsnap' \
    "$archive_app/Contents/Info.plist" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :CFBundleExecutable string SnipSnap' \
    "$archive_app/Contents/Info.plist" >/dev/null
/bin/cp /usr/bin/true "$archive_app/Contents/MacOS/SnipSnap"
/usr/bin/codesign --force --sign - --entitlements "$production_entitlements" \
    "$archive_app" >/dev/null 2>&1
/usr/bin/ditto "$archive_app" "$exported_app"
/bin/cp /usr/bin/true "$exported_app/Contents/MacOS/snipsnap"
/usr/bin/codesign --force --sign - "$exported_app/Contents/MacOS/snipsnap" \
    >/dev/null 2>&1
signing_policy_resign_exported_mac_app \
    "$archive_app" "$exported_app" - "$test_root/archive-entitlements.plist"
/usr/bin/codesign --verify --deep --strict "$exported_app" >/dev/null 2>&1 || \
    fail_test "the exported app is not signed after embedding the CLI"
/usr/bin/codesign -d --entitlements :- "$exported_app" \
    > "$test_root/exported-entitlements.plist" 2>/dev/null
[[ "$(/usr/bin/plutil -extract \
    'com\.apple\.developer\.icloud-container-identifiers.0' raw -o - \
    "$test_root/exported-entitlements.plist")" == iCloud.org.example.snipsnap ]] || \
    fail_test "the exported app lost the resolved CloudKit container"
verify_lines=( ${(@f)$(/usr/bin/grep -n '^    verify_release_cloudkit$' \
    "$script_dir/release.sh" | /usr/bin/cut -d: -f1)} )
[[ "${#verify_lines[@]}" == 2 ]] || \
    fail_test "the Mac release command must gate fresh and resumed releases"
history_line="$(/usr/bin/grep -n 'history_json=' "$script_dir/release.sh" | \
    /usr/bin/head -1 | /usr/bin/cut -d: -f1)"
dmg_line="$(/usr/bin/grep -n 'signing_policy_create_release_dmg' "$script_dir/release.sh" | \
    /usr/bin/head -1 | /usr/bin/cut -d: -f1)"
(( verify_lines[1] < history_line )) || \
    fail_test "the resumed release checks CloudKit after notarization work starts"
(( verify_lines[2] < dmg_line )) || \
    fail_test "the fresh release checks CloudKit after the release image is made"

fake_hdiutil="$test_root/fake-hdiutil"
print -r -- '#!/bin/zsh
set -euo pipefail
expected=(create -volname "Snip Snap" -srcfolder "$SNIP_SNAP_FAKE_HDIUTIL_SOURCE" -format UDZO)
[[ "$#" == 8 && "${(j:|:)@[1,7]}" == "${(j:|:)expected}" ]] || {
    print -u2 "unexpected hdiutil arguments: $*"
    exit 2
}
print -r -- "${@[-1]}" >> "$SNIP_SNAP_FAKE_HDIUTIL_CALLS"
print partial > "${@[-1]}"
(( $(/usr/bin/wc -l < "$SNIP_SNAP_FAKE_HDIUTIL_CALLS") > SNIP_SNAP_FAKE_HDIUTIL_FAILURES )) || {
    print -u2 "hdiutil: create failed - No such file or directory"
    exit 1
}
print image > "${@[-1]}"' > "$fake_hdiutil"
/bin/chmod +x "$fake_hdiutil"
dmg_root="$test_root/dmg"
create_test_dmg() {
    /bin/rm -rf "$dmg_root"
    /bin/mkdir -p "$dmg_root/source"
    : > "$dmg_root/calls"
    # A separate shell keeps errexit on inside the helper, as in release.sh.
    SNIP_SNAP_HDIUTIL="$fake_hdiutil" \
    SNIP_SNAP_DMG_RETRY_DELAY=0 \
    SNIP_SNAP_FAKE_HDIUTIL_CALLS="$dmg_root/calls" \
    SNIP_SNAP_FAKE_HDIUTIL_FAILURES="$1" \
    SNIP_SNAP_FAKE_HDIUTIL_SOURCE="$dmg_root/source" \
        /bin/zsh -euo pipefail -c 'source "$1"
signing_policy_create_release_dmg "Snip Snap" "$2" "$3"' \
        create-test-dmg "$script_dir/signing-policy.sh" "$dmg_root/source" "$dmg_root/release.dmg" \
        > "$dmg_root/output" 2>&1
}
dmg_tries() {
    /usr/bin/wc -l < "$dmg_root/calls" | /usr/bin/tr -d ' '
}
create_test_dmg 0 || fail_test "a release image was not made on the first try"
[[ "$(dmg_tries)" == 1 && "$(<"$dmg_root/release.dmg")" == image ]] || \
    fail_test "a first-try release image was not kept"
create_test_dmg 2 || fail_test "a release image was not made after two failed tries"
[[ "$(dmg_tries)" == 3 && "$(<"$dmg_root/release.dmg")" == image ]] || \
    fail_test "a retried release image was not kept"
[[ "$(/usr/bin/sort -u "$dmg_root/calls" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" == 3 ]] || \
    fail_test "a retried release image reused a failed try's path"
[[ "$(/bin/ls "$dmg_root")" == $'calls\noutput\nrelease.dmg\nsource' ]] || \
    fail_test "failed release image tries were left behind: $(/bin/ls "$dmg_root")"
create_test_dmg 3 && fail_test "a release image was reported after three failed tries"
[[ "$(dmg_tries)" == 3 && ! -e "$dmg_root/release.dmg" ]] || \
    fail_test "three failed release image tries did not stop cleanly"
/usr/bin/grep -F 'could not create the release image after 3 tries' "$dmg_root/output" >/dev/null || \
    fail_test "three failed release image tries did not say so: $(<"$dmg_root/output")"
[[ "$(/bin/ls "$dmg_root")" == $'calls\noutput\nsource' ]] || \
    fail_test "failed release image tries were left behind: $(/bin/ls "$dmg_root")"
/usr/bin/grep -E '^[^#]*hdiutil[[:blank:]]+create' "$script_dir/release.sh" >/dev/null && \
    fail_test "the Mac release makes its image without the retry"

print "Signing policy checks passed."
