#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
unset SNIP_SNAP_DEV_SLOT
unset SNIP_SNAP_DERIVED_DATA
unset SNIP_SNAP_UI_TEST_SYNC_SETTINGS
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

mkdir -p "$test_dir/worktree-a" "$test_dir/worktree-b" "$test_dir/worktree-c"
mkdir -p "$test_dir/worktree-d" "$test_dir/worktree-e" "$test_dir/worktree-f"

claim() {
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
        SNIP_SNAP_DEV_WORKTREE="$1" \
        "$script_dir/dev-slot.sh" claim
}

[[ "$(claim "$test_dir/worktree-a")" == 1 ]]
[[ "$(claim "$test_dir/worktree-a")" == 1 ]]
for invalid_slot in 0 01 1001; do
    if SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
        SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
        SNIP_SNAP_DEV_SLOT="$invalid_slot" \
        "$script_dir/dev-slot.sh" claim >/dev/null 2>&1; then
        print -u2 "Invalid slot $invalid_slot was accepted."
        exit 1
    fi
done
if SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-a" \
    SNIP_SNAP_DEV_SLOT=4 \
    "$script_dir/dev-slot.sh" claim >/dev/null 2>&1; then
    print -u2 "A worktree changed slots without releasing its first slot."
    exit 1
fi
[[ "$(claim "$test_dir/worktree-b")" == 2 ]]
[[ "$(claim "$test_dir/worktree-c")" == 3 ]]
[[ "$(claim "$test_dir/worktree-d")" == 4 ]]
[[ "$(claim "$test_dir/worktree-f")" == 5 ]]
[[ "$(
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
        SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-f" \
        "$script_dir/dev-slot.sh" list
)" == *"Snip Snap Dev 5: $test_dir/worktree-f"* ]]

if SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/dev-slot.sh" claim >/dev/null 2>&1; then
    print -u2 "A worktree took another worktree's explicit slot."
    exit 1
fi

SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-b" \
    "$script_dir/dev-slot.sh" release >/dev/null
[[ "$(claim "$test_dir/worktree-e")" == 2 ]]

stale_worktree="$test_dir/stale-worktree"
replacement_worktree="$test_dir/replacement-worktree"
stale_state="$test_dir/stale-state"
mkdir -p "$stale_worktree" "$replacement_worktree"

[[ "$(
    SNIP_SNAP_DEV_STATE_DIR="$stale_state" \
        SNIP_SNAP_DEV_WORKTREE="$stale_worktree" \
        "$script_dir/dev-slot.sh" claim
)" == 1 ]]
rmdir "$stale_worktree"

stale_list="$(
    SNIP_SNAP_DEV_STATE_DIR="$stale_state" \
        SNIP_SNAP_DEV_WORKTREE="$replacement_worktree" \
        "$script_dir/dev-slot.sh" list
)"
[[ "$stale_list" == *"Snip Snap Dev 1: available"* ]]
[[ "$(
    SNIP_SNAP_DEV_STATE_DIR="$stale_state" \
        SNIP_SNAP_DEV_WORKTREE="$replacement_worktree" \
        "$script_dir/dev-slot.sh" claim
)" == 1 ]]

# Exercise automatic cleanup without putting fixtures in the user's Trash.
cleanup_state="${test_dir:A}/Dev テスト"
mkdir -p "$test_dir/bin"
cat > "$test_dir/bin/trash" <<'SH'
#!/bin/zsh
set -eu
[[ "$1" == -s ]] || exit 2
shift
for target in "$@"; do
    [[ "$target" == "$SNIP_SNAP_DEV_STATE_DIR"/* ]] || exit 2
    if [[ -f "$SNIP_SNAP_DEV_STATE_DIR/fail-trash" && "$target" == *.app ]]; then
        exit 1
    fi
    destination="$SNIP_SNAP_DEV_STATE_DIR/trashed/${target#"$SNIP_SNAP_DEV_STATE_DIR/"}"
    mkdir -p "${destination:h}"
    mv "$target" "$destination"
done
print "Moved fixture"
SH
chmod +x "$test_dir/bin/trash"
cleanup_slots() {
    LC_ALL=C SNIP_SNAP_DEV_STATE_DIR="$cleanup_state" SNIP_SNAP_DEV_WORKTREE="${2:-$replacement_worktree}" \
        SNIP_SNAP_TRASH="$test_dir/bin/trash" "$script_dir/dev-slot.sh" "$1"
}
fixture_build() {
    local root="$cleanup_state/build/$1"
    mkdir -p "$root/Build/Products/$2" "$root/Build/Intermediates.noindex"
    /usr/bin/plutil -create binary1 "$root/info.plist"
    /usr/bin/plutil -insert WorkspacePath -string "$3/SnipSnap.xcodeproj" "$root/info.plist"
}
if cleanup_slots invalid 2>/dev/null; then exit 1; fi
[[ ! -e "$cleanup_state" ]]
mkdir -p "$cleanup_state"/locks/{slot-1,ios-slot-2,cloud-macos-slot-3}
print -r -- "$$" > "$cleanup_state/locks/slot-1/owner"
print -r -- "$$" > "$cleanup_state/locks/cloud-macos-slot-3/owner"
/usr/bin/true &
exited_pid=$!
wait "$exited_pid"
print -r -- "$exited_pid" > "$cleanup_state/locks/ios-slot-2/owner"
print -r -- "$(ps -o pgid= -p $$)" > "$cleanup_state/locks/ios-slot-2/active-command"
locked_list="$(cleanup_slots list)"
for n in 1 2 3; do
    [[ "$locked_list" == *"Snip Snap Dev $n: still in use"* ]]
done
for marker in "$cleanup_state"/locks/*/{owner,active-command}(N); do
    print -r -- "$exited_pid" > "$marker"
done
fixture_build slot-1 Debug "$stale_worktree"
fixture_build ios-slot-1 Debug-iphonesimulator "$stale_worktree"
fixture_build ios-device-slot-1 Debug-iphoneos "$stale_worktree"
fixture_build slot-2 Debug "$replacement_worktree"
for n in {3..8}; do
    fixture_build "slot-$n" Debug "$stale_worktree"
done
fixture_build cloud-macos-slot-9 Debug "$stale_worktree"
fixture_build cloud-ios-slot-9 Debug-iphoneos "$stale_worktree"
touch "$test_dir/not-a-directory"
fixture_build slot-10 Debug "$test_dir/not-a-directory/tree"
mkdir -p "$cleanup_state"/{claims/slot-{1,3,4},locks/slot-5,data/slot-1,runtime/slot-1} \
    "$cleanup_state/build/slot-1"/{SourcePackages,Logs,TestResults,Build/ProfileData,Build/Products/Release} \
    "$cleanup_state/build/slot-1/ModuleCache.noindex"
print -r -- "$stale_worktree" > "$cleanup_state/claims/slot-1/owner"
print -r -- "$test_dir/worktree-c" > "$cleanup_state/claims/slot-3/owner"
print broken > "$cleanup_state/build/slot-6/info.plist"
mv "$cleanup_state/build/slot-7/Build" "$test_dir/external"
ln -s "$test_dir/external" "$cleanup_state/build/slot-7/Build"
exec {open_product}>"$cleanup_state/build/slot-8/Build/Products/Debug/in-use"
cloud_app=SnipSnapCloudDev9.app
mkdir -p "$cleanup_state/build/cloud-macos-slot-9/Build/Products/Debug/$cloud_app/Contents" \
    "$cleanup_state/apps/cloud-slot-9/$cloud_app/Contents" \
    "$cleanup_state/build/cloud-ios-slot-9/Build/Products/Debug-iphoneos/Snip Snap iOS.app" \
    "$cleanup_state/apps/cloud-slot-9/Snip Snap iOS.app" \
    "$cleanup_state/apps/cloud-slot-9/.cloud-install.saved/previous.app"
touch "$cleanup_state/apps/cloud-slot-9/Snip Snap iOS.app/different"
exec {cloud_file}>"$cleanup_state/apps/cloud-slot-9/$cloud_app/Contents/running"
cleanup_slots list >/dev/null
[[ ! -d "$cleanup_state/locks/slot-1" && ! -d "$cleanup_state/locks/ios-slot-2" ]]
[[ -d "$cleanup_state/locks/cloud-macos-slot-3" ]]
[[ "$(cleanup_slots claim)" == 1 ]]
[[ -d "$cleanup_state/trashed/build/slot-1/Build/Products/Debug" ]]
[[ -d "$cleanup_state/trashed/build/slot-1/ModuleCache.noindex" ]]
for name in slot-1 ios-slot-1 ios-device-slot-1; do
    [[ ! -e "$cleanup_state/build/$name/Build/Intermediates.noindex" ]]
    debug_products=("$cleanup_state/build/$name/Build/Products"/Debug*(N))
    (( ${#debug_products} == 0 ))
done
[[ -d "$cleanup_state/apps/cloud-slot-9/$cloud_app" ]]
[[ -d "$cleanup_state/build/slot-10/Build/Products/Debug" ]]
for kept in "$cleanup_state"/{data/slot-1,runtime/slot-1} \
    "$cleanup_state/build/slot-1"/{SourcePackages,Logs,TestResults,Build/ProfileData,Build/Products/Release} \
    "$cleanup_state/build"/slot-{2,3,4,5,6,7,8}/Build/Products/Debug; do
    [[ -d "$kept" ]]
done
busy_list="$(cleanup_slots list)"
for n in 5 8 9; do
    [[ "$busy_list" == *"Snip Snap Dev $n: still in use"* ]]
done
if SNIP_SNAP_DEV_SLOT=8 cleanup_slots claim "$test_dir/worktree-a" >/dev/null 2>&1; then
    print -u2 "A running Dev build's slot was reassigned."
    exit 1
fi
mkdir -p "$cleanup_state"/claims/slot-{2,6,7,10}
[[ "$(cleanup_slots claim "$test_dir/worktree-a")" == 11 ]]
exec {open_product}>&-
exec {cloud_file}>&-
rm "$cleanup_state/apps/cloud-slot-9/$cloud_app/Contents/running"
rmdir "$cleanup_state/locks/slot-5"
touch "$cleanup_state/fail-trash"
[[ "$(cd "$cleanup_state/build/slot-5" && cleanup_slots claim 2>"$test_dir/cleanup-error")" == 1 ]]
grep -q "Will retry" "$test_dir/cleanup-error"
[[ -d "$cleanup_state/build/slot-5/Build/Products/Debug" ]]
[[ -d "$cleanup_state/build/cloud-macos-slot-9/Build/Products/Debug/$cloud_app" ]]
rm "$cleanup_state/fail-trash"
cleanup_slots list >/dev/null
[[ ! -e "$cleanup_state/apps/cloud-slot-9/$cloud_app" ]]
[[ ! -e "$cleanup_state/build/cloud-macos-slot-9/Build/Products/Debug" ]]
[[ ! -e "$cleanup_state/build/cloud-ios-slot-9/Build/Products/Debug-iphoneos" ]]
[[ -f "$cleanup_state/apps/cloud-slot-9/Snip Snap iOS.app/different" ]]
[[ -d "$cleanup_state/apps/cloud-slot-9/.cloud-install.saved/previous.app" ]]
[[ ! -e "$cleanup_state/build/slot-5/Build/Products/Debug" ]]
[[ ! -e "$cleanup_state/build/slot-8/Build/Products/Debug" ]]

# A failed open-file check must protect every candidate, including its slot number.
fixture_build slot-12 Debug "$stale_worktree"
fixture_build ios-slot-13 Debug-iphonesimulator "$stale_worktree"
/usr/bin/python3 -I - "$script_dir/prune-dev-builds.py" "$cleanup_state" <<'PY'
import contextlib, io, runpy, subprocess, sys
from pathlib import Path
from unittest.mock import patch

prune = runpy.run_path(sys.argv[1])['prune']
busy = io.StringIO()
with patch('subprocess.check_output', side_effect=subprocess.TimeoutExpired('lsof', 10)), \
        patch('subprocess.run') as trash, contextlib.redirect_stdout(busy):
    try:
        prune(Path(sys.argv[2]), 1000)
    except subprocess.TimeoutExpired:
        pass
    trash.assert_not_called()
assert set(busy.getvalue().split()) == {'12', '13'}
PY

pending_state="$test_dir/pending-state"
mkdir -p "$pending_state/claims/slot-1" "$test_dir/pending-worktree"
pending_list="$(
    SNIP_SNAP_DEV_STATE_DIR="$pending_state" \
        SNIP_SNAP_DEV_WORKTREE="$test_dir/pending-worktree" \
        "$script_dir/dev-slot.sh" list
)"
[[ "$pending_list" == *"Snip Snap Dev 1: claim in progress"* ]]
[[ "$(
    SNIP_SNAP_DEV_STATE_DIR="$pending_state" \
        SNIP_SNAP_DEV_WORKTREE="$test_dir/pending-worktree" \
        "$script_dir/dev-slot.sh" claim
)" == 2 ]]

mkdir -p "$test_dir/bin"
print -r -- '#!/bin/zsh
if [[ "$*" == *-showBuildSettings* ]]; then
    print "    DEVELOPMENT_TEAM ="
    print "    SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER = world.sree.snipsnap"
else
    print -r -- "$@" > "$SNIP_SNAP_BUILD_ARGS_FILE"
fi' > "$test_dir/bin/xcodebuild"
chmod +x "$test_dir/bin/xcodebuild"

if PATH="$test_dir/bin:$PATH" \
    SNIP_SNAP_BUILD_ARGS_FILE="$test_dir/build-args" \
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-a" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/build.sh" >/dev/null 2>&1; then
    print -u2 "A signed build used a slot owned by another worktree."
    exit 1
fi

PATH="$test_dir/bin:$PATH" \
    SNIP_SNAP_BUILD_ARGS_FILE="$test_dir/build-args" \
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/build.sh" >/dev/null
grep -F -- "$test_dir/state/build/slot-2" "$test_dir/build-args" >/dev/null
grep -F -- "PRODUCT_BUNDLE_IDENTIFIER=world.sree.snipsnap.dev2" \
    "$test_dir/build-args" >/dev/null
grep -E -- '(^|[[:space:]])SNIP_SNAP_PRODUCT_NAME=SnipSnapDev2([[:space:]]|$)' \
    "$test_dir/build-args" >/dev/null
if grep -E -- '(^|[[:space:]])PRODUCT_NAME=SnipSnapDev2([[:space:]]|$)' \
    "$test_dir/build-args" >/dev/null; then
    print -u2 "A Dev build overrode PRODUCT_NAME for every target."
    exit 1
fi
grep -F -- "INFOPLIST_KEY_CFBundleDisplayName=Snip Snap Dev 2" \
    "$test_dir/build-args" >/dev/null
grep -F -- "SNIP_SNAP_DEV_STORE_PATH=$test_dir/state/data/slot-2/items.json" \
    "$test_dir/build-args" >/dev/null
grep -F -- "CODE_SIGN_IDENTITY=-" "$test_dir/build-args" >/dev/null
grep -F -- "DEVELOPMENT_TEAM=" "$test_dir/build-args" >/dev/null
grep -F -- "CODE_SIGN_ENTITLEMENTS=" "$test_dir/build-args" >/dev/null
grep -F -- "SNIP_SNAP_APP_GROUP_IDENTIFIER=" "$test_dir/build-args" >/dev/null
grep -F -- "SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER=" "$test_dir/build-args" >/dev/null

SNIP_SNAP_UI_TEST_SYNC_SETTINGS=1 \
    PATH="$test_dir/bin:$PATH" \
    SNIP_SNAP_BUILD_ARGS_FILE="$test_dir/simulated-build-args" \
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/build.sh" >/dev/null
grep -F -- "SNIP_SNAP_DEV_STORE_PATH=$test_dir/state/data/simulated-slot-2/items.json" \
    "$test_dir/simulated-build-args" >/dev/null

print -r -- '#!/bin/zsh
if [[ "$*" == *-showBuildSettings* ]]; then
    print "    DEVELOPMENT_TEAM = FAKE123456"
    print "    SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER = org.example.snipsnap"
else
    print -r -- "$@" > "$SNIP_SNAP_BUILD_ARGS_FILE"
fi' > "$test_dir/bin/xcodebuild"
chmod +x "$test_dir/bin/xcodebuild"
PATH="$test_dir/bin:$PATH" \
    SNIP_SNAP_BUILD_ARGS_FILE="$test_dir/team-build-args" \
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/build.sh" >/dev/null
grep -F -- "CODE_SIGN_STYLE=Automatic" "$test_dir/team-build-args" >/dev/null
grep -F -- "DEVELOPMENT_TEAM=FAKE123456" "$test_dir/team-build-args" >/dev/null
grep -F -- "SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=org.example.snipsnap" \
    "$test_dir/team-build-args" >/dev/null
grep -F -- "PRODUCT_BUNDLE_IDENTIFIER=org.example.snipsnap.dev2" \
    "$test_dir/team-build-args" >/dev/null
if grep -F -- "CODE_SIGN_IDENTITY=-" "$test_dir/team-build-args" >/dev/null; then
    print -u2 "A team-signed Dev build used ad hoc signing."
    exit 1
fi

print -r -- '#!/bin/zsh
if [[ "$*" == *-showBuildSettings* ]]; then
    print "    DEVELOPMENT_TEAM ="
    print "    SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER = org.example.environment"
else
    print -r -- "$@" > "$SNIP_SNAP_BUILD_ARGS_FILE"
fi' > "$test_dir/bin/xcodebuild"
chmod +x "$test_dir/bin/xcodebuild"
SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=org.example.environment \
    PATH="$test_dir/bin:$PATH" \
    SNIP_SNAP_BUILD_ARGS_FILE="$test_dir/environment-build-args" \
    SNIP_SNAP_DEV_STATE_DIR="$test_dir/state" \
    SNIP_SNAP_DEV_WORKTREE="$test_dir/worktree-e" \
    SNIP_SNAP_DEV_SLOT=2 \
    "$script_dir/build.sh" >/dev/null
grep -F -- "SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER=org.example.environment" \
    "$test_dir/environment-build-args" >/dev/null
grep -F -- "PRODUCT_BUNDLE_IDENTIFIER=org.example.environment.dev2" \
    "$test_dir/environment-build-args" >/dev/null

display_name_source="$(
    /usr/libexec/PlistBuddy \
        -c 'Print :CFBundleDisplayName' \
        "$script_dir/../SnipSnap/Info.plist"
)"
[[ "$display_name_source" == '$(INFOPLIST_KEY_CFBundleDisplayName)' ]]

slot5_state="$test_dir/slot5-status"
slot5_worktree="$test_dir/slot5-worktree"
slot5_app="$slot5_state/build/slot-5/Build/Products/Debug/SnipSnapDev5.app"
slot5_runtime="$slot5_state/runtime/slot-5"
mkdir -p "$slot5_worktree" \
    "$slot5_state/claims/slot-5" \
    "$slot5_app/Contents/MacOS" \
    "$slot5_runtime"
print -r -- "$slot5_worktree" > "$slot5_state/claims/slot-5/owner"
print -r -- 5 > "$slot5_runtime/slot"
print -r -- "$slot5_worktree" > "$slot5_runtime/worktree"
print -r -- SnipSnapDev5 > "$slot5_runtime/process-name"
print -r -- "$slot5_app" > "$slot5_runtime/app-path"
print -r -- "$slot5_app/Contents/MacOS/SnipSnapDev5" > "$slot5_runtime/executable-path"
print -r -- 1 > "$slot5_runtime/process.pid"
SNIP_SNAP_DEV_STATE_DIR="$slot5_state" \
    SNIP_SNAP_DEV_WORKTREE="$slot5_worktree" \
    "$script_dir/dev-app.sh" status \
        --runtime-dir "$slot5_runtime" \
        --result-json "$test_dir/slot5-status.json" >/dev/null || true
/usr/bin/ruby -rjson -e '
data = JSON.parse(File.read(ARGV.fetch(0)))
abort unless data.fetch("slot") == 5
abort unless data.fetch("detail").include?("Snip Snap Dev 5")
' "$test_dir/slot5-status.json"

print "Development slot checks passed."
