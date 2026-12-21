#!/bin/bash
# Line coverage of Sources/ after `swift test --enable-code-coverage`, file by file.
# Fails when the total is below the floor: scripts/coverage.sh [floor]
set -euo pipefail
cd "$(dirname "$0")/.."

floor="${1:-95}"
jq -r --argjson floor "$floor" '
    [.data[0].files[] | select(.filename | contains("/Sources/"))
        | {name: (.filename | sub(".*/Sources/"; "")), count: .summary.lines.count, covered: .summary.lines.covered}]
    | (map(.covered) | add) * 100 / (map(.count) | add) as $total
    | (.[] | "\(.covered * 1000 / .count | round / 10)%\t\(.name)"),
      "\($total * 10 | round / 10)%\ttotal (floor: \($floor)%)",
      if $total < $floor then "Coverage is below the floor.\n" | halt_error(1) else empty end
' "$(swift test --show-codecov-path)"
