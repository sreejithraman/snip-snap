#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
repo_dir="${script_dir:h}"
lane="${1:-}"
configuration=""
destination="generic/platform=macOS"
scheme="SnipSnap"
web_entitlements=""

source "$script_dir/signing-policy.sh"

usage() {
    print -u2 "Usage: $0 cloud|device|testflight|release [--scheme NAME] [--configuration NAME] [--destination DESTINATION] [--web-entitlements OUTPUT]"
}

[[ -n "$lane" ]] || { usage; exit 2; }
shift
while (( $# )); do
    case "$1" in
        --configuration)
            (( $# >= 2 )) || { usage; exit 2; }
            configuration="$2"
            shift 2
            ;;
        --scheme)
            (( $# >= 2 )) || { usage; exit 2; }
            scheme="$2"
            shift 2
            ;;
        --destination)
            (( $# >= 2 )) || { usage; exit 2; }
            destination="$2"
            shift 2
            ;;
        --web-entitlements)
            (( $# >= 2 )) || { usage; exit 2; }
            web_entitlements="$2"
            shift 2
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done

case "$lane" in
    cloud|device)
        configuration="${configuration:-Debug}"
        ;;
    testflight|release)
        configuration="${configuration:-Release}"
        ;;
    *)
        usage
        exit 2
        ;;
esac

temp_root="$(/usr/bin/mktemp -d /private/tmp/snip-snap-signing.XXXXXX)"
cleanup() {
    [[ "$temp_root" != /private/tmp/snip-snap-signing.* ]] || /bin/rm -rf "$temp_root"
}
trap cleanup EXIT

settings_file="$temp_root/build-settings.txt"
signing_policy_capture_build_settings \
    "$repo_dir" "$configuration" "$destination" "$settings_file" \
    "$temp_root/DerivedData" "$scheme"

signing_policy_preflight "$lane" "$settings_file" "$repo_dir" "$scheme"
if [[ -n "$web_entitlements" ]]; then
    [[ "$lane" == cloud && "$scheme" == SnipSnap && "$configuration" == Debug && \
        "$web_entitlements" == /* && ! -e "$web_entitlements" && ! -L "$web_entitlements" ]] || {
        usage
        exit 2
    }
    app_entitlements="$(signing_policy_resolve_setting "$settings_file" CODE_SIGN_ENTITLEMENTS "$scheme")"
    signing_policy_mac_entitlements \
        "$(signing_policy_entitlement_path "$repo_dir" "$app_entitlements")" "$web_entitlements"
fi
