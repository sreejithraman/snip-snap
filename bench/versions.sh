#!/bin/bash
# versions.sh <new ref>: histories written by older builds, those builds against the new layout, crashes, full disks.
set -uo pipefail
new_ref=$1 only=${2:-}
flags_for() { case $1 in fix) flags=(-Xswiftc -DW8_FIX -Xswiftc -DW8_NEW);; b50) flags=(-Xswiftc -DW8_B50);; v061) flags=(-Xswiftc -DW8_V061);; main) flags=(-Xswiftc -DW8_MAIN);; *) flags=();; esac; }
prepare() { # label ref flags
  local label=$1 ref=$2; shift 2
  local tree="$RUNNER_TEMP/$label"; [[ -d "$tree" ]] || git worktree add --detach "$tree" "$ref" >/dev/null
  local package="$tree/Packages/SnipSnapLibrary"
  flags_for "$label"; set -- ${flags[@]+"${flags[@]}"}
  if [[ $label != fix ]]; then rm -rf "$package"/Tests/SnipSnapCloudTests/*; fi
  cp bench/W8Versions.swift "$package/Tests/SnipSnapCloudTests/"
  swift build --build-tests --package-path "$package" "$@" > "$RUNNER_TEMP/$label.log" 2>&1 || { echo "BUILD FAILED $label"; grep -E "error:" "$RUNNER_TEMP/$label.log" | sort -u | head -20; tail -5 "$RUNNER_TEMP/$label.log"; }
}
run() { # label test
  flags_for "$1"
  W8_LABEL=$1 swift test --skip-build --package-path "$RUNNER_TEMP/$1/Packages/SnipSnapLibrary" ${flags[@]+"${flags[@]}"} --filter "W8Versions/$2" 2>&1 | grep -E "^RESULT|rror:|recorded an issue|Fatal" | cut -c1-1200
}
prepare fix "$new_ref" -Xswiftc -DW8_FIX -Xswiftc -DW8_NEW
if [[ -z $only ]]; then
for old in b50 v061 main; do
  case $old in b50) prepare b50 v0.5.0-beta.50;; v061) prepare v061 v0.6.1;; main) prepare main "$MAIN";; esac
  export W8_FOLDER="$RUNNER_TEMP/history-$old"
  echo "=== $old"
  W8_ROLE=write run $old turn; W8_ROLE=convert run fix turn
  for round in 1 2; do W8_ROLE=refuse run $old turn; W8_ROLE=return run fix turn; done
  W8_ROLE=sync run fix turn
  W8_ROLE=refuse run $old turn; W8_ROLE=return run fix turn
  W8_ROLE=reset run $old turn; W8_ROLE=return W8_AFTER_RESET=1 run fix turn
done
export W8_FOLDER="$RUNNER_TEMP/two"; mkdir -p "$W8_FOLDER"
W8_WRITER=a run fix writer & W8_WRITER=b run fix writer & wait
W8_CHECK_WRITERS=1 run fix checkWriters
export W8_FOLDER="$RUNNER_TEMP/killed"; mkdir -p "$W8_FOLDER"
for round in $(seq 1 20); do W8_KILL=$round run fix killed >/dev/null; W8_CHECK_KILL=$round run fix checkKilled; done
exit 0
fi
hdiutil create -size 60m -fs APFS -volname w8 "$RUNNER_TEMP/w8.dmg" >/dev/null; mkdir -p "$RUNNER_TEMP/disk"
hdiutil attach "$RUNNER_TEMP/w8.dmg" -mountpoint "$RUNNER_TEMP/disk" -nobrowse >/dev/null
W8_DISK="$RUNNER_TEMP/disk" run fix fullDisk
hdiutil detach "$RUNNER_TEMP/disk" -force >/dev/null
