#!/bin/bash
# Mutation testing with Muter (https://github.com/muter-mutation-testing/muter): changes the code in small ways and
# checks that a test notices. Lists every change none noticed, and fails when too few were.
#
#   scripts/mutation.sh Sources/AgentKit/LoginShell.swift …   only these files
#   scripts/mutation.sh                                       everything
#   MUTATION_FLOOR=95 scripts/mutation.sh                     another floor, in percent
set -euo pipefail
cd "$(dirname "$0")/.."

report="$PWD/muter-report.json"
rm -f "$report"
arguments=(--skip-update-check --format json --output "$report")
if [ $# -gt 0 ]; then arguments+=(--files-to-mutate "$(IFS=,; echo "$*")"); fi
muter run "${arguments[@]}"

if [ ! -f "$report" ]; then
    echo "Muter wrote no report: nothing to mutate in these files, or it failed (see above)."
    exit 1
fi
jq -r --argjson floor "${MUTATION_FLOOR:-90}" '
    [.fileReports[] | .fileName as $file | .appliedOperators[]
        | {file: $file, outcome: .testSuiteOutcome, line: .mutationPoint.position.line,
           change: "\(.mutationSnapshot.before) → \(.mutationSnapshot.after)"}]
    | map(select(.outcome != "buildError" and .outcome != "noCoverage")) as $tested
    | ($tested | map(select(.outcome == "passed"))) as $survivors
    | (($tested | length) - ($survivors | length)) as $noticed
    | ($noticed * 100 / ([$tested | length, 1] | max)) as $score
    | ($survivors[] | "not noticed: \(.file):\(.line)  \(.change)"),
      "\($noticed) of \($tested | length) changes noticed: \($score | round)% (floor: \($floor)%)",
      if $score < $floor then "The mutation score is below the floor.\n" | halt_error(1) else empty end
' "$report"
