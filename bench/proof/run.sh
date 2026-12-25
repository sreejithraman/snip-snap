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
failed() { sed -nE 's/.*error: -\[[A-Za-z]+\.[A-Za-z]+ ([A-Za-z]+)\].*/\1/p' | sort -u; }
run none "$3" > "$RUNNER_TEMP/$1.log"; status=$?
grep -E "PROOF probe|error: -\[|Executed [1-9]|Fatal|Test Case.*passed" "$RUNNER_TEMP/$1.log" | sed -E 's/.*(Tests\/[A-Za-z]+\.swift)/\1/' | cut -c1-900
base=$(failed < "$RUNNER_TEMP/$1.log")
if [[ $status == 0 ]]; then echo "PROOF $1 unchanged: passed"; else echo "PROOF $1 unchanged: FAILED $base"; fi
survived=$status
for name in $mutants; do
  out=$(run "$name" "$3"); code=$?
  new=$(comm -13 <(echo "$base") <(failed <<< "$out") | tr '\n' ' ')
  if grep -q "Fatal error" <<< "$out"; then new="$new(crash)"; fi
  if [[ $code == 0 || -z $new ]]; then echo "PROOF $1 $name: SURVIVED (exit $code)"; survived=1
  else echo "PROOF $1 $name: caught by $new"; fi
done
exit $survived
