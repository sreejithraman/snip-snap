#!/bin/bash
# bench/proof/run.sh <decode|read> <ref> <test filter>
set -o pipefail
tree="$RUNNER_TEMP/$1"; package="$tree/Packages/SnipSnapLibrary"
git worktree add --detach "$tree" "$2" > /dev/null 2>&1 || exit 1
git -C "$tree" log --oneline -1
mutants=$(python3 -I bench/proof/mutants.py "$tree" "$1") || exit 1
swift build --build-tests --package-path "$package" 2>&1 | grep -E "error|warning: (var|unused|imm)|Build|Compiling \[" | sort -u | tail -60 || exit 1
[[ ${PIPESTATUS[0]} == 0 ]] || exit 1
run() { MUTANT=$1 swift test --skip-build --package-path "$package" --filter "$2" 2>&1; }
run none "$3" > "$RUNNER_TEMP/$1.log"; status=$?
grep -E "error:|Executed|passed|failed|Fatal" "$RUNNER_TEMP/$1.log" | cut -c1-400 | tail -80
[[ $status == 0 ]] || { echo "PROOF $1 unchanged: FAILED"; exit 1; }
echo "PROOF $1 unchanged: passed"
survived=0
for name in $mutants; do
  out=$(run "$name" "$3"); status=$?
  if [[ $status == 0 ]]; then echo "PROOF $1 $name: SURVIVED"; survived=1
  else echo "PROOF $1 $name: caught by $(sed -nE "s/.*error: -\[[A-Za-z]+\.[A-Za-z]+ ([A-Za-z]+)\].*/\1/p; s/.*(Fatal error.*)/\1/p" <<< "$out" | sort | uniq -c | tr -s ' \n' ' ' | cut -c1-300)"; fi
done
exit $survived
