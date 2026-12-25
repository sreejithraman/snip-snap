#!/bin/bash
# measure.sh <label> <ref> [swift flags...]: counts and memory for one ref of the package.
set -uo pipefail
label=$1 ref=$2; shift 2
tree="$RUNNER_TEMP/$label"; [[ -d "$tree" ]] || git worktree add --detach "$tree" "$ref" >/dev/null
package="$tree/Packages/SnipSnapLibrary"
cp bench/W8Bench.swift "$package/Tests/SnipSnapCloudTests/"
log="$RUNNER_TEMP/$label.log"
swift build --build-tests --package-path "$package" "$@" > "$log" 2>&1 || { grep -E "error:" "$log" | sort -u | head -40; tail -20 "$log"; exit 1; }
export W8_LABEL=$label
run() { swift test --skip-build --package-path "$package" ${flags[@]+"${flags[@]}"} --filter "W8Bench/$1" 2>&1 | grep -E "^RESULT|rror:|recorded an issue|Fatal|signal" | cut -c1-500; }
flags=("$@")
for size in 15KB 21MB 136MB 21MB-aged; do W8_COUNTS=$size run counts; done
for size in 15KB 21MB 136MB; do
  export W8_FOLDER="$RUNNER_TEMP/$label-memory-$size"
  W8_PREPARE=$size run prepare; W8_MEMORY=$size run memory
done
for size in 21MB 136MB; do
  export W8_FOLDER="$RUNNER_TEMP/$label-first-$size"
  W8_PREPARE=$size W8_OLD_FORMAT=1 run prepare; W8_MEMORY="$size-old-format-first-launch" run memory
done
