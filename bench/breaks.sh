#!/bin/bash
# Throwaway. breaks.sh <layer> <sha> <test filter>: the fixed layer must pass, each break must fail.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); tree="${RUNNER_TEMP:?}/tree"; log="$RUNNER_TEMP/breaks.log"; bad=0
[[ -d $tree ]] || git worktree add -q --detach "$tree" "$2"
git -C "$tree" checkout -q --force --detach "$2"
cd "$tree"; pkg=Packages/SnipSnapLibrary
for name in none $(python3 -I "$here/mutate.py" list "$1"); do
  git checkout -q --force "$2"
  [[ $name == none ]] || python3 -I "$here/mutate.py" apply "$name" || { bad=1; continue; }
  if ! swift build --build-tests --package-path $pkg > "$log" 2>&1; then
    echo "BREAK $name DID NOT BUILD"; grep error: "$log" | sort -u | head -5; bad=1; continue
  fi
  swift test --skip-build --package-path $pkg --filter "$3" > "$log" 2>&1; code=$?
  grep -v CoreData "$log" | grep -E "error: -|Fatal" | cut -c1-330 | sed -n '1,4p'
  if [[ $name == none ]]; then
    grep -E "Executed" "$log" | tail -1; [[ $code == 0 ]] && verdict=PASSES || { verdict="FAILS WITHOUT A BREAK"; bad=1; }
  else [[ $code != 0 ]] && verdict=CAUGHT || { verdict=MISSED; bad=1; }; fi
  echo "BREAK layer=$1 $name $verdict"
done
git checkout -q --force "$2"
exit $bad
