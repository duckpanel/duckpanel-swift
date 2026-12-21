#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
contract=${DUCKPANEL_CONTRACT:-$(./scripts/contract.sh)}

swift build -c release --product DuckpanelConformanceAdapter
exec node "$contract/dist/cli.js" --adapter \
  'swift run -c release --skip-build DuckpanelConformanceAdapter'
